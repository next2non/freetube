import Foundation
import OSLog

/// Both streaming and file downloads resolve from the same sources, lazily and in order.
/// The eventual downloader and AVPlayer use the metadata returned by the source.
@available(iOS 17.0, *)
final class MediaSourceService {
    enum Tier: String, CaseIterable { case native, alternate, decoded, extractor }
    private let video = VideoService()
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "MediaSource")

    func resolve(videoID: String, tier: Tier) async throws -> MediaSource {
        let source: MediaSource
        switch tier {
        case .native:
            let info = try await video.fetchInfo(id: videoID)
            source = MediaSource(info: info, formats: info.formats)
        case .alternate:
            let info = try await video.fetchInfoViaTVHTML5(id: videoID)
            source = MediaSource(info: info, formats: info.formats)
        case .decoded:
            let info = try await video.fetchInfoWithFormats(id: videoID)
            source = MediaSource(info: info.info, formats: info.formats)
        case .extractor:
            let media = try await YtDlpInfoService().probeExtractor(url: "https://www.youtube.com/watch?v=\(videoID)")
            source = MediaSource(media: media)
        }
        log.info("tier=\(tier.rawValue, privacy: .public) combined=\(source.streams.filter { $0.kind == .combined }.count, privacy: .public) hls=\(source.streams.filter { $0.kind == .hls }.count, privacy: .public) video=\(source.streams.filter { $0.kind == .video }.count, privacy: .public) audio=\(source.audio.count, privacy: .public)")
        return source
    }
}
