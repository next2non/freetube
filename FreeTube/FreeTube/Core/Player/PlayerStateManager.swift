import Foundation
import AVFoundation
import Combine
import Kingfisher
import OSLog
import SwiftData
import UIKit

/// CLAUDE.md §8: single source of truth for playback. Injected via SwiftUI environment.
/// Mini player and full-screen player both observe this object — neither owns its own `AVPlayer`.
///
/// Combine is used **only** here for `AVPlayer` time-observer bridging, per CLAUDE.md §2.9.
@available(iOS 17.0, *)
@MainActor
@Observable
final class PlayerStateManager {
    enum LoadState: Equatable {
        case idle
        case resolving
        /// File is being fetched. `progress` is 0…1 when known, nil during yt-dlp's mux/merge phase.
        /// `phase` labels which stream is in flight ("video", "audio", "stream") so the UI can show
        /// "Downloading video 42%" instead of two confusing identical bars in a row.
        case downloading(progress: Double?, phase: String?)
        case readyToPlay
        case failed(String)
    }

    // MARK: - Published state

    private(set) var currentVideo: Video?
    /// Cached artwork for the current video. Used both to populate `MPNowPlayingInfoCenter`
    /// (lock-screen + Control Center) and (in the future) any in-app UI that wants a UIImage rather
    /// than the SwiftUI `Image`. Refreshed when the current video changes.
    private(set) var currentArtwork: UIImage?
    private(set) var loadState: LoadState = .idle
    private(set) var isPlaying: Bool = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var miniPlayerVisible: Bool = false
    var fullScreenPresented: Bool = false

    // MARK: - AVPlayer

    /// `AVQueuePlayer` to unlock `advanceToNextItem()` and queue introspection for future preload.
    /// IMPORTANT: don't use `replaceCurrentItem(with:)` to load tracks — it's a no-op on
    /// `AVQueuePlayer` when the internal queue is empty (which is our usual state). Use the
    /// `removeAllItems()` + `insert(_:after:)` pattern via `swap(to:)` below.
    let player = AVQueuePlayer()

    // MARK: - Collaborators

    let queue: QueueManager
    private let resolver: any PlaybackResolving
    private let preferences: UserPreferences
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "PlayerStateManager")

    /// Sticky "this queue is endless" intent. Set to `true` whenever the user loads a video
    /// without explicitly skipping recommendations (Home / Search / Mini-player / row taps),
    /// and `false` for curated batch actions like playlist's Play all / Shuffle all. Drives:
    ///   1. The per-load `fillQueueWithRecommendations` call in `resolveAndPlay`.
    ///   2. The auto-advance dead-end recovery in `playNext()` — when the queue runs out and
    ///      repeat is off, we fire a fresh recs fetch using the queue's last item as a seed,
    ///      then advance once new items land. That gives the requested "endless queue" feel:
    ///      whenever you reach the latest item, recommendations refill behind it.
    private var queueAcceptsRecommendations = true

    private var timeObserver: Any?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var statusCancellable: AnyCancellable?
    private var endObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemErrorLogObservation: NSObjectProtocol?
    private var playerErrorObservation: NSKeyValueObservation?
    private var defaultRateObservation: NSKeyValueObservation?
    init(
        queue: QueueManager = QueueManager(),
        resolver: any PlaybackResolving = PlaybackResolver(),
        preferences: UserPreferences = UserPreferences()
    ) {
        self.queue = queue
        self.resolver = resolver
        self.preferences = preferences
        // Keep the audio track running when the player view goes off-screen (popup minimize, app
        // backgrounded). Without this, AVPlayer pauses video tracks as soon as their pixel buffer
        // pipeline is no longer visible, which manifests as "audio cuts out the moment you collapse
        // the mini-player." Pairs with the `.playback` AVAudioSession configured at launch.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        // Restore the last-used playback speed. `defaultRate` is what `AVPlayerViewController`'s
        // speed menu writes, and `AVPlayer.play()` resumes at this rate (not the transient `rate`).
        // Setting it *before* installObservers keeps the KVO from firing back and re-saving the
        // same value during launch.
        let savedRate = preferences.playbackRate
        player.defaultRate = savedRate.isFinite && savedRate > 0 && savedRate <= 4
            ? Float(savedRate) : 1
        installObservers()
    }

    /// Tear-down hook for tests / app lifecycle. Call before releasing the manager. We avoid `deinit`
    /// here so we don't have to reach into main-actor-isolated state from a nonisolated context.
    func tearDownObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
    }

    // MARK: - Public commands

    /// Loads a video for playback.
    ///
    /// - Parameter skipRecommendations: when `true`, suppresses the post-play "fill queue with
    ///   YouTube recommendations" call. Pass this from explicit batch actions that already
    ///   populated a curated queue — playlist's Play all / Shuffle all — so the user's queue
    ///   stays exactly what they chose. Default is `false` so single-video taps from Home /
    ///   Search / Mini-player still get the YouTube-app-style autoplay chain.
    /// Play a local file already on disk — used by the **Link** tab's completed downloads.
    ///
    /// **Why a separate entry point and not `load(video:)`:** the YouTube-shaped resolver in
    /// `resolveAndPlay` calls `DownloadManager.ensureDownloaded` which keys off `videoID` and
    /// looks for `Documents/<id>.mp4`. URL-fetched files live under `Documents/<title>.mp4`
    /// and don't have a YouTube `videoID`, so threading them
    /// through the normal path would either crash or silently re-trigger a yt-dlp download.
    /// This method skips resolution entirely — the file is already there, just play it.
    ///
    /// **What we skip vs the normal load path:** watch-history upsert (URL files aren't in
    /// the YouTube `WatchHistoryEntry` schema), queue recommendation fill (no related-video
    /// surface for arbitrary URLs), and `ensureDownloaded` (file is on disk).
    /// **What we keep:** `currentVideo` (synthetic so the mini-player title/subtitle still
    /// render), `miniPlayerVisible` flipped true so LNPopupUI shows the bar, NowPlayingCenter
    /// update for lock-screen artwork, and the standard observe/loadItem flow so errors and
    /// playback state still surface through the existing UI.
    func loadLocalFile(at fileURL: URL, title: String, source: String?, thumbnailURL: URL?) {
        cancelResolution()
        log.info("loadLocalFile path=\(fileURL.path, privacy: .public) title=\"\(title, privacy: .public)\"")
        if isPlaying { pause() }
        if !player.items().isEmpty { player.removeAllItems() }

        // Synthetic Video so the existing mini-player + FullScreenPlayer chrome (which read
        // `currentVideo` everywhere) work without conditional branches. Channel name reuses
        // the extractor ("YouTube", "Vimeo", …) — closest analogue for arbitrary URLs.
        let synthetic = Video(
            id: "fetch-" + UUID().uuidString,
            title: title,
            channelID: "",
            channelName: source ?? "Link",
            channelThumbnailURL: nil,
            thumbnailURL: thumbnailURL,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        currentVideo = synthetic
        // Bypass the queue's YouTube-related tracking — URL files don't participate in the
        // recommendation chain. setCurrent appends to the queue dataset for upcoming-up UI;
        // we just zero it for arbitrary files.
        queueAcceptsRecommendations = false
        miniPlayerVisible = true
        elapsed = 0
        duration = 0
        refreshArtwork(for: synthetic)

        let item = AVPlayerItem(url: fileURL)
        loadItem(item)
        loadState = .readyToPlay
        updateNowPlaying()
        play()
    }

    /// Stream a format from the Link preview, without saving an offline file.
    func loadRemoteMedia(_ media: RemoteMedia, streams: [MediaStream]) {
        cancelResolution()
        pause()
        player.removeAllItems()
        let video = Video(id: "fetch-" + UUID().uuidString, title: media.title,
                          channelID: "", channelName: media.uploader ?? media.extractor ?? "Link",
                          channelThumbnailURL: nil, thumbnailURL: media.thumbnailURL,
                          duration: media.duration, viewCount: nil, publishedAt: nil,
                          descriptionSnippet: media.descriptionText, isLive: media.isLive, isShort: false)
        currentVideo = video
        queueAcceptsRecommendations = false
        miniPlayerVisible = true
        elapsed = 0
        duration = 0
        loadState = .resolving
        refreshArtwork(for: video)
        let generation = playbackGeneration
        let quality = preferences.preferredQuality
        playbackTask = Task {
            for stream in streams {
                guard isCurrent(generation) else { return }
                if await tryPlayback(stream.url, quality: quality, generation: generation, userAgent: stream.userAgent) {
                    loadState = .readyToPlay
                    updateNowPlaying()
                    play()
                    return
                }
            }
            guard isCurrent(generation) else { return }
            player.removeAllItems()
            loadState = .failed("Couldn't open this stream. Choose another format in the Link tab.")
        }
    }

    func load(_ video: Video, autoplay: Bool = true, skipRecommendations: Bool = false) {
        log.info("load(\(video.id, privacy: .public)) autoplay=\(autoplay, privacy: .public) skipRecs=\(skipRecommendations, privacy: .public)")
        cancelResolution()
        queueAcceptsRecommendations = !skipRecommendations
        // Pause and tear down anything currently playing. Otherwise we'd keep streaming audio from
        // the previous video while the new one's file is downloading — which is what the user kept
        // hearing when they tapped "next" mid-download.
        if isPlaying {
            log.info("load: pausing current playback before resolving new video")
            pause()
        }
        if !player.items().isEmpty {
            log.debug("load: clearing AVQueuePlayer items (\(self.player.items().count, privacy: .public) entries)")
            player.removeAllItems()
        }
        currentVideo = video
        // Keep the queue coherent. Fresh taps from search/home append the video; subsequent calls
        // from `playNext()` / `playPrevious()` find it already there and just update `currentIndex`.
        queue.setCurrent(video)
        miniPlayerVisible = true
        loadState = .resolving
        // Wipe transport state from the previous video so a stray time-observer tick during the
        // transition (the periodic callback can fire AFTER currentVideo flips but BEFORE the new
        // AVPlayerItem is installed) doesn't carry the old item's elapsed/duration into a save —
        // that's what showed phantom progress bars on cells the user never played.
        elapsed = 0
        duration = 0
        recordWatchHistory(video: video)
        refreshArtwork(for: video)
        let generation = playbackGeneration
        playbackTask = Task { await resolveAndPlay(video: video, autoplay: autoplay, skipRecommendations: skipRecommendations, generation: generation) }
    }

    private var playbackTask: Task<Void, Never>?
    private var playbackGeneration = UUID()

    private var progressObservationTask: Task<Void, Never>?

    /// Polls `DownloadManager.shared.progressByVideoID` and updates `loadState` so the UI sees a
    /// live progress bar while the file is downloading. The dictionary updates synchronously via
    /// `@Observable`, but we still need an explicit poll loop because `loadState` lives on the
    /// player and SwiftUI views don't observe `DownloadManager` from this file's call site.
    private func startProgressObservation(for videoID: String) {
        progressObservationTask?.cancel()
        progressObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let progress = DownloadManager.shared.progressByVideoID[videoID]
                let phase = DownloadManager.shared.phaseByVideoID[videoID]
                if case .downloading = self.loadState {
                    self.loadState = .downloading(progress: progress, phase: phase)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func stopProgressObservation() {
        progressObservationTask?.cancel()
        progressObservationTask = nil
    }

    /// Upserts a `WatchHistoryEntry` so the Library's "Recents" section reflects what the user
    /// played. Same-id taps just bump `watchedAt` so the row floats to the top. The actor hop keeps
    /// the SQL write off the main thread; @Query observers see the change automatically once the
    /// background context saves.
    private func recordWatchHistory(video: Video) {
        let videoID = video.id
        let title = video.title
        let channelName = video.channelName
        let thumbnailURL = video.thumbnailURL
        Task {
            await PersistenceWriter.shared?.upsertWatchHistory(
                videoID: videoID,
                title: title,
                channelName: channelName,
                thumbnailURL: thumbnailURL
            )
        }
    }

    func play() {
        log.info("play()")
        player.play()
        isPlaying = true
    }

    func pause() {
        log.info("pause()")
        player.pause()
        isPlaying = false
    }

    func togglePlayPause() {
        log.info("togglePlayPause() (isPlaying=\(self.isPlaying, privacy: .public))")
        isPlaying ? pause() : play()
    }

    func seek(to seconds: TimeInterval) {
        log.info("seek(to: \(seconds, privacy: .public)s)")
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seekRelative(by delta: TimeInterval) {
        log.info("seekRelative(by: \(delta, privacy: .public)s)")
        seek(to: max(0, min(elapsed + delta, duration)))
    }

    func playNext() {
        log.info("playNext() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        if let next = queue.advance() {
            load(next)
            return
        }
        // Queue at end. If this queue accepts recommendations and the user hasn't asked for
        // repeat-all/repeat-one, refill from the last item's recommendations and try advancing
        // again — that's the "endless queue" behavior: every time we hit the bottom, more recs
        // refill behind us.
        guard queueAcceptsRecommendations,
              queue.repeatMode == .off,
              let seed = queue.items.last else {
            log.notice("playNext: queue at end, no recs refill (acceptsRecs=\(self.queueAcceptsRecommendations, privacy: .public), repeat=\(String(describing: self.queue.repeatMode), privacy: .public))")
            return
        }
        log.info("playNext: queue at end, refilling recs from seed=\(seed.id, privacy: .public)")
        Task { [weak self] in
            guard let self else { return }
            let countBefore = self.queue.items.count
            await self.fillQueueWithRecommendations(for: seed)
            guard self.queue.items.count > countBefore else {
                self.log.notice("playNext: refill produced no new items, giving up")
                return
            }
            if let next = self.queue.advance() {
                self.load(next)
            }
        }
    }

    func playPrevious() {
        log.info("playPrevious() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        guard let previous = queue.previous() else {
            log.notice("playPrevious: at start of queue, nothing to go back to")
            return
        }
        load(previous)
    }

    func dismiss() {
        cancelResolution()
        log.info("dismiss()")
        pause()
        miniPlayerVisible = false
        fullScreenPresented = false
        currentVideo = nil
        loadState = .idle
        player.removeAllItems()
        NowPlayingCenter.clear()
    }

    // MARK: - Internals

    /// Swap the player to a new item using the `AVQueuePlayer`-correct pattern. `replaceCurrentItem`
    /// is documented to be a no-op when the player's internal queue is empty (which is our usual
    /// state since the playable URL is short-lived and we never preload), so we always tear the
    /// queue down to nothing first and then insert. Also wires KVO so we hear about decode/auth
    /// failures the moment they happen (CoreMedia's `CFByteFlume err=-12939` style messages don't
    /// surface a structured `NSError` otherwise).
    private func loadItem(_ item: AVPlayerItem) {
        log.info("loadItem: removeAllItems + insert")
        player.removeAllItems()
        player.insert(item, after: nil)
        log.debug("loadItem: queue size after insert=\(self.player.items().count, privacy: .public)")
        observe(item: item)
    }

    private func observe(item: AVPlayerItem) {
        itemStatusObservation?.invalidate()
        if let token = itemErrorLogObservation { NotificationCenter.default.removeObserver(token) }

        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.player.currentItem === item else { return }
                switch item.status {
                case .unknown:
                    self.log.info("AVPlayerItem status: unknown")
                case .readyToPlay:
                    self.log.info("AVPlayerItem status: readyToPlay (duration=\(item.duration.seconds, privacy: .public)s)")
                case .failed:
                    let err = item.error as NSError?
                    self.log.error("AVPlayerItem status: FAILED domain=\(err?.domain ?? "?", privacy: .public) code=\(err?.code ?? 0, privacy: .public)")
                    if self.loadState == .readyToPlay {
                        self.loadState = .failed("The stream stopped playing. Tap the video again to retry.")
                    }
                @unknown default:
                    break
                }
            }
        }

        itemErrorLogObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            guard let entry = item?.errorLog()?.events.last else { return }
            self?.log.error("AVPlayerItem error-log: domain=\(entry.errorDomain, privacy: .public) code=\(entry.errorStatusCode, privacy: .public)")
        }
    }

    private func cancelResolution() {
        playbackTask?.cancel()
        playbackTask = nil
        playbackGeneration = UUID()
        stopProgressObservation()
    }

    private func isCurrent(_ generation: UUID) -> Bool {
        !Task.isCancelled && playbackGeneration == generation
    }

    private func resolveAndPlay(video: Video, autoplay: Bool, skipRecommendations: Bool, generation: UUID) async {
        let quality = preferences.preferredQuality
        var opened = false
        var extractionFailure: String?
        var stopRetrying = false
        if let local = DownloadManager.shared.localFile(for: video.id) {
            opened = await tryPlayback(local, quality: quality, generation: generation)
        }
        guard isCurrent(generation) else { return }
        // Stream first for all videos that are not already on disk.
        if !opened {
            loadState = .resolving
            let result = await tryStreams(videoID: video.id, quality: quality, generation: generation)
            opened = result.opened
            extractionFailure = result.failure
            stopRetrying = result.stopRetrying
        }
        guard isCurrent(generation) else { return }
        // Only after exhausting native streaming do we save a file, if the user allows it.
        if !opened && !stopRetrying && preferences.downloadIfStreamingFails && !video.isLive {
            player.removeAllItems()
            loadState = .downloading(progress: nil, phase: "fallback")
            startProgressObservation(for: video.id)
            do {
                let local = try await DownloadManager.shared.ensureDownloaded(
                    video: video, quality: quality, priority: .userInitiated)
                opened = await tryPlayback(local, quality: quality, generation: generation)
            } catch {
                log.error("Fallback download failed: \(error.localizedDescription, privacy: .private)")
            }
            guard isCurrent(generation) else { return }
            stopProgressObservation()
        }
        guard isCurrent(generation) else { return }
        guard opened else {
            player.removeAllItems()
            let message = !stopRetrying && preferences.downloadIfStreamingFails && !video.isLive
                ? "Streaming and the fallback download both failed."
                : "Couldn't open a playable stream."
            loadState = .failed(message + (extractionFailure.map { " " + $0 } ?? " Check the diagnostic log."))
            return
        }
        loadState = .readyToPlay
        updateNowPlaying()
        if autoplay { play() }
        if !skipRecommendations {
            Task { [weak self] in
                await self?.fillQueueWithRecommendations(for: video, generation: generation)
            }
        }
    }

    /// AVPlayer reads the remote URL directly with the source's documented User-Agent option;
    /// no complete file is written to Downloads.
    /// A URL returned by an extractor is not proof it plays. Wait for AVFoundation to
    /// report readiness before declaring success; try another format when it fails.
    private func tryPlayback(_ url: URL, quality: VideoQuality, generation: UUID, userAgent: String? = nil, readinessSeconds: Int = 12) async -> Bool {
        guard isCurrent(generation) else { return false }
        guard url.isFileURL || url.scheme?.lowercased() == "https" else { return false }
        let options: [String: Any] = userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] } ?? [:]
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
        if !url.isFileURL, let height = quality.heightCap, height > 0 {
            item.preferredMaximumResolution = CGSize(width: CGFloat(height) * 16 / 9, height: CGFloat(height))
        }
        return await waitUntilReady(item, generation: generation, seconds: readinessSeconds)
    }

    private func waitUntilReady(_ item: AVPlayerItem, generation: UUID, seconds: Int = 12) async -> Bool {
        guard isCurrent(generation) else { return false }
        loadItem(item)
        for _ in 0..<(seconds * 8) {
            guard isCurrent(generation), player.currentItem === item else { return false }
            if item.status == .readyToPlay { return true }
            if item.status == .failed {
                let error = item.error as NSError?
                log.notice("candidate failed domain=\(error?.domain ?? "unknown", privacy: .public) code=\(error?.code ?? 0, privacy: .public)")
                return false
            }
            try? await Task.sleep(for: .milliseconds(125))
        }
        log.notice("candidate timed out before ready")
        return false
    }

    private func tryStreams(videoID: String, quality: VideoQuality, generation: UUID) async -> (opened: Bool, failure: String?, stopRetrying: Bool) {
        let service = MediaSourceService()
        var extractionFailure: String?
        var stopRetrying = false
        var seen = Set<MediaStream>()
        var adaptive: [(MediaStream, MediaStream)] = []
        // Start the alternate metadata request while the native stream is opening.
        // Cancel if native playback succeeds; this never downloads a complete video.
        let alternate = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(500))
            return try await service.resolve(videoID: videoID, tier: .alternate)
        }
        defer { alternate.cancel() }
        for tier in MediaSourceService.Tier.allCases {
            guard isCurrent(generation) else { return (false, extractionFailure, stopRetrying) }
            do {
                let source: MediaSource
                if tier == .alternate { source = try await alternate.value }
                else { source = try await service.resolve(videoID: videoID, tier: tier) }
                if quality != .audioOnly, let v = source.video(quality: quality).first, let a = source.audio.first {
                    adaptive.append((v, a))
                }
                for stream in source.direct(quality: quality).prefix(4) where seen.insert(stream).inserted {
                    guard isCurrent(generation) else { return (false, extractionFailure, stopRetrying) }
                    log.info("trying \(tier.rawValue, privacy: .public) \(String(describing: stream.kind), privacy: .public)")
                    if await tryPlayback(stream.url, quality: quality, generation: generation, userAgent: stream.userAgent, readinessSeconds: tier == .extractor ? 12 : 7) { return (true, nil, false) }
                }
            } catch {
                if tier == .extractor {
                    stopRetrying = (error as? MediaExtractionFailure)?.shouldStopRetrying == true
                    extractionFailure = (error as? MediaExtractionFailure)?.errorDescription
                        ?? (error as? YtDlpRuntime.RuntimeError)?.errorDescription
                }
                let category = (error as? MediaExtractionFailure)?.rawValue ?? "unavailable"
                log.notice("stream source \(tier.rawValue, privacy: .public) failed category=\(category, privacy: .public)")
            }
        }
        // Separate MP4 audio/video tracks can sometimes be streamed together as an
        // AVFoundation composition. Try this only after ordinary HLS/progressive streams.
        // Earlier tiers can return unusable tracks; do not discard later ones.
        // Verification and rate-limit responses are not a reason to retry the source.
        if stopRetrying { return (false, extractionFailure, true) }
        for pair in adaptive.reversed() {
            guard isCurrent(generation) else { return (false, extractionFailure, stopRetrying) }
            if await tryAdaptivePlayback(video: pair.0, audio: pair.1, generation: generation) { return (true, nil, false) }
        }
        return (false, extractionFailure, stopRetrying)
    }

    private func tryAdaptivePlayback(video: MediaStream, audio: MediaStream, generation: UUID) async -> Bool {
        let videoOptions: [String: Any] = video.userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] } ?? [:]
        let audioOptions: [String: Any] = audio.userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] } ?? [:]
        let va = AVURLAsset(url: video.url, options: videoOptions)
        let aa = AVURLAsset(url: audio.url, options: audioOptions)
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            va.cancelLoading()
            aa.cancelLoading()
        }
        defer { timeout.cancel() }
        do {
            async let videos = va.loadTracks(withMediaType: .video)
            async let audios = aa.loadTracks(withMediaType: .audio)
            let (videoTracks, audioTracks) = try await (videos, audios)
            guard let v = videoTracks.first, let a = audioTracks.first, isCurrent(generation) else { return false }
            async let vr = v.load(.timeRange)
            async let ar = a.load(.timeRange)
            let (videoRange, audioRange) = try await (vr, ar)
            let duration = CMTimeMinimum(videoRange.duration, audioRange.duration)
            guard duration.seconds.isFinite, duration.seconds > 0, isCurrent(generation) else { return false }

            let composition = AVMutableComposition(urlAssetInitializationOptions: videoOptions)
            guard let vt = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let at = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return false }
            try vt.insertTimeRange(CMTimeRange(start: videoRange.start, duration: duration), of: v, at: .zero)
            try at.insertTimeRange(CMTimeRange(start: audioRange.start, duration: duration), of: a, at: .zero)
            timeout.cancel()
            return await waitUntilReady(AVPlayerItem(asset: composition), generation: generation)
        } catch {
            log.notice("adaptive remote composition not playable")
            return false
        }
    }

    /// Fetches `MoreVideoInfosResponse` for the current video and appends the recommended videos to
    /// the queue. This is what makes the player behave like the YouTube app: tap any video and a
    /// fresh "up next" queue is ready to advance when the current track ends.
    private func fillQueueWithRecommendations(for seed: Video, generation: UUID? = nil) async {
        do {
            let info = try await VideoService().fetchMoreInfo(id: seed.id)
            // Only append recommendations that aren't already queued, preserving the user's own
            // ordering if they came from a "Play all" playlist load.
            if let generation, !isCurrent(generation) { return }
            let existingIDs = Set(queue.items.map(\.id))
            let toAppend = info.recommended.filter { !existingIDs.contains($0.id) }
            for rec in toAppend {
                queue.append(rec)
            }
            log.info("Queued \(toAppend.count, privacy: .public) recommendations for \(seed.id, privacy: .public)")
        } catch {
            log.notice("Recommendation fetch failed for \(seed.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func installObservers() {
        // Periodic time observation via Combine-friendly bridging.
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            Task { @MainActor in
                self.elapsed = time.seconds.isFinite ? time.seconds : 0
                if let item = self.player.currentItem {
                    let total = item.duration.seconds
                    if total.isFinite { self.duration = total }
                }
                self.updateNowPlaying()
            }
        }

        // Auto-advance on item end.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.preferences.autoplayNext, self.currentVideo?.id.hasPrefix("fetch-") != true { self.playNext() }
            }
        }

        // Mirror AVPlayer's transport state into our `isPlaying` flag so the custom transport row
        // under the video title (and the popup-bar play/pause glyph) reflects taps on the native
        // AVPlayerViewController controls. Without this, hitting the native pause button on the
        // video surface left our SwiftUI button showing "Pause" forever.
        // Persist user-driven speed changes from AVPlayerViewController's built-in speed menu.
        // The menu writes to `defaultRate`; KVO catches the write and we save it to prefs so the
        // next app launch starts at the same speed.
        defaultRateObservation = player.observe(\.defaultRate, options: [.new]) { [weak self] _, change in
            guard let self else { return }
            guard let newValue = change.newValue else { return }
            let rate = Double(newValue)
            // Sanity: defaultRate of 0 would mean "paused on play()" which YouTube/AVPlayerViewController
            // never offers as a user option. Ignore any such bogus write.
            guard rate > 0 else { return }
            Task { @MainActor in
                if abs(rate - self.preferences.playbackRate) > 0.001 {
                    self.log.info("playbackRate changed → \(rate, privacy: .public) (persisting)")
                    self.preferences.playbackRate = rate
                }
            }
        }

        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] avPlayer, _ in
            guard let self else { return }
            let status = avPlayer.timeControlStatus
            Task { @MainActor in
                switch status {
                case .playing:
                    if !self.isPlaying {
                        self.log.info("KVO timeControlStatus → playing (sync isPlaying=true)")
                        self.isPlaying = true
                    }
                case .paused:
                    if self.isPlaying {
                        self.log.info("KVO timeControlStatus → paused (sync isPlaying=false)")
                        self.isPlaying = false
                    }
                case .waitingToPlayAtSpecifiedRate:
                    // Buffering / stalled. Treat as "playing" so the UI still shows pause icon,
                    // matching what the native AVPlayerViewController shows.
                    if !self.isPlaying {
                        self.isPlaying = true
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    private func updateNowPlaying() {
        guard let video = currentVideo else { return }
        NowPlayingCenter.update(
            title: video.title,
            artist: video.channelName,
            duration: duration,
            elapsed: elapsed,
            rate: isPlaying ? 1.0 : 0.0,
            artwork: currentArtwork
        )
    }

    /// Resolves an artwork image for the given video and stores it in `currentArtwork`. Tries three
    /// sources in order:
    ///  1. Kingfisher's in-memory cache for the video's `thumbnailURL` (synchronous → no flicker).
    ///  2. `DownloadsStore`'s xattr-stored compressed thumbnail (for videos played from the Downloads tab,
    ///     where the constructed `Video` has `thumbnailURL == nil`).
    ///  3. Async network/disk fetch through Kingfisher.
    /// Clears artwork immediately so the previous video's preview doesn't linger on the lock screen.
    private func refreshArtwork(for video: Video) {
        currentArtwork = nil

        if let url = video.thumbnailURL,
           let cached = ImageCache.default.retrieveImageInMemoryCache(forKey: url.cacheKey) {
            currentArtwork = cached
            updateNowPlaying()
            return
        }

        // Xattr fallback for downloaded-only videos. `DownloadsStore.thumbnail(forVideoID:)`
        // is synchronous (the entries snapshot lives in memory) so we can decode + assign
        // inline rather than through a Task / background actor.
        let videoID = video.id
        if let data = DownloadsStore.shared.thumbnail(forVideoID: videoID),
           let image = UIImage(data: data) {
            currentArtwork = image
            updateNowPlaying()
        }

        // Async network/disk fetch as last resort.
        guard let url = video.thumbnailURL else { return }
        KingfisherManager.shared.retrieveImage(with: url) { [weak self, videoID = video.id] result in
            guard case .success(let value) = result else { return }
            Task { @MainActor in
                guard let self else { return }
                // Drop the result if the user switched videos while the fetch was inflight.
                guard self.currentVideo?.id == videoID else { return }
                self.currentArtwork = value.image
                self.updateNowPlaying()
            }
        }
    }
}
