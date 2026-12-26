import AVFoundation
import CoreMedia
import FFmpegSupport
import Foundation
import Network
import OSLog
import PythonKit
import SwiftData
import UIKit
import YoutubeDL

/// Runs every Python / yt-dlp call on a single dedicated background thread, off the main actor.
///
/// **The two failure modes this solves:**
/// 1. **Wrong-thread crash.** PythonKit + CPython assume only one thread touches the interpreter
///    — specifically, the same thread that ran `PythonSupport.initialize()`. A plain `actor` runs
///    its methods on its own cooperative-queue executor, where workers rotate between threads —
///    Python's `_PyInterpreterState_GET` crashes the moment it sees an unrecognized worker. We fix
///    this with a **custom `SerialExecutor`** backed by a serial `DispatchQueue`: GCD reuses the
///    same worker thread back-to-back for serial-queue jobs, so Python sees a stable thread.
/// 2. **Reentrancy interleaving.** Actor methods only guarantee one *body* runs at a time — but
///    when that body suspends at an `await`, the executor is free to pick up the next caller. So
///    even a serial actor can have two `yt_dlp` calls suspended on it simultaneously, tramping
///    each other's interpreter state. We fix this with **strict Task-chaining** through `pending`:
///    new callers don't just `await` to enter the actor, they explicitly wait for the previous
///    Task to fully finish before starting their own yt-dlp.
@available(iOS 17.0, *)
actor PythonRunner {
    static let shared = PythonRunner()

    /// `nonisolated` so we can log from anywhere — including the detached pump task
    /// without an actor hop. Used by every choke point on the Link-probe / YouTube-download
    /// path so a TestFlight log can pinpoint exactly which step stalled.
    @ObservationIgnored private nonisolated let log = AppLog(subsystem: "com.leshko.freetube", category: "PythonRunner")

    /// Priority levels for incoming yt-dlp work. `.high` is reserved for downloads the user is
    /// actively waiting on (e.g. tapping a video in search results — they want playback now).
    /// `.low` is the default for background work (playlist Download All, queue prefetch).
    /// Within the same priority, items are processed FIFO. A high-priority arrival jumps ahead
    /// of every pending low-priority item but **cannot** preempt the currently-running yt-dlp:
    /// Python's interpreter has no safe interrupt point.
    enum Priority {
        case high
        case low
    }

    /// Pins this actor to a dedicated background-thread executor (NOT the main actor's executor and
    /// NOT the cooperative pool). GCD's serial queue gives us thread stability "in practice" —
    /// back-to-back jobs on the same serial queue use the same worker thread, which is what
    /// PythonKit needs.
    private nonisolated let executor = PythonSerialExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    /// A unit of work runnable on the Python-isolated execution context. Each job handles
    /// its own completion (resuming whatever continuation the public-API call created), so
    /// `pump()` just runs them sequentially without having to know what kind they are.
    /// This unification lets us serialize yt-dlp downloads AND one-off Python operations
    /// (e.g. `YtDlpUpdater`'s version read) through the same FIFO — without it, two paths
    /// calling `Python.attemptImport` from different cooperative-pool workers would race
    /// CPython's interpreter state and crash with `_PyTuple_FromArray` / `init_fs_encoding`.
    private typealias Job = @Sendable () async -> Void

    private var highPriority: [Job] = []
    private var lowPriority: [Job] = []
    /// True while a yt-dlp invocation is in flight. The pump loop sets this on entry and clears
    /// on exit; any reentrant `run(…)` calls that arrive during the `await` see this flag, just
    /// enqueue their ticket, and exit without spawning a parallel pump.
    private var isRunning = false

    private init() {}

    /// Submit a yt-dlp run. The call suspends until this ticket reaches the front of its
    /// priority lane AND any in-flight yt-dlp finishes — guaranteeing strict serialization
    /// (Python interpreter can only host one yt-dlp at a time) while letting `.high` callers
    /// jump ahead of any pending `.low` backlog.
    ///
    /// Default priority is `.low`. Pass `.high` from playback paths where the user is actively
    /// waiting for the video to start (search/home tap, play-next, mini-player resume).
    func run(argv: [String],
             progress: @escaping @Sendable ([String: PythonObject]) -> Void,
             log ytLog: @escaping @Sendable (String, String) -> Void,
             priority: Priority = .low) async throws {
        log.info("[PythonRunner.run] enqueue priority=\(String(describing: priority), privacy: .public) argv0=\(argv.first ?? "?", privacy: .public)")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let log = self.log
            let job: Job = {
                log.info("[PythonRunner.run] job starting freetube_yt_dlp")
                do {
                    try await freetube_yt_dlp(argv: argv, progress: progress, log: ytLog)
                    log.info("[PythonRunner.run] job completed")
                    continuation.resume()
                } catch {
                    log.error("[PythonRunner.run] job threw: \(String(describing: error), privacy: .public)")
                    continuation.resume(throwing: error)
                }
            }
            switch priority {
            case .high: highPriority.append(job)
            case .low:  lowPriority.append(job)
            }
            log.info("[PythonRunner.run] enqueued; spawning pump (queue high=\(self.highPriority.count, privacy: .public) low=\(self.lowPriority.count, privacy: .public) isRunning=\(self.isRunning, privacy: .public))")
            // Spawn a pump task — if one's already running it's a no-op, otherwise it drains
            // the queues sequentially. Detached to keep the priority on the work, not on the
            // caller (a UI-tap-priority caller shouldn't pin the entire download chain to that
            // priority — see `.utility` choice in the pump loop).
            Task { await self.pump() }
        }
    }

    /// Run an arbitrary Python-touching closure serialized through this runner's FIFO.
    /// Use for one-off operations that need a Python interpreter (e.g. `YtDlpUpdater`'s
    /// post-download version read via `Python.attemptImport("yt_dlp")`) so they never
    /// race in-flight yt-dlp work on a different cooperative-pool worker.
    ///
    /// **Always jumps to `.high` priority** — these are short, user-facing operations
    /// (a stuck version read holds up Settings UI feedback). The yt-dlp lane has its own
    /// `.high` for play-now taps, so `runIsolated` work and a play-now tap still interleave
    /// fairly, just both ahead of any background backlog.
    ///
    /// Same execution context as `run(argv:)`: a `Task.detached(priority: .utility)`
    /// inside `pump()`. Don't put SwiftUI / main-actor work in here — only Python.
    func runIsolated<T: Sendable>(_ work: @Sendable @escaping () async throws -> T) async throws -> T {
        log.info("[PythonRunner.runIsolated] enqueue (queue high=\(self.highPriority.count, privacy: .public) low=\(self.lowPriority.count, privacy: .public) isRunning=\(self.isRunning, privacy: .public))")
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let log = self.log
            let job: Job = {
                log.info("[PythonRunner.runIsolated] job starting work closure")
                do {
                    let result = try await work()
                    log.info("[PythonRunner.runIsolated] work returned successfully")
                    continuation.resume(returning: result)
                } catch {
                    log.error("[PythonRunner.runIsolated] work threw: \(String(describing: error), privacy: .public)")
                    continuation.resume(throwing: error)
                }
            }
            highPriority.append(job)
            log.info("[PythonRunner.runIsolated] enqueued; spawning pump")
            Task { await self.pump() }
        }
    }

    /// Drains the queues one ticket at a time. Always pulls from `highPriority` first, so a
    /// `.high` arrival during a long `.low` backlog runs immediately after the currently-executing
    /// item — not at the end of the queue.
    ///
    /// **Why `freetube_yt_dlp(...)` instead of the package's `yt_dlp(...)`:** the package's
    /// function doesn't expose a splice point between `injectFakePopen` (which replaces
    /// `subprocess.Popen` with an ffmpeg-only `Pop`) and `ydl.download`. We need to insert
    /// `PythonJSBridge.install()` at exactly that point so yt-dlp's `deno`-based n-cipher
    /// solver transparently routes through our JavaScriptCore shim. See
    /// `Core/JavaScript/FreeTubeYtDlp.swift` for the longer rationale.
    ///
    /// **Why `Task.detached(priority: .utility) { ... }` and NOT plain `Task { ... }`:** this
    /// project has `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` set. Under that setting, an
    /// unstructured `Task { ... }` closure (with no explicit isolation) is treated as
    /// `@MainActor` — even when created from inside a non-main actor like `PythonRunner`. The
    /// inner `try await freetube_yt_dlp(...)` would then execute on the main thread, dragging
    /// every Python eval, SSL handshake, and yt-dlp extractor call onto main and producing
    /// a long "main thread hung" stack (visible as `_ssl__SSLSocket_do_handshake` → … →
    /// `freetube_yt_dlp` → `closure #1 in PythonRunner.pump()` on Thread 1).
    ///
    /// `Task.detached` is the explicit "do NOT inherit isolation" form — it always runs in a
    /// nonisolated context (cooperative thread pool). That's also the historical behavior the
    /// PythonRunner architecture was designed for: CPython runs on a stable cooperative-pool
    /// worker, off the main thread, off the PythonSerialExecutor queue (so GCD priority
    /// escalation from main awaiting `.utility` doesn't apply either).
    ///
    /// **Don't change this back to plain `Task { ... }` without also turning off
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION` for this file.** Plain `Task` only worked before that
    /// build setting was introduced.
    /// `@_optimize(none)` is intentionally kept here even though the project-level
    /// `SWIFT_OPTIMIZATION_LEVEL = "-Onone"` for Release already disables optimization.
    /// It belongs to the diagnostic-clutter set noted in commit 137ead99 ("All 19 critical
    /// PythonKit dlsym symbols present") that should only be reverted **one at a time,**
    /// after each TestFlight build confirms the previous step still works. Reverting all
    /// three (this annotation + the two pbxproj knobs) at once is what caused the
    /// TestFlight hang where yt-dlp update + Link probe spin forever — Swift's whole-module
    /// optimizer breaks the PythonKit/CPython single-thread interpreter discipline.
    @_optimize(none)
    private func pump() async {
        guard !isRunning else {
            log.info("[PythonRunner.pump] already running, exiting")
            return
        }
        isRunning = true
        defer {
            isRunning = false
            log.info("[PythonRunner.pump] queue drained, exiting")
        }
        log.info("[PythonRunner.pump] entering drain loop (high=\(self.highPriority.count, privacy: .public) low=\(self.lowPriority.count, privacy: .public))")

        var ticketNumber = 0
        while let job = takeNext() {
            ticketNumber += 1
            let n = ticketNumber
            log.info("[PythonRunner.pump] ticket #\(n, privacy: .public) starting on detached .utility task")
            // Each job already owns its continuation and handles its own throwing; we just
            // run it on the cooperative pool and wait for completion before pulling the
            // next item. Strict serialization — never two Python interpreters at once.
            let task = Task.detached(priority: .utility) {
                await job()
            }
            _ = await task.value
            log.info("[PythonRunner.pump] ticket #\(n, privacy: .public) finished; next…")
        }
    }

    private func takeNext() -> Job? {
        if !highPriority.isEmpty { return highPriority.removeFirst() }
        if !lowPriority.isEmpty { return lowPriority.removeFirst() }
        return nil
    }
}

/// Serializes every call into the ffmpeg C library.
///
/// **Why this is necessary:** `FFmpegSupport.ffmpeg(_:)` is a re-entrant entry point into a C
/// library with shared global state — most painfully the `+faststart` post-pass (which calls
/// `ff_format_shift_data` to move the moov atom to the front of the file). That pass walks
/// global I/O buffers and is *not* thread-safe; two concurrent invocations on the cooperative
/// thread pool race on `_platform_memmove` and crash with EXC_BAD_ACCESS. The `Hook.m` shim also
/// uses `setjmp`/`longjmp`, which has undefined behavior across concurrent calls.
///
/// Parallel playlist downloads (Download All firing N `ensureDownloaded` tasks at once) was the
/// trigger that exposed this — each yt-dlp completion fed into its own `Task.detached` ffmpeg
/// call. With this actor, every ffmpeg invocation chains strictly behind the previous one
/// through `pending`, same FIFO pattern `PythonRunner` uses for yt-dlp.
@available(iOS 17.0, *)
actor FFmpegRunner {
    static let shared = FFmpegRunner()

    /// Tail of the in-flight FIFO. New callers await this before invoking ffmpeg, so only one
    /// ffmpeg call is ever in flight at a time even though the actor body itself can suspend.
    private var pending: Task<Void, Never>?

    private init() {}

    /// Runs ffmpeg with the given argv off the main actor and returns its exit code. Concurrent
    /// callers are queued — they don't run until the previous ffmpeg call has fully returned.
    func run(_ args: [String]) async -> Int32 {
        let previous = pending

        // Detach onto a `.utility` worker so the ffmpeg C work doesn't block the actor's own
        // executor *and* doesn't compete with main-thread UI priority. We `await previous?.value`
        // first to enforce the serial-FIFO invariant.
        let task = Task<Int32, Never>.detached(priority: .utility) {
            await previous?.value
            return Int32(ffmpeg(args))
        }

        pending = Task<Void, Never> { _ = await task.value }

        return await task.value
    }
}

/// `SerialExecutor` that dispatches all jobs to a single serial `DispatchQueue`. The queue's
/// worker-thread stability is what makes Python happy — Python's per-thread state was set up
/// on whichever worker handled the first job and stays valid because GCD reuses the same worker
/// for the queue's subsequent jobs.
@available(iOS 17.0, *)
final class PythonSerialExecutor: SerialExecutor, @unchecked Sendable {
    // `.utility` keeps the Python thread off `.userInitiated` priority — downloads are
    // background work, not UI-blocking, so they shouldn't compete with the main thread for
    // CPU. With `.userInitiated`, list scrolling visibly stuttered while yt-dlp was reading
    // SSL data.
    private let queue = DispatchQueue(label: "com.leshko.freetube.python", qos: .utility)

    func enqueue(_ job: UnownedJob) {
        let unowned = asUnownedSerialExecutor()
        queue.async {
            job.runSynchronously(on: unowned)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

/// Owns the on-disk video cache, runs YoutubeDL-iOS to fetch new ones, and surfaces progress so UI
/// can render a live transfer queue.
///
/// Only explicit downloads and the opt-in stream-failure fallback call this manager.
/// Resolve fresh media sources, transfer to temporary storage, and validate the finished
/// file before moving it into Documents and writing DownloadMetadata.
///
/// **Progress:** the manager publishes a single `AsyncStream<[DownloadTaskSnapshot]>` that any
/// observer can subscribe to. Both the Downloads screen and the per-tab badge read from it.
@available(iOS 17.0, *)
@Observable
@MainActor
final class DownloadManager: TemporaryDownloading {
    static let shared = DownloadManager()

    /// Live snapshots of every in-flight + recently completed download. Both the Downloads screen
    /// and the tab-badge model observe this directly via `@Observable`. Previous design used a
    /// single-consumer `AsyncStream` which silently dropped events for the second subscriber — that
    /// is why the Downloads tab looked empty while the badge was incrementing.
    private(set) var activeTasks: [DownloadTaskSnapshot] = []

    /// Per-video downloaded progress (0…1). The player observes this so the mini-player and the
    /// full-screen player can render a progress overlay while a file is being fetched.
    private(set) var progressByVideoID: [String: Double] = [:]
    /// Per-video human-readable phase label ("video", "audio", "muxing"). yt-dlp downloads multiple
    /// streams sequentially under the same id, so we surface which one is currently in-flight to
    /// avoid the confusing "Downloading 100%" → "Downloading 0%" → "Downloading 100%" sequence.
    private(set) var phaseByVideoID: [String: String] = [:]

    private var tasks: [String: DownloadTaskSnapshot] = [:]

    /// Throttles the progress publish stream. yt-dlp emits progress events 5–10× per second per
    /// active download, and each `publish(snapshot:)` writes to 3 `@Observable` dictionaries plus
    /// rebuilds `activeTasks`. With several parallel downloads (Download All) the main actor was
    /// processing 30+ Observable mutations per second, and SwiftUI's per-mutation diff pass was
    /// what users felt as "scrolling stutters while downloading". We coalesce: if a video's most
    /// recent publish was less than `progressPublishMinInterval` ago, the new event is dropped.
    /// The next event arriving after the window catches up automatically, and terminal events
    /// (`finished` / `error`) bypass throttling entirely so we never miss a completion.
    private var lastProgressPublishedAt: [String: ContinuousClock.Instant] = [:]
    private let progressPublishMinInterval: Duration = .milliseconds(200)

    /// Coalesces concurrent `ensureDownloaded` calls for the same video so we don't start two
    /// downloads in parallel for the same id (which would race on the destination path).
    private var inflight: [String: Task<URL, Error>] = [:]
    private let preferences = UserPreferences()
    @ObservationIgnored private let log = AppLog(subsystem: "com.leshko.freetube", category: "DownloadManager")
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private var currentPath: NWPath?

    private init() {
        startMonitoringPath()
    }

    // MARK: - Public surface

    /// Returns the local file URL for a downloaded video, or nil if it isn't on disk.
    /// Pure filesystem check — no I/O beyond `fileExists`. Called from SwiftUI bodies, so
    /// no logging here.
    func localFile(for videoID: String) -> URL? {
        let url = Self.fileURL(for: videoID)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return nil }
        return url
    }

    /// Either returns the existing local file URL, or downloads the video via yt-dlp and returns
    /// the freshly-written path. Coalesces parallel callers for the same `videoID`.
    ///
    /// `priority` controls where the download lands in `PythonRunner`'s queue. `.userInitiated`
    /// — the call comes from a play tap, the user is actively waiting — jumps ahead of any
    /// pending `.background` items (playlist Download All, queue prefetch). The currently-running
    /// yt-dlp cannot be preempted, but the new high-priority item runs immediately after it.
    func ensureDownloaded(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        log.info("ensureDownloaded(\(video.id, privacy: .public)) — title=\"\(video.title, privacy: .public)\" quality=\(quality.rawValue, privacy: .public) priority=\(String(describing: priority), privacy: .public)")
        if let existing = localFile(for: video.id), await Self.isPlayableFile(existing, quality: quality) {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): playable cache hit")
            return existing
        }

        if let inflightTask = inflight[video.id] {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): joining inflight task")
            return try await inflightTask.value
        }

        log.info("ensureDownloaded(\(video.id, privacy: .public)): checking network gate (allowCellular=\(self.preferences.allowCellularDownloads, privacy: .public))")
        try await waitForAllowedNetwork()
        log.info("ensureDownloaded(\(video.id, privacy: .public)): network gate passed, spawning download task")
        if let inflightTask = inflight[video.id] { return try await inflightTask.value }

        let task = Task<URL, Error> { @MainActor [weak self] in
            guard let self else { throw YouTubeServiceError.unknown(NSError(domain: "DownloadManager", code: -1)) }
            defer { self.inflight[video.id] = nil }
            return try await self.runYoutubeDLDownload(video: video, quality: quality, priority: priority)
        }
        inflight[video.id] = task
        return try await task.value
    }

    /// Removes the downloaded file (if any) plus its SwiftData row. Safe to call when nothing is on
    /// disk — just no-ops. The `context` parameter is kept for source compatibility but the actual
    /// SwiftData delete now goes through the background `PersistenceWriter` so we don't block the
    /// main thread on the SQL queue.
    func deleteDownloaded(videoID: String, context: ModelContext) {
        let url = Self.fileURL(for: videoID)
        // File-system backed: removing the file drops its xattr too. `DownloadsStore` posts
        // the change notification on our behalf so the Downloads tab refreshes.
        DownloadsStore.shared.delete(at: url)
        log.info("Deleted download \(videoID, privacy: .public)")
    }

    func cancel(taskID: String) {
        guard let snapshot = tasks[taskID] else { return }
        tasks[taskID] = nil
        publishSnapshots()
        if let task = inflight[snapshot.videoID] {
            task.cancel()
            inflight[snapshot.videoID] = nil
        }
    }

    // MARK: - TemporaryDownloading

    /// Legacy path retained to satisfy the resolver protocol. The new resolver calls
    /// `ensureDownloaded(video:quality:)` directly; this is just a thin wrapper.
    func downloadTemporary(videoID: String, format: VideoFormat) async throws -> URL {
        let placeholder = Video(
            id: videoID,
            title: videoID,
            channelID: "",
            channelName: "",
            channelThumbnailURL: nil,
            thumbnailURL: nil,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        return try await ensureDownloaded(video: placeholder, quality: preferences.preferredQuality)
    }

    // MARK: - yt-dlp execution

    /// Resolve media with the same service used by the player. Keep all intermediate files
    /// outside Documents, validate the completed file and only then promote it atomically.
    private func runYoutubeDLDownload(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        let snapshotID = UUID().uuidString
        let destination = Self.fileURL(for: video.id)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("FreeTube-\(snapshotID)", isDirectory: true)
        let output = staging.appendingPathComponent("finished.mp4")
        let createdAt = Date()

        publish(snapshot: DownloadTaskSnapshot(id: snapshotID, videoID: video.id, title: video.title,
                                                state: .queued, createdAt: createdAt))
        defer {
            try? FileManager.default.removeItem(at: staging)
            phaseByVideoID.removeValue(forKey: video.id)
            lastProgressPublishedAt.removeValue(forKey: video.id)
        }

        do {
            guard !video.isLive else { throw TransferError.liveStream }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            publish(snapshot: DownloadTaskSnapshot(id: snapshotID, videoID: video.id, title: video.title,
                                                    state: .downloading(progress: 0), createdAt: createdAt))

            let resolver = MediaSourceService()
            var attempted = Set<MediaStream>()
            var lastError: Error = TransferError.noMedia
            var complete = false
            for tier in MediaSourceService.Tier.allCases {
                try Task.checkCancellation()
                do {
                    let source = try await resolver.resolve(videoID: video.id, tier: tier)
                    // Combined files are fastest to save and need no mux. If they fail, try
                    // separate tracks and finally HLS. Audio-only uses actual audio tracks.
                    let direct = source.direct(quality: quality)
                    let ordered = direct.filter { $0.kind != .hls } + direct.filter { $0.kind == .hls }
                    for stream in ordered.prefix(5) where attempted.insert(stream).inserted {
                        try Task.checkCancellation()
                        do {
                            try? FileManager.default.removeItem(at: output)
                            phaseByVideoID[video.id] = stream.kind == .audio ? "audio" : "stream"
                            if stream.kind == .hls {
                                try await saveHLS(stream, to: output)
                            } else {
                                try await downloadStream(from: stream.url, userAgent: stream.userAgent, to: output,
                                                         videoID: video.id, snapshotID: snapshotID, title: video.title)
                            }
                            guard await Self.isPlayableFile(output, quality: quality) else { throw TransferError.invalidMedia }
                            complete = true
                            break
                        } catch {
                            lastError = error
                            let detail = error as NSError
                            log.notice("direct candidate failed domain=\(detail.domain, privacy: .public) code=\(detail.code, privacy: .public)")
                        }
                    }
                    if !complete && quality != .audioOnly {
                        // Both tracks must come from the same response. Never rename a lone
                        // video-only file to a complete mp4.
                        let videos = source.video(quality: quality)
                        let audios = source.audio
                        for v in videos.prefix(2) {
                            for a in audios.prefix(2) {
                                try Task.checkCancellation()
                                let vFile = staging.appendingPathComponent("video.mp4")
                                let aFile = staging.appendingPathComponent("audio.m4a")
                                defer {
                                    try? FileManager.default.removeItem(at: vFile)
                                    try? FileManager.default.removeItem(at: aFile)
                                }
                                do {
                                    phaseByVideoID[video.id] = "video"
                                    try await downloadStream(from: v.url, userAgent: v.userAgent, to: vFile,
                                                             videoID: video.id, snapshotID: snapshotID, title: video.title)
                                    phaseByVideoID[video.id] = "audio"
                                    try await downloadStream(from: a.url, userAgent: a.userAgent, to: aFile,
                                                             videoID: video.id, snapshotID: snapshotID, title: video.title)
                                    phaseByVideoID[video.id] = "muxing"
                                    progressByVideoID.removeValue(forKey: video.id)
                                    try await muxToDestination(video: vFile, audio: aFile, destination: output)
                                    guard await Self.isPlayableFile(output, quality: quality) else { throw TransferError.invalidMedia }
                                    complete = true
                                    break
                                } catch {
                                    lastError = error
                                    let detail = error as NSError
                                    log.notice("split-track failed domain=\(detail.domain, privacy: .public) code=\(detail.code, privacy: .public)")
                                }
                            }
                            if complete { break }
                        }
                    }
                    if complete { break }
                } catch {
                    lastError = error
                    log.notice("download source \(tier.rawValue, privacy: .public) unavailable")
                }
            }

            // yt-dlp itself can handle fragmented media when a direct URL download cannot.
            // Its return status AND the file contents must be checked before use.
            if !complete {
                do {
                    try Task.checkCancellation()
                    try await downloadWithExtractor(video: video, quality: quality, priority: priority,
                                                    staging: staging, output: output, snapshotID: snapshotID)
                    complete = await Self.isPlayableFile(output, quality: quality)
                    if !complete { lastError = TransferError.invalidMedia }
                } catch { lastError = error }
            }

            try Task.checkCancellation()
            guard complete else { throw lastError }
            // Never expose a partial transfer. Replace an old invalid file only after a
            // verified replacement has been downloaded.
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: output)
            } else {
                try FileManager.default.moveItem(at: output, to: destination)
            }
            guard await Self.isPlayableFile(destination, quality: quality) else { throw TransferError.invalidMedia }
            await persistDownloaded(video: video, fileURL: destination)
            publish(snapshot: DownloadTaskSnapshot(id: snapshotID, videoID: video.id, title: video.title,
                                                    state: .completed(destination), createdAt: createdAt))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                self.tasks[snapshotID] = nil
                self.publishSnapshots()
            }
            return destination
        } catch {
            if !Task.isCancelled {
                let detail = error as NSError
                let failure = (error as? TransferError)?.localizedDescription
                    ?? "Download failed (\(detail.domain), code \(detail.code)). Try another video or share the latest diagnostic log."
                publish(snapshot: DownloadTaskSnapshot(id: snapshotID, videoID: video.id, title: video.title,
                                                        state: .failed(failure), createdAt: createdAt))
                log.error("download failed: \(error.localizedDescription, privacy: .private)")
            }
            throw error
        }
    }

    private enum TransferError: LocalizedError {
        case noMedia, invalidMedia, liveStream, http(Int), incomplete
        var errorDescription: String? {
            switch self {
            case .noMedia: return "No usable download format was returned for this video."
            case .invalidMedia: return "The source did not produce a playable media file."
            case .liveStream: return "Live videos can be streamed; wait until the recording ends to download."
            case .http(let status): return "The media server returned HTTP \(status)."
            case .incomplete: return "The media transfer was incomplete. Try downloading again."
            }
        }
    }

    private static func isPlayableFile(_ url: URL, quality: VideoQuality) async -> Bool {
        guard let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attrs.isRegularFile == true, (attrs.fileSize ?? 0) > 0 else { return false }
        let asset = AVURLAsset(url: url)
        do {
            guard try await asset.load(.isPlayable) else { return false }
            let audio = try await asset.loadTracks(withMediaType: .audio)
            if quality == .audioOnly { return !audio.isEmpty }
            let video = try await asset.loadTracks(withMediaType: .video)
            return !video.isEmpty && !audio.isEmpty
        } catch {
            return false
        }
    }

    private func saveHLS(_ stream: MediaStream, to output: URL) async throws {
        var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-rw_timeout", "20000000"]
        if let agent = stream.userAgent { args += ["-user_agent", agent] }
        args += ["-i", stream.url.absoluteString, "-map", "0:v:0", "-map", "0:a:0",
                 "-c", "copy", "-movflags", "+faststart", output.path]
        let exit = await FFmpegRunner.shared.run(args)
        log.notice("HLS remux exit=\(exit, privacy: .public)")
        guard exit == 0 else { throw TransferError.invalidMedia }
    }

    /// Last resort for fragmented files. Maintain separate, predictable outputs and validate
    /// the track composition instead of trusting an extension or the Python exit status.
    private func downloadWithExtractor(video: Video, quality: VideoQuality, priority: DownloadPriority,
                                       staging: URL, output: URL, snapshotID: String) async throws {
        let input = staging.appendingPathComponent("extractor", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        let template = input.appendingPathComponent("media.%(format_id)s.%(ext)s").path
        let argv = ["--ignore-config", "--no-playlist", "--no-simulate", "--no-check-certificates",
                    "--socket-timeout", "20", "--no-progress", "--ffmpeg-location", "/dev/null/no-ffmpeg",
                    "--concurrent-fragments", String(max(1, min(16, preferences.concurrentFragments))),
                    "-f", Self.formatString(for: quality), "-o", template,
                    "https://www.youtube.com/watch?v=\(video.id)"]
        try await PythonRunner.shared.run(argv: argv, progress: { [weak self] dict in
            let status = String(dict["status"] ?? "") ?? ""
            let downloaded = Int(dict["downloaded_bytes"] ?? 0) ?? 0
            let total = Int(dict["total_bytes"] ?? dict["total_bytes_estimate"] ?? 0) ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.tasks[snapshotID] != nil else { return }
                if case .some(.downloading) = self.tasks[snapshotID]?.state {
                    self.handleProgress(status: status, downloaded: downloaded, total: total, speed: 0, eta: 0,
                                        phase: "stream", snapshotID: snapshotID, videoID: video.id, videoTitle: video.title)
                }
            }
        }, log: { [log] level, _ in
            log.debug("extractor diagnostic level=\(level, privacy: .public)")
        }, priority: priority == .userInitiated ? .high : .low)
        try Task.checkCancellation()
        let files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
        let candidates = files.filter { ["mp4", "m4a"].contains($0.pathExtension.lowercased()) }
        for candidate in candidates {
            if await Self.isPlayableFile(candidate, quality: quality) {
                try? FileManager.default.removeItem(at: output)
                try FileManager.default.moveItem(at: candidate, to: output)
                return
            }
        }
        if quality != .audioOnly,
           let v = candidates.first(where: { $0.pathExtension.lowercased() == "mp4" }),
           let a = candidates.first(where: { $0.pathExtension.lowercased() == "m4a" }) {
            do {
                try await muxToDestination(video: v, audio: a, destination: output)
                if await Self.isPlayableFile(output, quality: quality) { return }
            } catch {
                try Task.checkCancellation()
                log.notice("standard extractor mux failed")
            }
        }

        // An extractor can return a valid Opus/WebM file which AVPlayer cannot open
        // directly. Use already-downloaded files; do not repeat network requests.
        let otherMedia = files.filter {
            ["webm", "opus", "ogg", "aac", "mp3", "mkv", "ts"].contains($0.pathExtension.lowercased())
        }.filter {
            ((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0
        }
        for file in otherMedia.prefix(2) {
            try Task.checkCancellation()
            var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-i", file.path]
            if quality == .audioOnly {
                args += ["-vn", "-map", "0:a:0", "-c:a", "aac", "-b:a", "160k"]
            } else if let v = candidates.first(where: { $0.pathExtension.lowercased() == "mp4" }),
                      let tracks = try? await AVURLAsset(url: v).loadTracks(withMediaType: .video), !tracks.isEmpty {
                args += ["-i", v.path, "-map", "1:v:0", "-map", "0:a:0", "-c:v", "copy", "-c:a", "aac", "-b:a", "160k"]
            } else {
                args += ["-map", "0:v:0", "-map", "0:a:0", "-c:v", "h264_videotoolbox", "-b:v", "4M", "-c:a", "aac", "-b:a", "160k"]
            }
            args += ["-movflags", "+faststart", output.path]
            try? FileManager.default.removeItem(at: output)
            phaseByVideoID[video.id] = "muxing"
            let exit = await FFmpegRunner.shared.run(args)
            try Task.checkCancellation()
            log.notice("local extractor format conversion exit=\(exit, privacy: .public)")
            if exit == 0, await Self.isPlayableFile(output, quality: quality) { return }
        }
        throw TransferError.noMedia
    }

    /// Renders a yt-dlp progress event into a snapshot and a log line. Takes Swift primitives —
    /// PythonObject extraction happens upstream on Python's GIL thread, see the progress closure in
    /// `runYoutubeDLDownload`.
    private func handleProgress(
        status: String,
        downloaded: Int,
        total: Int,
        speed: Int,
        eta: Int,
        phase: String,
        snapshotID: String,
        videoID: String,
        videoTitle: String
    ) {
        let progress = total > 0 ? max(0, min(1, Double(downloaded) / Double(total))) : 0

        if status == "downloading" {
            // Throttle: skip if this video's last publish was within the min-interval window. The
            // next callback that arrives outside the window will pick up the latest progress
            // value, so the UI stays accurate, just less twitchy.
            let now = ContinuousClock.now
            if let last = lastProgressPublishedAt[videoID], (now - last) < progressPublishMinInterval {
                return
            }
            lastProgressPublishedAt[videoID] = now

            log.debug("yt-dlp[\(videoID, privacy: .public)] \(phase, privacy: .public) progress: \(String(format: "%.1f", progress * 100), privacy: .public)% (\(downloaded, privacy: .public)/\(total, privacy: .public) B) speed=\(speed, privacy: .public) B/s eta=\(eta, privacy: .public)s")
            // Avoid an Observable write when the phase didn't actually change. SwiftUI's
            // `@Observable` macro fires on every assignment, even to the same value.
            if phaseByVideoID[videoID] != phase {
                phaseByVideoID[videoID] = phase
            }
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID,
                videoID: videoID,
                title: videoTitle,
                state: .downloading(progress: progress),
                createdAt: .now
            ))
        } else if status == "finished" {
            log.info("yt-dlp[\(videoID, privacy: .public)] \(phase, privacy: .public) finished — moving to next phase")
            // Clear known progress so the UI overlay flips from "Downloading 100%" to a spinner.
            progressByVideoID.removeValue(forKey: videoID)
            // Reset throttle so the next phase (audio after video, or mux) gets its first event
            // through immediately rather than waiting out the window from the previous phase.
            lastProgressPublishedAt.removeValue(forKey: videoID)
            // Note: don't clear phase here — keep showing the last label until the next downloading
            // event sets it.
        } else if status == "error" {
            log.error("yt-dlp[\(videoID, privacy: .public)] progress hook reports error")
            lastProgressPublishedAt.removeValue(forKey: videoID)
        } else {
            log.debug("yt-dlp[\(videoID, privacy: .public)] progress hook status=\(status, privacy: .public)")
        }
    }

    // MARK: - SwiftData

    private func persistDownloaded(video: Video, fileURL: URL) async {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let thumb = await downloadThumbnailData(url: video.thumbnailURL)
        log.debug("persistDownloaded(\(video.id, privacy: .public)) thumb=\(thumb.map { "\($0.count)B" } ?? "nil", privacy: .public) size=\(size, privacy: .public)")
        // File-system + xattr backed (no SwiftData): the metadata travels with the file.
        // `DownloadsStore.write` compresses the thumbnail to ~10 KB JPEG and posts the
        // change notification so the Downloads tab re-renders.
        DownloadsStore.shared.write(
            videoID: video.id,
            title: video.title,
            channelName: video.channelName,
            formatID: "ytdl",
            originalURL: nil,
            rawThumbnail: thumb,
            at: fileURL
        )
        log.info("persistDownloaded(\(video.id, privacy: .public)) wrote xattr size=\(size, privacy: .public) bytes")
        enforceCacheLimit()
    }

    /// Runs the LRU eviction sweep against the user's current cache-size preference. The newest
    /// download is preserved (the one we just persisted), so this never sabotages the playback
    /// request that triggered it. Now driven by `DownloadsStore` over the filesystem.
    private func enforceCacheLimit() {
        let limit = UserPreferences().downloadCacheLimit.bytes
        DownloadsStore.shared.enforceCacheLimit(limit)
    }

    private func downloadThumbnailData(url: URL?) async -> Data? {
        guard let url else { return nil }
        return try? await URLSession.shared.data(from: url).0
    }

    // MARK: - Direct transfer

    private func downloadStream(from url: URL, userAgent: String?, to destination: URL,
                                videoID: String, snapshotID: String, title: String) async throws {
        try? FileManager.default.removeItem(at: destination)
        var request = URLRequest(url: url, timeoutInterval: 30)
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        // Foundation streams into a temporary file on its own I/O queue, instead of
        // appending byte-by-byte on the main actor. Publish progress without retaining URLs.
        let delegate = MediaDownloadProgress { [weak self] written, expected in
            Task { @MainActor in
                guard let self, case .some(.downloading) = self.tasks[snapshotID]?.state else { return }
                self.handleProgress(status: "downloading", downloaded: Int(clamping: written),
                                    total: max(0, Int(clamping: expected)), speed: 0, eta: 0,
                                    phase: self.phaseByVideoID[videoID] ?? "stream",
                                    snapshotID: snapshotID, videoID: videoID, videoTitle: title)
            }
        }
        let (temporary, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw TransferError.invalidMedia }
        guard http.statusCode == 200 || http.statusCode == 206 else { throw TransferError.http(http.statusCode) }
        let mime = http.mimeType?.lowercased() ?? ""
        guard !mime.hasPrefix("text/"), !mime.contains("json"), !mime.contains("mpegurl") else {
            throw TransferError.invalidMedia
        }
        let size = (try temporary.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard size > 0, http.expectedContentLength <= 0 || Int64(size) == http.expectedContentLength else {
            throw TransferError.incomplete
        }
        // A 206 is usable only if it actually represents the entire resource.
        if http.statusCode == 206 {
            guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                  range == "bytes 0-\(size - 1)/\(size)" else { throw TransferError.incomplete }
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        log.info("direct transfer wrote \(size, privacy: .public) bytes")
    }

    // MARK: - Muxing (direct ffmpeg call, no Python)

    /// Combines a video-only mp4 with an audio-only m4a into a single mp4 using `ffmpeg -c copy`.
    ///
    /// **Why ffmpeg:** yt-dlp delivers YouTube's DASH-fragmented mp4. AVFoundation parses these
    /// containers with halved frame rate (per-frame PTS values in the fragmented mp4 read as 2× the
    /// real values), so any AVAssetExportSession/AVAssetReader-based mux produces a doubled-duration
    /// output. `ffmpeg -c copy` is the canonical fixup — it rewrites the moov atom into a regular
    /// (non-fragmented) mp4 with correct timestamps without re-encoding.
    ///
    /// **Why not via yt-dlp's Popen:** the previous hang we hit was Python's `Popen.communicate`
    /// never returning after ffmpeg's `longjmp` tore through the Python interpreter's stack. Calling
    /// `FFmpegSupport.ffmpeg(_:)` *directly* from Swift sidesteps Python entirely — the longjmp
    /// lands at the C `setjmp` inside the library and control returns to Swift cleanly.
    private func muxToDestination(video: URL, audio: URL, destination: URL) async throws {
        log.info("mux via ffmpeg: video=\(video.lastPathComponent, privacy: .public) audio=\(audio.lastPathComponent, privacy: .public)")
        try? FileManager.default.removeItem(at: destination)

        let args: [String] = [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-loglevel", "warning",
            "-i", video.path,
            "-i", audio.path,
            "-c", "copy",
            "-map", "0:v:0",
            "-map", "1:a:0",
            "-movflags", "+faststart",
            destination.path
        ]
        log.info("ffmpeg argv: \(args.joined(separator: " "), privacy: .public)")

        let startedAt = Date()
        // Route every ffmpeg invocation through the shared `FFmpegRunner` actor. ffmpeg's C
        // library is **not** thread-safe — the `+faststart` post-pass crashes on concurrent
        // calls (see FFmpegRunner doc comment). Plain `Task.detached` here was the bug: each
        // parallel playlist download finishing its yt-dlp step fired its own ffmpeg detach,
        // and two of them stomping global buffers blew up inside `ff_format_shift_data`.
        let exitCode = await FFmpegRunner.shared.run(args)
        let elapsed = Date().timeIntervalSince(startedAt)
        log.info("ffmpeg returned exit=\(exitCode, privacy: .public) in \(String(format: "%.1f", elapsed), privacy: .public)s")

        guard exitCode == 0 else {
            log.error("ffmpeg failed exit=\(exitCode, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            log.error("ffmpeg returned 0 but output missing at \(destination.path, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }

        // Sanity-log the final duration so any future regression is obvious in os_log.
        let asset = AVURLAsset(url: destination)
        if let dur = try? await asset.load(.duration) {
            log.info("ffmpeg-muxed file duration=\(dur.seconds, privacy: .public)s path=\(destination.lastPathComponent, privacy: .public)")
        }
    }

    /// Legacy AVAssetExportSession path — kept private and unused for now. It can't handle YouTube's
    /// DASH-fragmented mp4 correctly (see `muxToDestination` for the gory details).
    @available(*, deprecated)
    private func muxViaAVFoundation(video: URL, audio: URL, destination: URL) async throws {
        log.info("mux: video=\(video.lastPathComponent, privacy: .public) audio=\(audio.lastPathComponent, privacy: .public)")
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)

        async let videoTracksTask = videoAsset.loadTracks(withMediaType: .video)
        async let audioTracksTask = audioAsset.loadTracks(withMediaType: .audio)
        async let videoDurationTask = videoAsset.load(.duration)
        async let audioDurationTask = audioAsset.load(.duration)

        let (vTracks, aTracks, videoDur, audioDur) = try await (
            videoTracksTask, audioTracksTask, videoDurationTask, audioDurationTask
        )

        guard let videoTrack = vTracks.first else {
            log.error("mux: no video track in \(video.lastPathComponent, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard let audioTrack = aTracks.first else {
            log.error("mux: no audio track in \(audio.lastPathComponent, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }

        let videoTrackRange = try await videoTrack.load(.timeRange)
        let audioTrackRange = try await audioTrack.load(.timeRange)
        let videoSegments = try await videoTrack.load(.segments)
        let audioSegments = try await audioTrack.load(.segments)

        log.info("mux: asset durations video=\(videoDur.seconds, privacy: .public)s audio=\(audioDur.seconds, privacy: .public)s")
        log.info("mux: track ranges video=[start=\(videoTrackRange.start.seconds, privacy: .public), dur=\(videoTrackRange.duration.seconds, privacy: .public)] audio=[start=\(audioTrackRange.start.seconds, privacy: .public), dur=\(audioTrackRange.duration.seconds, privacy: .public)]")
        log.info("mux: segments video=\(videoSegments.count, privacy: .public) audio=\(audioSegments.count, privacy: .public)")
        for (i, seg) in videoSegments.enumerated() {
            log.info("mux:   video.seg[\(i, privacy: .public)] empty=\(seg.isEmpty, privacy: .public) src=[\(seg.timeMapping.source.start.seconds, privacy: .public), dur=\(seg.timeMapping.source.duration.seconds, privacy: .public)] tgt=[\(seg.timeMapping.target.start.seconds, privacy: .public), dur=\(seg.timeMapping.target.duration.seconds, privacy: .public)]")
        }
        for (i, seg) in audioSegments.enumerated() {
            log.info("mux:   audio.seg[\(i, privacy: .public)] empty=\(seg.isEmpty, privacy: .public) src=[\(seg.timeMapping.source.start.seconds, privacy: .public), dur=\(seg.timeMapping.source.duration.seconds, privacy: .public)] tgt=[\(seg.timeMapping.target.start.seconds, privacy: .public), dur=\(seg.timeMapping.target.duration.seconds, privacy: .public)]")
        }

        // The track's *real* media content range is the first non-empty segment's source range.
        // Edit lists can stack multiple identical segments to produce a presentation that plays the
        // same bytes twice; we ignore that and only insert the underlying media data once.
        let firstVideoSegment = videoSegments.first(where: { !$0.isEmpty }).map { $0.timeMapping.source }
        let firstAudioSegment = audioSegments.first(where: { !$0.isEmpty }).map { $0.timeMapping.source }
        let videoMediaRange = firstVideoSegment ?? CMTimeRange(start: .zero, duration: videoDur)
        let audioMediaRange = firstAudioSegment ?? CMTimeRange(start: .zero, duration: audioDur)
        log.info("mux: chosen video media range=[start=\(videoMediaRange.start.seconds, privacy: .public), dur=\(videoMediaRange.duration.seconds, privacy: .public)]")
        log.info("mux: chosen audio media range=[start=\(audioMediaRange.start.seconds, privacy: .public), dur=\(audioMediaRange.duration.seconds, privacy: .public)]")

        let cap = CMTimeMinimum(videoDur, audioDur)
        let mergedDuration = CMTimeMinimum(
            CMTimeMinimum(videoMediaRange.duration, audioMediaRange.duration),
            cap
        )
        log.info("mux: merged target duration=\(mergedDuration.seconds, privacy: .public)s (cap=\(cap.seconds, privacy: .public)s)")

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            log.error("mux: failed to create composition tracks")
            throw YouTubeServiceError.streamExtractionFailed
        }

        // Read from each segment's media-domain start (which AVFoundation uses to look up samples in
        // the underlying mdat) and clamp to the merged duration so neither track plays past where
        // both have content. Both inserts target composition timeline `.zero` — overlay, not concat.
        let videoInsertRange = CMTimeRange(start: videoMediaRange.start, duration: mergedDuration)
        let audioInsertRange = CMTimeRange(start: audioMediaRange.start, duration: mergedDuration)
        log.info("mux: inserting video range=[\(videoInsertRange.start.seconds, privacy: .public), dur=\(videoInsertRange.duration.seconds, privacy: .public)] audio range=[\(audioInsertRange.start.seconds, privacy: .public), dur=\(audioInsertRange.duration.seconds, privacy: .public)]")
        try compVideo.insertTimeRange(videoInsertRange, of: videoTrack, at: .zero)
        try compAudio.insertTimeRange(audioInsertRange, of: audioTrack, at: .zero)

        log.info("mux: composition built. duration=\(composition.duration.seconds, privacy: .public)s tracks=\(composition.tracks.count, privacy: .public)")
        for (i, track) in composition.tracks.enumerated() {
            log.info("mux:  comp.tracks[\(i, privacy: .public)] mediaType=\(track.mediaType.rawValue, privacy: .public) segments=\(track.segments.count, privacy: .public) timeRange=[start=\(track.timeRange.start.seconds, privacy: .public), dur=\(track.timeRange.duration.seconds, privacy: .public)]")
        }

        // Diagnostic — if the composition is somehow longer than the media-duration cap, the rest of
        // the file would be garbage on playback. Bail rather than ship a broken mp4.
        if composition.duration > CMTimeMultiplyByFloat64(cap, multiplier: 1.05) {
            log.error("mux: composition duration \(composition.duration.seconds, privacy: .public)s exceeds 105%% of media cap \(cap.seconds, privacy: .public)s — refusing to export this would be doubled")
            throw YouTubeServiceError.streamExtractionFailed
        }

        try? FileManager.default.removeItem(at: destination)

        // Passthrough first; only re-encode if passthrough refuses the codec combo.
        if try await runExport(composition: composition, preset: AVAssetExportPresetPassthrough, destination: destination) {
            await logExportedDuration(destination)
            log.info("mux: passthrough export succeeded → \(destination.path, privacy: .public)")
            return
        }
        log.notice("mux: passthrough rejected the codec combo, re-encoding via HighestQuality preset")
        if try await runExport(composition: composition, preset: AVAssetExportPresetHighestQuality, destination: destination) {
            await logExportedDuration(destination)
            log.info("mux: re-encode succeeded → \(destination.path, privacy: .public)")
            return
        }
        throw YouTubeServiceError.streamExtractionFailed
    }

    /// Loads the duration of the exported file and logs it. Helps confirm the mux produced a file
    /// of the expected length — if you ever see "doubled" again, this line catches it.
    private func logExportedDuration(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            log.info("mux: exported file duration=\(duration.seconds, privacy: .public)s path=\(url.lastPathComponent, privacy: .public)")
        }
    }

    /// Runs one `AVAssetExportSession` invocation against `composition` with `preset` and writes to
    /// `destination`. Returns true on .completed, false on .cancelled, throws on .failed.
    private func runExport(composition: AVMutableComposition, preset: String, destination: URL) async throws -> Bool {
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            log.error("mux: could not init AVAssetExportSession for preset=\(preset, privacy: .public)")
            return false
        }
        session.outputURL = destination
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        log.debug("mux: export start preset=\(preset, privacy: .public)")
        await session.export()

        switch session.status {
        case .completed:
            return true
        case .failed:
            let err = session.error?.localizedDescription ?? "unknown"
            log.error("mux: export failed preset=\(preset, privacy: .public) error=\(err, privacy: .public)")
            return false
        case .cancelled:
            log.notice("mux: export cancelled preset=\(preset, privacy: .public)")
            return false
        default:
            log.error("mux: export ended in unexpected state \(session.status.rawValue, privacy: .public)")
            return false
        }
    }

    // MARK: - File locations + format selection

    /// Canonical on-disk location for a downloaded video. Files land at the **Documents
    /// root** so they're visible in the system Files app under "On My iPhone" /
    /// "On My iPad" (gated by `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`
    /// in Info.plist). Every video gets a fixed `mp4` extension because yt-dlp's merger
    /// produces an mp4 container.
    static func fileURL(for videoID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("\(videoID).mp4")
    }

    /// Builds a yt-dlp `-f` format string honoring the user's quality preference.
    ///
    /// **yt-dlp evaluates `/` left-to-right and picks the FIRST clause that matches.** So clause
    /// order matters a lot: we want it to prefer a single combined progressive file when one is
    /// available (skips the Swift-side ffmpeg mux entirely), and only fall back to the split
    /// `bestvideo,bestaudio` path when no combined file fits the cap.
    ///
    /// At 360p YouTube ships itag 18 (h264 + aac combined mp4) for nearly every video — so a 360p
    /// preference should always end up as a single-file download. Above 360p YouTube only delivers
    /// DASH-split streams, so the split clause kicks in and our ffmpeg mux joins them.
    ///
    private static func formatString(for quality: VideoQuality) -> String {
        if quality == .audioOnly { return "bestaudio[ext=m4a]/bestaudio" }
        let cap = quality.heightCap ?? 1080
        return "best[height<=\(cap)][ext=mp4]/best[ext=mp4]/(bestvideo[height<=\(cap)][ext=mp4],bestaudio[ext=m4a])/(bestvideo[ext=mp4],bestaudio[ext=m4a])/(bestvideo[height<=\(cap)][ext=mp4],bestaudio)/best[height<=\(cap)]/best"
    }

    // MARK: - Networking gate + snapshots

    private func startMonitoringPath() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            Task { @MainActor in self.currentPath = path }
        }
        pathMonitor.start(queue: DispatchQueue(label: "DownloadManager.path"))
    }

    private func waitForAllowedNetwork() async throws {
        // Permissive default: if the user allows cellular, never block.
        if preferences.allowCellularDownloads { return }
        let path = currentPath ?? pathMonitor.currentPath
        if path.usesInterfaceType(.wifi) { return }
        throw YouTubeServiceError.network(NSError(
            domain: "FreeTube.DownloadManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Cellular downloads are disabled in Settings, but Wi-Fi isn't currently available."]
        ))
    }

    private func publish(snapshot: DownloadTaskSnapshot) {
        tasks[snapshot.id] = snapshot
        if case .downloading(let value) = snapshot.state {
            progressByVideoID[snapshot.videoID] = value
        } else if case .completed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        } else if case .failed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        }
        publishSnapshots()
    }

    /// Publish a snapshot owned by a different downloader (currently just `URLDownloadManager`)
    /// into the shared transfer-queue. The convention is that **external snapshots use an
    /// `id` prefixed with `"fetch-"`** so cancel-routing in `DownloadsViewModel.cancel` knows
    /// to delegate back to the originating manager. Removal is handled by the publisher —
    /// when an external download finishes, it calls `removeExternalSnapshot(id:)` after the
    /// usual 2-second auto-dismiss delay (matching the YouTube flow's UX).
    func publishExternal(snapshot: DownloadTaskSnapshot) {
        publish(snapshot: snapshot)
    }

    /// Remove a previously-published external snapshot. Called by the originating downloader
    /// once it's decided the row should disappear from the transfer queue. No-op if the id
    /// is unknown (terminal snapshots may have already been swept).
    func removeExternalSnapshot(id: String) {
        tasks[id] = nil
        publishSnapshots()
    }

    private func publishSnapshots() {
        activeTasks = Array(tasks.values).sorted { $0.createdAt > $1.createdAt }
        log.debug("publishSnapshots: \(self.activeTasks.count, privacy: .public) entries")
    }
}
