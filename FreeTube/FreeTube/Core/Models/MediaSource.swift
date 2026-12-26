import Foundation

/// A short-lived in-memory media source. No cookies, URLs or request headers are written to disk.
/// Classification distinguishes a playable combined stream, a playlist and an isolated track.
@available(iOS 17.0, *)
struct MediaStream: Hashable, Sendable {
    enum Kind: Hashable, Sendable { case hls, combined, video, audio }
    let url: URL
    let kind: Kind
    let userAgent: String?
    let height: Int?
    let bitrate: Int?

    init?(url: URL?, kind: Kind, userAgent: String?, height: Int? = nil, bitrate: Int? = nil) {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        self.url = url
        self.kind = kind
        self.userAgent = userAgent
        self.height = height
        self.bitrate = bitrate
    }
}

@available(iOS 17.0, *)
struct MediaSource: Sendable {
    let streams: [MediaStream]

    /// Prefer a suitable low-resolution muxed MP4, otherwise HLS. Never pass isolated video or DASH fragments to AVPlayer
    /// as though they were complete video files. Keep other resolutions as fallback choices.
    func direct(quality: VideoQuality) -> [MediaStream] {
        if quality == .audioOnly { return audio }
        let hls = streams.filter { $0.kind == .hls }
        let combined = orderedVideo(streams.filter { $0.kind == .combined }, quality: quality)
        // For low-resolution settings a suitable self-contained MP4 avoids an extra
        // manifest and segment negotiation. Preserve adaptive HLS for higher resolutions.
        if let cap = quality.heightCap, cap <= 480,
           let first = combined.first, let height = first.height, height <= cap, height >= cap / 2 {
            return [first] + hls + Array(combined.dropFirst())
        }
        return hls + combined
    }

    var audio: [MediaStream] {
        streams.filter { $0.kind == .audio }.sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }
    }

    func video(quality: VideoQuality) -> [MediaStream] {
        orderedVideo(streams.filter { $0.kind == .video }, quality: quality)
    }

    private func orderedVideo(_ formats: [MediaStream], quality: VideoQuality) -> [MediaStream] {
        let ceiling = quality.heightCap ?? Int.max
        return formats.sorted {
            let lhs = $0.height ?? 0, rhs = $1.height ?? 0
            if (lhs <= ceiling) != (rhs <= ceiling) { return lhs <= ceiling }
            return lhs <= ceiling ? lhs > rhs : lhs < rhs
        }
    }

    init(info: VideoInfo, formats: [VideoFormat]) {
        var result: [MediaStream] = []
        if let hls = MediaStream(url: info.streamingURL, kind: .hls, userAgent: info.mediaUserAgent) {
            result.append(hls)
        }
        for format in formats where format.mimeType.lowercased().contains("mp4") {
            let kind: MediaStream.Kind
            if format.containsBothTracks { kind = .combined }
            else if format.isAudioOnly { kind = .audio }
            else if format.isVideoOnly { kind = .video }
            else { continue }
            if let stream = MediaStream(url: format.url, kind: kind, userAgent: format.userAgent,
                                        height: format.height, bitrate: format.bitrate) {
                result.append(stream)
            }
        }
        streams = result
    }

    init(media: RemoteMedia) {
        var result: [MediaStream] = []
        var manifests = Set<URL>()
        for format in media.formats {
            // The HLS master can include separate audio renditions. Use the master rather
            // than rejecting every video-only variant. Do not use a standalone video-only URL.
            if format.protocolKind == .hls, format.hasVideo,
               let manifest = MediaStream(url: format.manifestURL, kind: .hls, userAgent: format.userAgent),
               manifests.insert(manifest.url).inserted {
                result.append(manifest)
            }
            if format.protocolKind == .hls, format.isProgressive,
               let stream = MediaStream(url: format.url, kind: .hls, userAgent: format.userAgent, height: format.height),
               manifests.insert(stream.url).inserted {
                result.append(stream)
            }
            guard format.protocolKind == .https, ["mp4", "m4a"].contains(format.ext.lowercased()) else { continue }
            let kind: MediaStream.Kind
            if format.isProgressive { kind = .combined }
            else if format.isAudioOnly { kind = .audio }
            else if format.isVideoOnly { kind = .video }
            else { continue }
            if let stream = MediaStream(url: format.url, kind: kind, userAgent: format.userAgent,
                                        height: format.height, bitrate: format.abr.flatMap { $0.isFinite && $0 >= 0 && $0 < Double(Int.max) ? Int($0) : nil }) {
                result.append(stream)
            }
        }
        streams = result
    }
}
