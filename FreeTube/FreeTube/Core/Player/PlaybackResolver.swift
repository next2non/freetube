import Foundation
import FreeTubeEngine
import OSLog

/// Decides what the player opens for a video: the downloaded file if there is one, otherwise a stream.
/// It never starts a download.
@available(iOS 17.0, *)
final class PlaybackResolver: PlaybackResolving {
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "PlaybackResolver")

    init() {}

    func resolve(videoID: String, quality: VideoQuality, after: StreamProvider?) async throws -> PlaybackSource {
        if let local = DownloadManager.shared.localFile(for: videoID) {
            return .localFile(local)
        }
        return try await findStream(videoID: videoID, quality: quality, after: after, priority: .high)
    }

    func prepare(videoID: String, quality: VideoQuality) async {
        guard DownloadManager.shared.localFile(for: videoID) == nil else { return }
        _ = try? await findStream(videoID: videoID, quality: quality, after: nil, priority: .low)
    }

    private func findStream(
        videoID: String, quality: VideoQuality, after: StreamProvider?, priority: YtDlp.Priority
    ) async throws -> PlaybackSource {
        let maxHeight = quality.heightCap ?? 1080
        var lastError: Error = YouTubeServiceError.streamExtractionFailed
        for provider in StreamProvider.allCases where provider.rawValue > (after?.rawValue ?? -1) {
            let cacheID = "\(provider)-\(quality.rawValue)"
            if let url = await StreamURLCache.shared.get(videoID: videoID, formatID: cacheID) {
                return .stream(url, from: provider)
            }
            do {
                let url: URL
                switch provider {
                case .vision:
                    url = try await VisionStreamService().streamURL(videoID: videoID, maxHeight: maxHeight)
                case .ytDlp:
                    let found = try await YtDlp.stream(
                        url: "https://www.youtube.com/watch?v=\(videoID)", maxHeight: maxHeight, priority: priority
                    )
                    guard let parsed = URL(string: found.url) else { throw YouTubeServiceError.streamExtractionFailed }
                    url = parsed
                case .youTubeKit:
                    url = try await youTubeKitStream(videoID: videoID, maxHeight: maxHeight)
                }
                log.info("\(videoID, privacy: .public): stream from \(String(describing: provider), privacy: .public)")
                await StreamURLCache.shared.set(videoID: videoID, formatID: cacheID, url: url)
                return .stream(url, from: provider)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                log.notice("\(videoID, privacy: .public): \(String(describing: provider), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                lastError = error
            }
        }
        throw lastError
    }

    /// HLS first (it adapts to the connection), then a single file with sound and picture.
    private func youTubeKitStream(videoID: String, maxHeight: Int) async throws -> URL {
        let service = VideoService()
        for useTV in [false, true] {
            let answer = useTV
                ? try? await service.fetchInfoViaTVHTML5(id: videoID)
                : try? await service.fetchInfo(id: videoID)
            guard let info = answer else { continue }
            if let hls = info.streamingURL { return hls }
            let best = info.formats
                .filter { $0.containsBothTracks && $0.url != nil && ($0.height ?? .max) <= maxHeight }
                .max { ($0.height ?? 0) < ($1.height ?? 0) }
            if let url = best?.url { return url }
        }
        throw YouTubeServiceError.streamExtractionFailed
    }
}

/// Retained for `DownloadManager`, which still offers this older entry point.
protocol TemporaryDownloading: Sendable {
    func downloadTemporary(videoID: String, format: VideoFormat) async throws -> URL
}
