import Foundation
import OSLog

/// Describes what's downloadable behind any address yt-dlp supports. Used by the Link tab.
@available(iOS 17.0, *)
nonisolated final class YtDlpInfoService: Sendable {
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpInfoService")

    func probe(url: String) async throws -> RemoteMedia {
        do {
            let media = try await YtDlp.probe(url: url)
            log.info("probe ok: \(media.formats.count, privacy: .public) formats")
            return Self.convert(media, originalURL: url)
        } catch {
            log.error("probe failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private static func convert(_ media: YtDlp.Media, originalURL: String) -> RemoteMedia {
        func text(_ options: String?...) -> String? { options.lazy.compactMap { $0 }.first { !$0.isEmpty } }

        // Playable video first (smallest to largest), then audio, then formats we can't fetch.
        func rank(_ format: RemoteFormat) -> (Int, Double) {
            if format.protocolKind == .unsupported { return (2, 0) }
            return format.isAudioOnly ? (1, format.abr ?? 0) : (0, Double(format.height ?? 0))
        }
        let formats = media.formats.map(convert).sorted { rank($0) < rank($1) }

        return RemoteMedia(
            id: media.id ?? UUID().uuidString,
            webpageURL: URL(string: media.webpageUrl ?? originalURL),
            title: media.title ?? "(no title)",
            uploader: text(media.uploader, media.channel),
            thumbnailURL: media.thumbnail.flatMap { URL(string: $0) },
            duration: media.duration.flatMap { $0 > 0 ? $0 : nil },
            isLive: media.isLive,
            formats: formats,
            subtitles: [],
            descriptionText: text(media.description),
            extractor: text(media.extractorKey, media.extractor)
        )
    }

    private static func convert(_ format: YtDlp.Media.Format) -> RemoteFormat {
        func positive(_ value: Double?) -> Double? { value.flatMap { $0 > 0 ? $0 : nil } }
        let rawProtocol = (format.protocol ?? "").lowercased()
        let kind: RemoteFormat.ProtocolKind =
            rawProtocol.contains("m3u8") ? .hls
            : rawProtocol.contains("dash") ? .dash
            : rawProtocol.hasPrefix("http") ? .https
            : .unsupported
        return RemoteFormat(
            id: format.formatId,
            url: format.url.flatMap { URL(string: $0) },
            ext: format.ext ?? "",
            width: positive(format.width).map { Int($0) },
            height: positive(format.height).map { Int($0) },
            fps: positive(format.fps),
            vcodec: format.vcodec,
            acodec: format.acodec,
            vbr: positive(format.vbr),
            abr: positive(format.abr),
            filesize: positive(format.filesize).map { Int64($0) },
            protocolKind: kind,
            rawProtocol: rawProtocol
        )
    }
}
