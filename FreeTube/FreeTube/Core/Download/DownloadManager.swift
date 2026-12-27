import AVFoundation
import FFmpegSupport
import Foundation
import FreeTubeEngine
import Network
import OSLog
import SwiftData
import UIKit

/// Serializes every call into the ffmpeg C library.
///
/// The ffmpeg tool keeps its options and file lists in global variables, so only one call may run at
/// a time. Parallel playlist downloads each end in an ffmpeg call; here they queue up, first come,
/// first served.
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

/// Owns the videos saved on the device, runs yt-dlp to fetch new ones, and publishes progress for the
/// transfer queue. Downloads only start when the user asks for one; playback streams instead
/// (see `PlaybackResolver`).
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

    /// Starts a download the user asked for from a menu. Progress and errors show in the Downloads tab.
    func startDownload(_ video: Video) {
        let quality = preferences.preferredQuality
        Task { _ = try? await ensureDownloaded(video: video, quality: quality, priority: .userInitiated) }
    }

    /// True while a download of this video is queued or running.
    func isDownloading(_ videoID: String) -> Bool {
        activeTasks.contains { task in
            guard task.videoID == videoID else { return false }
            switch task.state {
            case .queued, .downloading, .paused: return true
            case .completed, .failed: return false
            }
        }
    }

    /// Returns the local file URL for a downloaded video, or nil if it isn't on disk.
    /// Pure filesystem check — no I/O beyond `fileExists`. Called from SwiftUI bodies, so
    /// no logging here.
    func localFile(for videoID: String) -> URL? {
        let url = Self.fileURL(for: videoID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Either returns the existing local file URL, or downloads the video via yt-dlp and returns
    /// the freshly-written path. Coalesces parallel callers for the same `videoID`.
    ///
    /// `priority` controls where the download lands in the engine's queue. `.userInitiated` jumps
    /// ahead of any pending `.background` items (playlist Download All). The currently-running
    /// yt-dlp cannot be preempted, but the new high-priority item runs immediately after it.
    func ensureDownloaded(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        log.info("ensureDownloaded(\(video.id, privacy: .public)) — title=\"\(video.title, privacy: .public)\" quality=\(quality.rawValue, privacy: .public) priority=\(String(describing: priority), privacy: .public)")
        if let existing = localFile(for: video.id) {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): cache hit, skipping yt-dlp")
            return existing
        }

        if let inflightTask = inflight[video.id] {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): joining inflight task")
            return try await inflightTask.value
        }

        log.info("ensureDownloaded(\(video.id, privacy: .public)): checking network gate (allowCellular=\(self.preferences.allowCellularDownloads, privacy: .public))")
        try await waitForAllowedNetwork()
        log.info("ensureDownloaded(\(video.id, privacy: .public)): network gate passed, spawning download task")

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

    private func runYoutubeDLDownload(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        let startedAt = Date()
        log.info("yt-dlp[\(video.id, privacy: .public)] runYoutubeDLDownload start quality=\(quality.rawValue, privacy: .public)")
        let snapshotID = UUID().uuidString
        log.debug("yt-dlp[\(video.id, privacy: .public)] snapshotID=\(snapshotID, privacy: .public) → state=queued")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .queued,
            createdAt: .now
        ))

        let destination = Self.fileURL(for: video.id)
        let downloadsDir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        log.debug("yt-dlp[\(video.id, privacy: .public)] destination=\(destination.path, privacy: .public)")

        // Pre-download filesystem work — creating the dir and scanning for stale siblings — runs
        // on a `.utility` background task instead of blocking the main actor. With several
        // parallel downloads this saves measurable scroll-hitch time on every Download All tap.
        await Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
            } catch {
                // Best-effort — directory probably already exists from a prior download.
            }
            if let siblings = try? FileManager.default.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: nil) {
                for url in siblings where url.lastPathComponent.hasPrefix("\(stem).") {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }.value

        // yt-dlp fetches video and audio as separate files (`,` in the format string) and we join
        // them with ffmpeg afterwards, because iOS can't start the ffmpeg process yt-dlp would use.
        let formatString = Self.formatString(for: quality)
        let stemPath = destination.deletingPathExtension().path
        log.info("yt-dlp[\(video.id, privacy: .public)] format=\(formatString, privacy: .public)")
        log.debug("yt-dlp[\(video.id, privacy: .public)] → state=downloading(0)")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .downloading(progress: 0),
            createdAt: .now
        ))

        let downloaded: [YtDlp.DownloadedFile]
        do {
            let result = try await YtDlp.download(
                url: "https://www.youtube.com/watch?v=\(video.id)",
                format: formatString,
                stem: stemPath,
                fragments: max(1, min(16, preferences.concurrentFragments)),
                priority: priority == .userInitiated ? .high : .low
            ) { [weak self, videoID = video.id, videoTitle = video.title] event in
                guard let self else { return }
                Task { @MainActor in
                    self.handleProgress(
                        status: event.status ?? "",
                        downloaded: event.downloaded ?? 0,
                        total: event.total ?? 0,
                        speed: event.speed ?? 0,
                        eta: event.eta ?? 0,
                        phase: event.phase ?? "stream",
                        snapshotID: snapshotID,
                        videoID: videoID,
                        videoTitle: videoTitle
                    )
                }
            }
            downloaded = result.files
        } catch is CancellationError {
            log.info("yt-dlp[\(video.id, privacy: .public)] cancelled")
            Self.removeFiles(startingWith: "\(stem).", in: downloadsDir)
            tasks[snapshotID] = nil
            progressByVideoID.removeValue(forKey: video.id)
            publishSnapshots()
            throw CancellationError()
        } catch {
            log.error("yt-dlp[\(video.id, privacy: .public)] threw: \(String(describing: error), privacy: .public)")
            // Try YouTubeKit's own addresses before giving up.
            do {
                try await runYouTubeKitFallback(video: video, quality: quality, destination: destination, snapshotID: snapshotID)
                let dur = Date().timeIntervalSince(startedAt)
                log.info("yt-dlp[\(video.id, privacy: .public)] FALLBACK SUCCESS in \(String(format: "%.1f", dur), privacy: .public)s")
                await persistDownloaded(video: video, fileURL: destination)
                publish(snapshot: DownloadTaskSnapshot(
                    id: snapshotID, videoID: video.id, title: video.title,
                    state: .completed(destination), createdAt: .now
                ))
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    self.tasks[snapshotID] = nil
                    self.publishSnapshots()
                }
                return destination
            } catch {
                log.error("yt-dlp[\(video.id, privacy: .public)] YouTubeKit fallback also failed: \(String(describing: error), privacy: .public)")
                publish(snapshot: DownloadTaskSnapshot(
                    id: snapshotID,
                    videoID: video.id,
                    title: video.title,
                    state: .failed(error.localizedDescription),
                    createdAt: .now
                ))
                throw YouTubeServiceError.streamExtractionFailed
            }
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        log.info("yt-dlp[\(video.id, privacy: .public)] returned after \(String(format: "%.1f", elapsed), privacy: .public)s — locating output files")

        // Join video and audio, or rewrite a lone file as a clean mp4 (HLS downloads arrive as MPEG-TS).
        let videoFile = downloaded.first(where: \.hasVideo)
        let audioFile = downloaded.first { $0.hasAudio && !$0.hasVideo }
        if let main = videoFile ?? audioFile {
            do {
                let audio = videoFile == nil ? nil : audioFile.map { URL(fileURLWithPath: $0.path) }
                try await muxToDestination(main: URL(fileURLWithPath: main.path), audio: audio, destination: destination)
            } catch {
                log.error("yt-dlp[\(video.id, privacy: .public)] mux failed: \(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: destination)
            }
        }
        await Task.detached(priority: .utility) {
            for file in downloaded where file.path != destination.path {
                try? FileManager.default.removeItem(atPath: file.path)
            }
        }.value

        if !FileManager.default.fileExists(atPath: destination.path) {
            log.notice("yt-dlp[\(video.id, privacy: .public)] post-mux: destination still missing — falling back to YouTubeKit/TVHTML5")
            do {
                try await runYouTubeKitFallback(video: video, quality: quality, destination: destination, snapshotID: snapshotID)
            } catch {
                log.error("yt-dlp[\(video.id, privacy: .public)] YouTubeKit fallback also failed: \(String(describing: error), privacy: .public)")
                publish(snapshot: DownloadTaskSnapshot(
                    id: snapshotID,
                    videoID: video.id,
                    title: video.title,
                    state: .failed("Download finished but file not found"),
                    createdAt: .now
                ))
                throw YouTubeServiceError.streamExtractionFailed
            }
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        log.info("yt-dlp[\(video.id, privacy: .public)] file on disk: size=\(fileSize, privacy: .public) bytes path=\(destination.path, privacy: .public)")

        log.debug("yt-dlp[\(video.id, privacy: .public)] writing download metadata xattr")
        await persistDownloaded(video: video, fileURL: destination)

        log.debug("yt-dlp[\(video.id, privacy: .public)] → state=completed")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .completed(destination),
            createdAt: .now
        ))
        // Drop the completed entry from `tasks` after a moment so the in-progress section clears.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.tasks[snapshotID] = nil
            self.publishSnapshots()
        }

        log.info("yt-dlp[\(video.id, privacy: .public)] SUCCESS in \(String(format: "%.1f", elapsed), privacy: .public)s → \(destination.path, privacy: .public)")
        return destination
    }

    /// Renders a yt-dlp progress event into a snapshot and a log line. Called for every
    /// yt-dlp event, see `runYoutubeDLDownload`.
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
        log.debug("persistDownloaded(\(video.id, privacy: .public)) thumb=\(thumb == nil ? "nil" : "\(thumb!.count)B", privacy: .public) size=\(size, privacy: .public)")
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

    // MARK: - YouTubeKit / TVHTML5 fallback

    /// Last-resort path that runs when yt-dlp fails to produce a usable file. Uses
    /// `VideoService.fetchInfoViaTVHTML5` (which goes through `YouTubeKitClient.tvHtmlModel`
    /// — TVHTML5_SIMPLY_EMBEDDED_PLAYER context, the client profile YouTube exempts from PoT
    /// enforcement) to get fresh stream URLs, then downloads the bytes directly via
    /// `URLSession`. If only adaptive (video-only + audio-only) streams are available, the
    /// two pieces are muxed back into a single `.mp4` via the same `FFmpegRunner` we use for
    /// yt-dlp output.
    ///
    /// Why this works when yt-dlp doesn't: yt-dlp's defensive filter strips formats marked as
    /// requiring a Proof-of-Origin token before download even starts. The TVHTML5 client
    /// returns URLs that aren't tagged with that requirement, so YouTubeKit happily hands them
    /// to us and URLSession fetches them like any other HTTPS resource.
    private func runYouTubeKitFallback(video: Video, quality: VideoQuality, destination: URL, snapshotID: String) async throws {
        log.info("yt-dlp[\(video.id, privacy: .public)] fallback: fetching stream info via YouTubeKit")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID, videoID: video.id, title: video.title,
            state: .downloading(progress: 0), createdAt: .now
        ))
        phaseByVideoID[video.id] = "stream"

        let formats = await fetchFallbackFormats(videoID: video.id)
        log.info("yt-dlp[\(video.id, privacy: .public)] fallback: \(formats.count, privacy: .public) usable formats")
        guard !formats.isEmpty else {
            throw YouTubeServiceError.streamExtractionFailed
        }
        let maxHeight = Self.targetHeight(for: quality)

        try? FileManager.default.removeItem(at: destination)

        // **Strategy 1: progressive single-file format.** itag 18 (360p mp4 with both tracks)
        // ships as a single file, no mux step. Always tried first because it's the simplest
        // and fastest path when available.
        if let progressive = pickBestProgressive(formats: formats, maxHeight: maxHeight),
           let url = progressive.url {
            log.info("yt-dlp[\(video.id, privacy: .public)] fallback: progressive height=\(progressive.height ?? 0, privacy: .public)")
            try await downloadStream(from: url, to: destination, videoID: video.id, snapshotID: snapshotID, title: video.title)
            return
        }

        // **Strategy 2: adaptive — separate video-only and audio-only streams.** Required for
        // anything ≥ 720p (YouTube doesn't ship progressive at those resolutions). Download
        // both, then mux with ffmpeg `-c copy` so we get a single playable mp4.
        let videoFormat = pickBestVideoOnly(formats: formats, maxHeight: maxHeight)
        let audioFormat = pickBestAudioOnly(formats: formats)
        guard let videoFormat, let videoURL = videoFormat.url,
              let audioFormat, let audioURL = audioFormat.url else {
            log.error("yt-dlp[\(video.id, privacy: .public)] fallback: no suitable formats found")
            throw YouTubeServiceError.streamExtractionFailed
        }

        let downloadsDir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        let videoFile = downloadsDir.appendingPathComponent("\(stem).fallback.video.mp4")
        let audioFile = downloadsDir.appendingPathComponent("\(stem).fallback.audio.m4a")
        defer {
            try? FileManager.default.removeItem(at: videoFile)
            try? FileManager.default.removeItem(at: audioFile)
        }

        log.info("yt-dlp[\(video.id, privacy: .public)] fallback: adaptive video height=\(videoFormat.height ?? 0, privacy: .public)")
        phaseByVideoID[video.id] = "video"
        try await downloadStream(from: videoURL, to: videoFile, videoID: video.id, snapshotID: snapshotID, title: video.title)
        phaseByVideoID[video.id] = "audio"
        try await downloadStream(from: audioURL, to: audioFile, videoID: video.id, snapshotID: snapshotID, title: video.title)
        phaseByVideoID[video.id] = "muxing"
        progressByVideoID.removeValue(forKey: video.id)

        try await muxToDestination(main: videoFile, audio: audioFile, destination: destination)
    }

    /// Two-tier format fetch for the fallback path.
    ///
    /// 1. **`fetchInfoViaTVHTML5`** — uses `YouTubeKitClient.tvHtmlModel` (TVHTML5_SIMPLY_
    ///    EMBEDDED_PLAYER context). PoT-exempt on the video-info side. Cheap: one HTTP call, no
    ///    player-JS scrape. Caveat: the response carries `signatureCipher`-protected URLs for
    ///    some videos and YouTubeKit drops those (no JS runtime to decode them on iOS), so on
    ///    cipher-heavy content we get back zero formats.
    ///
    /// 2. **`fetchInfoWithFormats`** — uses `VideoInfosWithDownloadFormatsResponse`, which
    ///    additionally scrapes the YouTube player.js and decodes signature ciphers natively
    ///    in YouTubeKit. Slower (two HTTP calls + JS parsing) but produces direct URLs even
    ///    for cipher-protected formats. Falls through to this tier when TVHTML5 returned
    ///    nothing usable — exactly the case the Baby-Shark video hit.
    ///
    /// Either tier failing silently returns an empty array; the caller treats that as "no
    /// fallback path available" and surfaces `streamExtractionFailed`.
    private func fetchFallbackFormats(videoID: String) async -> [VideoFormat] {
        let service = VideoService()
        do {
            let info = try await service.fetchInfoViaTVHTML5(id: videoID)
            let usable = info.formats.filter { $0.url != nil }
            if !usable.isEmpty {
                log.info("[fallback] TVHTML5 returned \(info.formats.count, privacy: .public) formats, \(usable.count, privacy: .public) with URLs")
                return usable
            }
            log.notice("[fallback] TVHTML5 returned \(info.formats.count, privacy: .public) formats but 0 with direct URLs (cipher-protected); trying player.js scrape")
        } catch {
            log.notice("[fallback] TVHTML5 fetch failed: \(String(describing: error), privacy: .public); trying player.js scrape")
        }
        do {
            let result = try await service.fetchInfoWithFormats(id: videoID)
            let usable = result.formats.filter { $0.url != nil }
            log.info("[fallback] fetchInfoWithFormats returned \(result.formats.count, privacy: .public) formats, \(usable.count, privacy: .public) with URLs")
            return usable
        } catch {
            log.error("[fallback] fetchInfoWithFormats failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// Downloads a single stream to `destination` with periodic progress updates fed into
    /// `handleProgress` so the UI's progress bar moves.
    private func downloadStream(from url: URL, to destination: URL, videoID: String, snapshotID: String, title: String) async throws {
        try? FileManager.default.removeItem(at: destination)
        var request = URLRequest(url: url)
        // Match the TVHTML5_SIMPLY_EMBEDDED_PLAYER user-agent we set on `tvHtmlModel`.
        // The CDN occasionally rejects requests whose UA doesn't match the client that minted
        // the URL.
        request.setValue("Mozilla/5.0 (PlayStation; PlayStation 4/12.55) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Safari/605.1.15", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard (200..<300).contains(http.statusCode) else {
            log.error("[fallback] HTTP \(http.statusCode, privacy: .public) from \(url.host ?? "?", privacy: .public)\(url.path, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        let expected = http.expectedContentLength
        let total = expected > 0 ? Int(expected) : 0

        // Write the streamed bytes to disk in 64 KB chunks so we don't buffer the entire
        // video in memory. Emit progress on every chunk; `handleProgress` itself throttles
        // the UI publish rate to ~5/sec.
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            throw YouTubeServiceError.streamExtractionFailed
        }
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var written = 0
        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                written += buffer.count
                buffer.removeAll(keepingCapacity: true)
                handleProgress(
                    status: "downloading",
                    downloaded: written,
                    total: total,
                    speed: 0,
                    eta: 0,
                    phase: phaseByVideoID[videoID] ?? "stream",
                    snapshotID: snapshotID,
                    videoID: videoID,
                    videoTitle: title
                )
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            written += buffer.count
        }
        try handle.close()
        log.info("[fallback] wrote \(written, privacy: .public) bytes to \(destination.lastPathComponent, privacy: .public)")
    }

    /// Picks the highest-resolution progressive (single-file, both-tracks) format whose height
    /// is within the user's quality cap. nil if YouTube didn't return any combined stream.
    private func pickBestProgressive(formats: [VideoFormat], maxHeight: Int) -> VideoFormat? {
        formats
            .filter { $0.containsBothTracks && $0.url != nil }
            .filter { ($0.height ?? Int.max) <= maxHeight }
            .max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    /// Highest-resolution video-only mp4 within the cap. Prefer mp4 over webm so the downstream
    /// `ffmpeg -c copy` mux works without re-encoding.
    private func pickBestVideoOnly(formats: [VideoFormat], maxHeight: Int) -> VideoFormat? {
        let candidates = formats.filter { $0.isVideoOnly && $0.url != nil && ($0.height ?? Int.max) <= maxHeight }
        let mp4s = candidates.filter { $0.mimeType.lowercased().contains("mp4") }
        let pool = mp4s.isEmpty ? candidates : mp4s
        return pool.max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    /// Highest-bitrate audio-only m4a/mp4. Same mp4-preference rule as video to keep the mux
    /// in `-c copy` territory.
    private func pickBestAudioOnly(formats: [VideoFormat]) -> VideoFormat? {
        let candidates = formats.filter { $0.isAudioOnly && $0.url != nil }
        let mp4s = candidates.filter { $0.mimeType.lowercased().contains("mp4") || $0.mimeType.lowercased().contains("m4a") }
        let pool = mp4s.isEmpty ? candidates : mp4s
        return pool.max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
    }

    private static func targetHeight(for quality: VideoQuality) -> Int {
        // Reuse the existing `heightCap` so the format selector matches yt-dlp's argv logic.
        // `audioOnly` → 0 isn't useful for video downloads, fall back to a reasonable cap.
        let cap = quality.heightCap ?? 1080
        return cap > 0 ? cap : 1080
    }

    // MARK: - Muxing (direct ffmpeg call, no Python)

    /// Writes `main` (plus `audio`, if separate) to an mp4 without re-encoding.
    ///
    /// **Why ffmpeg and not AVFoundation:** YouTube's fragmented mp4 files come out of AVFoundation
    /// with doubled durations. `ffmpeg -c copy` rewrites them with correct timestamps.
    private func muxToDestination(main: URL, audio: URL?, destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)

        var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "warning", "-i", main.path]
        if let audio {
            args += ["-i", audio.path, "-map", "0:v:0", "-map", "1:a:0"]
        } else {
            args += ["-map", "0:v:0?", "-map", "0:a:0?"]
        }
        args += ["-c", "copy", "-movflags", "+faststart", destination.path]
        log.info("ffmpeg argv: \(args.joined(separator: " "), privacy: .public)")

        let startedAt = Date()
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

    private static func removeFiles(startingWith prefix: String, in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// A yt-dlp format string: one video, then (after the comma) one audio. H.264 and AAC come first
    /// because every iPhone plays them. `*` also accepts files that carry both tracks; `wv*` is the
    /// smallest video, for when nothing fits the limit.
    private static func formatString(for quality: VideoQuality) -> String {
        let audio = "ba[ext=m4a]/ba[acodec^=mp4a]/ba"
        if quality == .audioOnly { return audio + "/b" }
        let cap = quality.heightCap ?? 1080
        return "bv*[vcodec^=avc1][height<=\(cap)]/bv*[ext=mp4][height<=\(cap)]/bv*[height<=\(cap)]/wv*," + audio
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
