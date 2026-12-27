import AVFoundation
import CryptoKit
import PythonKit
import Foundation
import OSLog

/// Downloads a chosen `RemoteFormat` (from `YtDlpInfoService.probe`) to a file on disk.
/// Used by the **Link** tab. Independent of the YouTube-specific `DownloadManager` so
/// non-YouTube workflows don't drag along Video / SwiftData / queue-priority concerns.
///
/// Direct files use Foundation's native download API. Fragmented streams use yt-dlp's
/// native fragment downloader; FFmpeg only assembles or converts staged local files.
/// **Output location.** Files land at `Documents/<sanitized title>.<ext>`, alongside
/// YouTube downloads. Visible in the Files app, surfaced by `DownloadsStore`'s scan.
@available(iOS 17.0, *)
@Observable
@MainActor
final class URLDownloadManager {
    static let shared = URLDownloadManager()

    /// In-flight or recently completed downloads keyed by the original URL the user
    /// pasted. Keying by URL (instead of mediaID + formatID like before) lets the
    /// `FetchScreen` queue join cleanly against `RecentFetchURL` entries with the same key —
    /// one row per URL, regardless of how many format combinations the user tried.
    private(set) var jobs: [String: FetchJob] = [:]

    /// Live `Task` handles so `cancel(url:)` can actually stop the in-flight download
    /// (instead of just hiding the row). Cleared on completion/failure/cancellation.
    @ObservationIgnored private var taskHandles: [String: Task<URL, Error>] = [:]

    // `nonisolated` so the off-main execute() chain (downloadDirect's byte loop in
    // particular) can read these without hopping back to the main actor for every log
    // line / cookie peek.
    @ObservationIgnored private nonisolated let log = AppLog(subsystem: "com.leshko.freetube", category: "URLDownloadManager")
    @ObservationIgnored private nonisolated let preferences = UserPreferences()

    private init() {}

    // MARK: - Public surface

    /// Kicks off a download for the user's explicit (video, audio) selection from the
    /// Preview screen. Either format may be nil:
    ///   - `video == nil && audio != nil` → audio-only download (e.g. user picked "None"
    ///     for video).
    ///   - `video != nil && audio == nil` → video as-is (silent if video-only; with embedded
    ///     audio if the picked format is progressive).
    ///   - both non-nil:
    ///     - same `format.id` → single download (the format is progressive — no muxing).
    ///     - different IDs and `video.isVideoOnly` → download both, mux with `ffmpeg -c copy`.
    ///     - different IDs and `video.isProgressive` → download video only, audio choice is
    ///       ignored (the progressive already has audio baked in). We surface this in logs.
    ///   - both nil → throws immediately; the UI's Download button should be disabled in
    ///     that case anyway.
    ///
    /// Returns the job key (the `originalURL`) for the UI to subscribe to `jobs[key]`.
    /// Coalesces concurrent calls — a second tap while a download is already running for
    /// the same URL is a no-op.
    ///
    /// `originalURL` is the string the user typed/pasted (the recents key). We use it as
    /// both the dict key here AND the join key against `UserPreferences.recentFetchURLs`
    /// — that way the queue row in `FetchScreen` finds the live job for a recents entry
    /// just by URL string, no separate index needed.
    @discardableResult
    func startDownload(originalURL: String, media: RemoteMedia, video: RemoteFormat?, audio: RemoteFormat?, conversion: ConversionOptions = ConversionOptions()) -> String {
        let key = originalURL
        if let existing = jobs[key], !existing.state.isTerminal { return key }

        let job = FetchJob(
            key: key,
            mediaTitle: media.title,
            formatLabel: Self.summaryLabel(video: video, audio: audio),
            state: .queued,
            startedAt: .now
        )
        jobs[key] = job

        // **Publish to the shared transfer queue** so the active download shows up in
        // Downloads tab alongside any YouTube downloads. The snapshot id carries a
        // `"fetch-"` prefix so the cancel router in `DownloadsViewModel.cancel` knows to
        // call back into `URLDownloadManager.cancel(url:)` instead of the YouTube path.
        // `videoID` carries the original URL so the router can find the job.
        publishExternalSnapshot(originalURL: originalURL, title: media.title, state: .queued)

        // **Detached** so the worker runs off the main actor. With the class marked
        // `@MainActor`, a plain `Task { }` here would inherit MainActor isolation
        // (CLAUDE.md §15.12), pinning the entire URLSession byte-loop and ffmpeg
        // orchestration to the main thread. `execute` and the helpers it calls are all
        // `nonisolated` — they hop back to main only via `await updateState(...)` for
        // the few `@Observable jobs[key]` writes.
        let fragments = max(1, min(16, preferences.concurrentFragments))
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { throw FetchError.missingURL }
            return try await self.execute(media: media, video: video, audio: audio, conversion: conversion, key: key, fragments: fragments)
        }
        taskHandles[key] = task

        // Observer task: awaits the worker and writes the terminal state. Kept off the
        // download task itself so cancellation propagates cleanly without an extra `try`.
        Task { [weak self] in
            guard let self else { return }
            var settled = self.jobs[key]
            do {
                let url = try await task.value
                settled?.state = .completed(url)
                if let job = settled { self.jobs[key] = job }
                self.taskHandles[key] = nil
                self.persistCompletion(originalURL: originalURL, media: media, fileURL: url)
                self.publishExternalSnapshot(originalURL: originalURL, title: media.title, state: .completed(url))
                self.scheduleSnapshotRemoval(originalURL: originalURL)
                self.log.info("[fetch] DONE key=\(key, privacy: .private) → \(url.lastPathComponent, privacy: .public)")
            } catch is CancellationError {
                settled?.state = .failed("Cancelled")
                if let job = settled { self.jobs[key] = job }
                self.taskHandles[key] = nil
                self.publishExternalSnapshot(originalURL: originalURL, title: media.title, state: .failed("Cancelled"))
                self.scheduleSnapshotRemoval(originalURL: originalURL)
                self.log.info("[fetch] CANCELLED key=\(key, privacy: .private)")
            } catch {
                settled?.state = .failed(error.localizedDescription)
                if let job = settled { self.jobs[key] = job }
                self.taskHandles[key] = nil
                self.publishExternalSnapshot(originalURL: originalURL, title: media.title, state: .failed(error.localizedDescription))
                self.scheduleSnapshotRemoval(originalURL: originalURL)
                self.log.error("[fetch] FAILED key=\(key, privacy: .private): \(error.localizedDescription, privacy: .private)")
            }
        }

        return key
    }

    /// Preserve indeterminate progress and post-processing in the shared queue.
    private func publishExternalSnapshot(originalURL: String, title: String, state: FetchJob.State) {
        let snapshotState: DownloadTaskSnapshot.State = {
            switch state {
            case .queued: return .queued
            case .downloading(let p, let phase): return .downloading(progress: p, phase: phase)
            case .processing(let phase): return .processing(phase)
            case .completed(let url): return .completed(url)
            case .failed(let msg): return .failed(msg)
            }
        }()
        DownloadManager.shared.publishExternal(snapshot: DownloadTaskSnapshot(
            id: Self.transferSnapshotID(originalURL: originalURL),
            videoID: originalURL, // used as the cancel-routing key in DownloadsViewModel
            title: title,
            state: snapshotState,
            createdAt: .now
        ))
    }

    /// Stable id for a URL's transfer-queue snapshot. Prefix lets `DownloadsViewModel.cancel`
    /// detect URL-sourced snapshots and route cancellation back here.
    nonisolated static func transferSnapshotID(originalURL: String) -> String {
        "fetch-" + originalURL
    }

    /// Match the YouTube flow's "completed → fades after 2s" behavior so the transfer queue
    /// doesn't accumulate finished URL rows. The FetchScreen recents list owns the persistent
    /// "downloaded files" view; the transfer queue is for in-flight only.
    private func scheduleSnapshotRemoval(originalURL: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            DownloadManager.shared.removeExternalSnapshot(id: Self.transferSnapshotID(originalURL: originalURL))
        }
    }

    /// Cancel Foundation transfers immediately. Python and FFmpeg operations must return
    /// before their worker can stop; cancellation prevents publication of their output.
    ///
    /// Idempotent — calling cancel on a job that already terminated is a no-op.
    func cancel(url: String) {
        guard let task = taskHandles[url] else {
            // No live task — still allow dismissing a terminal job from the UI.
            jobs[url] = nil
            return
        }
        log.info("[fetch] cancel requested for url=\(url, privacy: .private)")
        task.cancel()
        // Don't remove the job entry — the observer Task will land in the `is CancellationError`
        // branch above and write a terminal `.failed("Cancelled")` state, which the UI uses
        // to show the "Redownload" button.
    }

    /// Display label for the active job's "what we're downloading" caption.
    private nonisolated static func summaryLabel(video: RemoteFormat?, audio: RemoteFormat?) -> String {
        switch (video, audio) {
        case (let v?, let a?) where v.id != a.id: return "\(v.label) + \(a.label)"
        case (let v?, _): return v.label
        case (_, let a?): return a.label
        case (nil, nil): return "(nothing selected)"
        }
    }

    /// Drops a finished/failed job from the in-memory dict. The file on disk and the
    /// `RecentFetchURL` entry are NOT touched — the recents row keeps showing the result
    /// from its persisted `localFilename`. Used by the row's per-state controls when the
    /// user wants to clear a stale failure message before retrying.
    func dismiss(key: String) {
        jobs[key] = nil
    }

    /// Resolves a persisted relative filename (stored on `RecentFetchURL.localFilename`) to
    /// the absolute path under Documents. Returns nil if the file no longer exists
    /// (e.g. user freed space via Files.app while the app was backgrounded).
    nonisolated static func resolveLocalFile(filename: String) -> URL? {
        let url = fetchDirectory().appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Writes the completed download's metadata to two places:
    ///   1. **`RecentFetchURL` list** in `UserPreferences` — the FetchScreen row reads
    ///      this for thumbnail/title/extractor when the in-memory `FetchJob` is gone
    ///      (cleared on next probe, dropped at next launch).
    ///   2. **File extended attributes** via `DownloadsStore.write` — so the file appears
    ///      in the Downloads-tab "Saved on device" section alongside YouTube downloads.
    ///      `videoID` is the original URL string (acts as the unique source identifier);
    ///      `originalURL` is also stored so `DownloadsScreen` can branch behavior (tap →
    ///      `loadLocalFile` instead of YouTube resolver, Open-in-browser → source page).
    private func persistCompletion(originalURL: String, media: RemoteMedia, fileURL: URL) {
        let filename = fileURL.lastPathComponent

        var list = preferences.recentFetchURLs
        if let idx = list.firstIndex(where: { $0.url == originalURL }) {
            list[idx].localFilename = filename
            list[idx].title = media.title
            list[idx].extractor = media.extractor
            list[idx].thumbnailURL = media.thumbnailURL?.absoluteString
            list[idx].lastUsedAt = .now
        } else {
            list.insert(RecentFetchURL(
                url: originalURL,
                title: media.title,
                extractor: media.extractor,
                thumbnailURL: media.thumbnailURL?.absoluteString,
                localFilename: filename,
                lastUsedAt: .now
            ), at: 0)
        }
        preferences.recentFetchURLs = list

        let extractor = media.extractor ?? media.uploader ?? "Link"
        let thumbURL = media.thumbnailURL
        Task { @MainActor in
            // Fetch the thumbnail bytes (best-effort). `DownloadsStore.write` will
            // downscale + JPEG-compress to ~10 KB before embedding in the xattr.
            let thumbData: Data? = await {
                guard let url = thumbURL else { return nil }
                return try? await URLSession.shared.data(from: url).0
            }()
            DownloadsStore.shared.write(
                videoID: originalURL,
                title: media.title,
                channelName: extractor,
                formatID: "url-fetch",
                originalURL: originalURL,
                rawThumbnail: thumbData,
                at: fileURL
            )
        }
    }

    // MARK: - Execution

    private nonisolated func execute(media: RemoteMedia, video: RemoteFormat?, audio: RemoteFormat?, conversion: ConversionOptions, key: String, fragments: Int) async throws -> URL {
        let fetchDir = Self.fetchDirectory()
        try FileManager.default.createDirectory(at: fetchDir, withIntermediateDirectories: true)
        let baseName = Self.uniqueBaseName(media: media, originalURL: key)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("FreeTubeLink-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        // Resolve the three cases the public-API doc-comment enumerates. After this block,
        // `mode` carries everything `execute` needs to dispatch without re-doing the
        // policy logic at every call site.
        let mode: Mode
        switch (video, audio) {
        case (nil, nil):
            throw FetchError.missingURL
        case (let v?, nil):
            mode = .single(format: v, audioOnly: false)
        case (nil, let a?):
            mode = .single(format: a, audioOnly: true)
        case (let v?, let a?):
            // Same format ID on both → progressive that satisfies both selections, single download.
            // Different IDs but video is progressive → audio is redundant; download video as-is and log a notice.
            // Different IDs and video is video-only → adaptive split, download both + mux.
            if v.id == a.id {
                mode = .single(format: v, audioOnly: false)
            } else if v.isProgressive {
                log.notice("[fetch] video format \(v.id, privacy: .public) is progressive — ignoring separate audio selection \(a.id, privacy: .public)")
                mode = .single(format: v, audioOnly: false)
            } else {
                mode = .adaptive(video: v, audio: a)
            }
        }

        let output: URL
        switch mode {
        case .single(let format, let audioOnly):
            output = try await downloadSingle(format: format, audioOnly: audioOnly, conversion: conversion,
                                              baseName: baseName, staging: staging, key: key, fragments: fragments, duration: media.duration)
        case .adaptive(let videoFmt, let audioFmt):
            output = try await downloadAdaptive(video: videoFmt, audio: audioFmt, conversion: conversion,
                                                baseName: baseName, staging: staging, key: key, fragments: fragments, duration: media.duration)
        }
        try Task.checkCancellation()
        guard Self.nonempty(output) else { throw FetchError.invalidMedia }
        if ["mp4", "m4a", "mp3"].contains(output.pathExtension.lowercased()) {
            let asset = AVURLAsset(url: output)
            guard (try? await asset.load(.isPlayable)) == true else { throw FetchError.invalidMedia }
            if video != nil {
                guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { throw FetchError.invalidMedia }
            }
            if audio != nil || video?.hasAudio == true {
                guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { throw FetchError.invalidMedia }
            }
        }
        let destination = fetchDir.appendingPathComponent(output.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: output)
        } else {
            try FileManager.default.moveItem(at: output, to: destination)
        }
        return destination
    }

    private enum Mode {
        case single(format: RemoteFormat, audioOnly: Bool)
        case adaptive(video: RemoteFormat, audio: RemoteFormat)
    }

    private nonisolated func downloadSingle(format: RemoteFormat, audioOnly: Bool, conversion: ConversionOptions,
                                             baseName: String, staging: URL, key: String, fragments: Int, duration: Double?) async throws -> URL {
        let phase = format.protocolKind == .https ? "Media" : "Media (estimated)"
        let meter = try await beginProgress(key: key, phase: phase, weights: ["media": 1])
        let source = try await downloadAny(format: format, staging: staging, key: key, meter: meter,
                                           track: "media", fragments: fragments, duration: duration)
        try await updateState(key: key, .processing("Preparing media…"))
        let ext = audioOnly ? (conversion.audioToMP3 ? "mp3" : Self.safeExtension(source.pathExtension)) : "mp4"
        let destination = staging.appendingPathComponent("\(baseName).\(ext)")
        let nativeMP4 = source.pathExtension.lowercased() == "mp4" && (!format.hasAudio || Self.isAAC(format.acodec))
        let needsProcessing = conversion.requiresReencode(audioOnly: audioOnly, format: format)
            || (!audioOnly && !nativeMP4)
            || format.protocolKind == .hls
        if !needsProcessing {
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
        var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "warning", "-i", source.path]
        if audioOnly {
            args += ["-vn", "-map", "0:a:0"] + Self.audioCodecArgs(codec: format.acodec, conversion: conversion, mp4: ext == "m4a")
        } else {
            args += ["-map", "0:v:0", "-map", "0:a:0?"] + Self.videoCodecArgs(conversion: conversion)
            if format.hasAudio { args += Self.audioCodecArgs(codec: format.acodec, conversion: conversion, mp4: true) }
        }
        if ["mp4", "m4a"].contains(ext) { args += ["-movflags", "+faststart"] }
        args.append(destination.path)
        try await runFFmpeg(args, destination: destination)
        return destination
    }

    private nonisolated func downloadAdaptive(video: RemoteFormat, audio: RemoteFormat, conversion: ConversionOptions,
                                               baseName: String, staging: URL, key: String, fragments: Int, duration: Double?) async throws -> URL {
        // Separate native files can transfer simultaneously; Python calls remain serialized.
        let weights: [String: Double]
        if let v = video.filesize, v > 0, let a = audio.filesize, a > 0 {
            weights = ["video": Double(v), "audio": Double(a)]
        } else { weights = ["video": 1, "audio": 1] }
        let meter = try await beginProgress(key: key, phase: "Video + audio (estimated)", weights: weights)
        async let videoFile = downloadAny(format: video, staging: staging, key: key, meter: meter,
                                          track: "video", fragments: fragments, duration: duration)
        async let audioFile = downloadAny(format: audio, staging: staging, key: key, meter: meter, track: "audio",
                                          fragments: video.protocolKind == .https && audio.protocolKind == .https ? 1 : fragments,
                                          duration: duration)
        let (v, a) = try await (videoFile, audioFile)
        try await updateState(key: key, .processing("Combining video + audio…"))
        let destination = staging.appendingPathComponent("\(baseName).mp4")
        var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "warning",
                    "-i", v.path, "-i", a.path, "-map", "0:v:0", "-map", "1:a:0"]
        args += Self.videoCodecArgs(conversion: conversion)
        args += Self.audioCodecArgs(codec: audio.acodec, conversion: conversion, mp4: true)
        args += ["-movflags", "+faststart", destination.path]
        try await runFFmpeg(args, destination: destination)
        return destination
    }

    private nonisolated func runFFmpeg(_ args: [String], destination: URL, duration: Double? = nil,
                                      progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        let exit = await FFmpegRunner.shared.run(args, duration: duration, progress: progress)
        try Task.checkCancellation()
        guard exit == 0, Self.nonempty(destination) else { throw FetchError.muxFailed(exit: Int(exit)) }
    }

    private nonisolated func downloadAny(format: RemoteFormat, staging: URL, key: String, meter: TransferProgressMeter,
                                          track: String, fragments: Int, duration: Double?) async throws -> URL {
        guard format.protocolKind != .unsupported else { throw FetchError.unsupportedProtocol(format.rawProtocol) }
        let folder = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if format.protocolKind == .https, let url = format.url {
            let file = folder.appendingPathComponent("media.\(Self.safeExtension(format.ext))")
            do {
                try await MediaFileTransfer.fetch(url: url, userAgent: format.userAgent, destination: file,
                                                  sizeHint: format.filesize, parallelism: fragments) { written, total in
                    meter.report(track: track, fraction: TransferProgress.fraction(received: written, total: total))
                }
                meter.report(track: track, fraction: 1)
                return file
            } catch {
                try Task.checkCancellation()
                // A new extraction refreshes an expired URL; never retry rate limits.
                if let failure = error as? MediaFileTransfer.Failure, case .http(429) = failure { throw error }
                log.notice("direct transfer unavailable; refreshing selected format")
            }
        }
        // A DASH format URL is not necessarily an MPD manifest. Let yt-dlp handle fragment
        // order, initialization segments, retries and concurrent-fragments itself.
        let template = folder.appendingPathComponent("selected.%(ext)s").path
        let argv = ["--ignore-config", "--no-playlist", "--no-simulate", "--socket-timeout", "20",
                    "--ffmpeg-location", "/dev/null/no-ffmpeg", "--fixup", "never",
                    "--hls-prefer-native", "--concurrent-fragments", String(fragments),
                    "-f", format.id, "-o", template, "--", key]
        do {
            try await PythonRunner.shared.run(argv: argv, progress: { event in
                guard event.status == "downloading" || event.status == "finished" else { return }
                meter.report(track: track, fraction: event.fraction)
            }, log: { _, _ in })
            try Task.checkCancellation()
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            if let file = files.first(where: { $0.deletingPathExtension().lastPathComponent == "selected" &&
                !["part", "ytdl", "json"].contains($0.pathExtension.lowercased()) && Self.nonempty($0) }) {
                meter.report(track: track, fraction: 1)
                return file
            }
        } catch {
            try Task.checkCancellation()
            if let failure = error as? MediaExtractionFailure, failure.shouldStopRetrying { throw failure }
            log.notice("native extractor did not complete selected format")
        }
        // Some HLS servers cannot use the native fragment downloader. FFmpeg may remux
        // an actual HLS playlist; never feed it a guessed DASH fragments URL.
        if format.protocolKind == .hls, let url = format.url {
            let output = folder.appendingPathComponent(format.isAudioOnly ? "fallback.m4a" : "fallback.mp4")
            var args = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "warning", "-rw_timeout", "20000000"]
            if let agent = format.userAgent { args += ["-user_agent", agent] }
            args += ["-i", url.absoluteString]
            if format.isAudioOnly { args += ["-vn", "-map", "0:a:0"] }
            else if format.isVideoOnly { args += ["-an", "-map", "0:v:0"] }
            args += ["-c:v", "copy"]
            if format.hasAudio { args += Self.audioCodecArgs(codec: format.acodec, conversion: ConversionOptions(), mp4: true) }
            args += ["-movflags", "+faststart", output.path]
            try await runFFmpeg(args, destination: output, duration: duration) { fraction in
                meter.report(track: track, fraction: fraction)
            }
            meter.report(track: track, fraction: 1)
            return output
        }
        throw FetchError.noMedia
    }

    private nonisolated static func nonempty(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }

    private nonisolated static func safeExtension(_ raw: String) -> String {
        let ext = raw.lowercased()
        return ["mp4", "m4a", "mp3", "webm", "opus", "ogg", "wav", "aac", "mkv", "flac", "ts", "mov"].contains(ext) ? ext : "bin"
    }

    private nonisolated static func isAAC(_ codec: String?) -> Bool {
        let name = codec?.lowercased() ?? ""
        return name.hasPrefix("mp4a") || name.hasPrefix("aac")
    }

    private nonisolated static func videoCodecArgs(conversion: ConversionOptions) -> [String] {
        if conversion.videoToH264 {
            return ["-c:v", "h264_videotoolbox", "-b:v", "4M", "-profile:v", "high", "-pix_fmt", "yuv420p"]
        }
        return ["-c:v", "copy"]
    }

    // AAC's ADTS filter is not valid for Opus, MP3 or other codecs. FFmpeg's MP4
    // muxer automatically handles AAC framing; convert incompatible audio only.
    private nonisolated static func audioCodecArgs(codec: String?, conversion: ConversionOptions, mp4: Bool) -> [String] {
        if conversion.audioToMP3 { return ["-c:a", "libmp3lame", "-b:a", "192k"] }
        if mp4 && !isAAC(codec) { return ["-c:a", "aac", "-b:a", "160k"] }
        return ["-c:a", "copy"]
    }

    // MARK: - State helpers

    private func beginProgress(key: String, phase: String, weights: [String: Double]) async throws -> TransferProgressMeter {
        guard let startedAt = jobs[key]?.startedAt else { throw CancellationError() }
        try await updateState(key: key, .downloading(progress: nil, phase: phase))
        return TransferProgressMeter(weights: weights) { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.jobs[key]?.startedAt == startedAt,
                      case .some(.downloading(let current, _)) = self.jobs[key]?.state else { return }
                try? await self.updateState(key: key, .downloading(progress: max(current ?? 0, fraction), phase: phase))
            }
        }
    }

    private func updateState(key: String, _ state: FetchJob.State) async throws {
        try Task.checkCancellation()
        guard var job = jobs[key] else { return }
        job.state = state
        jobs[key] = job
        // Mirror progress into the shared transfer queue so the Downloads-tab row's
        // ProgressView keeps moving alongside the FetchScreen row.
        publishExternalSnapshot(originalURL: key, title: job.mediaTitle, state: state)
    }

    /// Files land at the **Documents root** alongside YouTube downloads so they appear in
    /// the Downloads tab without a parallel folder scan, AND are visible to the user in
    /// the system Files app (Info.plist `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`).
    /// The unique-key collision risk vs YouTube filenames is zero in practice — YouTube
    /// names are `<11-char videoID>.mp4` and URL names are sanitized titles, which won't
    /// be 11 chars of `[A-Za-z0-9_-]`.
    nonisolated static func fetchDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    /// Stable, unique filename stem for a downloaded URL. Combines two stable pieces:
    ///   1. **A sanitized title prefix** for human readability (up to 60 chars). yt-dlp's
    ///      `title` for many sites is generic ("Video by alice", "Twitter Web Video") so
    ///      title alone collides — Instagram in particular loves to title every reel "Video
    ///      by <handle>", which would overwrite the previous reel on every new download.
    ///   2. **The yt-dlp `id`** parsed from the URL path/query (Instagram post code,
    ///      Twitter status id, Vimeo numeric id, YouTube videoID, SoundCloud track slug).
    ///      yt-dlp's extractors do this URL-component parsing for ~2,000 sites, so we
    ///      inherit their handling for free instead of re-implementing per-site.
    ///
    /// Falls back to a SHA-256-derived short hash of the original URL when the extractor
    /// returns neither a meaningful title nor an id (very rare — generic-extractor matches
    /// on plain media URLs). The hash is the same across runs for the same URL, so a
    /// re-download stays in place rather than spawning a duplicate.
    private nonisolated static func uniqueBaseName(media: RemoteMedia, originalURL: String) -> String {
        let trimmedTitle = media.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = sanitizeFilename(trimmedTitle)
        let mediaID = sanitizeFilename(media.id)
        let titleIsGeneric = title.isEmpty || ["video", "untitled"].contains(title.lowercased())

        if !titleIsGeneric && !mediaID.isEmpty {
            let truncatedTitle = String(title.prefix(60)).trimmingCharacters(in: .whitespaces)
            return "\(truncatedTitle)-\(mediaID)"
        }
        if !mediaID.isEmpty {
            return mediaID
        }
        if !title.isEmpty {
            return "\(title)-\(stableShortHash(of: originalURL))"
        }
        return "media-\(stableShortHash(of: originalURL))"
    }

    /// 8-hex-char SHA-256 prefix of the input. Stable across runs so a re-download of the
    /// same URL produces the same filename (overwriting any half-finished sibling).
    private nonisolated static func stableShortHash(of input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Filename-safe sanitizer. Strips characters that AVFoundation / the user's "Save to
    /// Files" sheet would otherwise complain about. Keeps unicode word chars and spaces.
    private nonisolated static func sanitizeFilename(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = raw.unicodeScalars
            .map { bad.contains($0) ? "_" : Character($0) }
            .reduce(into: "") { $0.append($1) }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(120))
    }
}

// MARK: - Models

/// One in-flight or recently-completed download. Observed by `FetchProbeView` for live
/// progress updates and by the `FetchScreen` recent-downloads list.
@available(iOS 17.0, *)
struct FetchJob: Identifiable, Sendable, Equatable {
    let key: String
    let mediaTitle: String
    let formatLabel: String
    var state: State
    let startedAt: Date

    var id: String { key }

    enum State: Sendable, Equatable {
        case queued
        /// `progress == nil` means "indeterminate" (used during ffmpeg HLS/DASH).
        case downloading(progress: Double?, phase: String?)
        case processing(String)
        case completed(URL)
        case failed(String)

        var isTerminal: Bool {
            switch self {
            case .completed, .failed: return true
            case .queued, .downloading, .processing: return false
            }
        }
    }
}

/// Post-download codec/container conversion knobs. Both default to off — the caller (the
/// Preview screen on the From URL tab) flips them based on source codec compatibility.
///
/// **Encoder availability** (bundled `ffmpeg-ios-lame` variant):
///   - `h264_videotoolbox` for video → H.264 (Apple hardware, GPL-free)
///   - `libmp3lame` for audio → MP3
struct ConversionOptions: Sendable {
    var videoToH264: Bool = false
    var audioToMP3: Bool = false

    /// True when the chosen options imply at least one ffmpeg encode pass for this download.
    /// HTTPS sources avoid the temp-file dance when this is false.
    func requiresReencode(audioOnly: Bool, format: RemoteFormat) -> Bool {
        if audioOnly { return audioToMP3 }
        return videoToH264 || audioToMP3
    }
}

@available(iOS 17.0, *)
enum FetchError: Error, LocalizedError {
    case noAudioFormat
    case noMedia
    case invalidMedia
    case missingURL
    case unsupportedProtocol(String)
    case httpStatus(Int)
    case cannotWrite(String)
    case muxFailed(exit: Int)

    var errorDescription: String? {
        switch self {
        case .noAudioFormat: return "No audio track found in this URL."
        case .noMedia: return "The selected format did not produce a complete file. Try a combined MP4 format."
        case .invalidMedia: return "The saved media was incomplete or not playable. Try a compatible MP4 format."
        case .missingURL: return "yt-dlp didn't return a usable URL for the selected format."
        case .unsupportedProtocol(let proto): return "Streaming protocol '\(proto)' isn't supported yet."
        case .httpStatus(let code): return "Server returned HTTP \(code)."
        case .cannotWrite(let path): return "Couldn't write to \(path)."
        case .muxFailed(let exit): return "ffmpeg failed (exit \(exit)). Try a combined MP4 format or select H.264/AAC."
        }
    }
}
