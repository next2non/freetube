import Foundation

/// Decode only real extractor results; never manufacture a successful empty media record.
/// JSON decoding keeps Python references on the interpreter worker and is fixture-testable.
nonisolated enum RemoteMediaDecoder {
    static func decode(_ data: Data, originalURL: String) throws -> RemoteMedia {
        let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if value is NSNull { throw MediaExtractionFailure.empty }
        guard var info = value as? [String: Any] else { throw MediaExtractionFailure.invalidData }
        if info["_type"] as? String == "playlist" {
            guard let first = (info["entries"] as? [Any])?.compactMap({ $0 as? [String: Any] }).first else {
                throw MediaExtractionFailure.empty
            }
            info = first
        }
        guard let id = string(info, "id"), let title = string(info, "title") else {
            throw MediaExtractionFailure.invalidData
        }
        let agent = userAgent(info)
        let rawFormats = (info["formats"] as? [[String: Any]]) ?? [info]
        let formats = rawFormats.compactMap { format($0, defaultAgent: agent) }
        guard !formats.isEmpty else { throw MediaExtractionFailure.noFormats }
        return RemoteMedia(
            id: id, webpageURL: URL(string: string(info, "webpage_url") ?? originalURL),
            title: title, uploader: string(info, "uploader") ?? string(info, "channel"),
            thumbnailURL: string(info, "thumbnail").flatMap(URL.init(string:)),
            duration: positive(info, "duration"), isLive: info["is_live"] as? Bool ?? false,
            formats: formats, subtitles: [], descriptionText: string(info, "description"),
            extractor: string(info, "extractor_key") ?? string(info, "extractor")
        )
    }

    private static func string(_ info: [String: Any], _ key: String) -> String? {
        guard let value = info[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func positive(_ info: [String: Any], _ key: String) -> Double? {
        guard let value = info[key] as? Double, value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func dimension(_ info: [String: Any], _ key: String) -> Int? {
        guard let value = info[key] as? Int, value > 0 else { return nil }
        return value
    }

    private static func userAgent(_ info: [String: Any]) -> String? {
        (info["http_headers"] as? [String: String])?.first {
            $0.key.lowercased() == "user-agent"
        }?.value
    }

    private static func httpURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private static func codec(_ info: [String: Any], _ key: String) -> String? {
        guard let value = string(info, key), value.lowercased() != "none" else { return nil }
        return value
    }

    private static func format(_ info: [String: Any], defaultAgent: String?) -> RemoteFormat? {
        guard info["has_drm"] as? Bool != true,
              let id = string(info, "format_id"),
              let url = httpURL(string(info, "url")) else { return nil }
        let video = codec(info, "vcodec"), audio = codec(info, "acodec")
        guard video != nil || audio != nil else { return nil }
        let rawProtocol = string(info, "protocol")?.lowercased() ?? url.scheme ?? ""
        let kind: RemoteFormat.ProtocolKind
        if rawProtocol.contains("m3u8") { kind = .hls }
        else if rawProtocol.contains("dash") { kind = .dash }
        else if rawProtocol == "http" || rawProtocol == "https" { kind = .https }
        else { return nil }
        let size = (info["filesize"] as? Int64) ?? (info["filesize_approx"] as? Int64)
        return RemoteFormat(
            id: id, url: url, ext: string(info, "ext") ?? "",
            width: dimension(info, "width"), height: dimension(info, "height"),
            fps: positive(info, "fps"), vcodec: video, acodec: audio,
            vbr: positive(info, "vbr"), abr: positive(info, "abr"),
            filesize: size.flatMap { $0 > 0 ? $0 : nil },
            protocolKind: kind, rawProtocol: rawProtocol,
            userAgent: userAgent(info) ?? defaultAgent,
            manifestURL: httpURL(string(info, "manifest_url"))
        )
    }
}
