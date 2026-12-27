import Foundation
import OSLog
import YouTubeKit

/// Asks YouTube for a stream the way Apple Vision Pro's client does.
///
/// Of the clients yt-dlp 2026.12.12 knows, this one needs neither a proof-of-origin token nor
/// JavaScript, so a single request is enough to start playback. The values below mirror its
/// `INNERTUBE_CLIENTS['visionos']`; if YouTube retires them, `PlaybackResolver` falls back to yt-dlp.
nonisolated struct VisionStreamService: Sendable {
    private static let version = "1.02"
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private nonisolated struct Response: Decodable {
        nonisolated struct Status: Decodable { let status: String?; let reason: String? }
        nonisolated struct Format: Decodable { let url: String?; let height: Int? }
        nonisolated struct Streaming: Decodable { let hlsManifestUrl: String?; let formats: [Format]? }
        let playabilityStatus: Status?
        let streamingData: Streaming?
    }

    func streamURL(videoID: String, maxHeight: Int) async throws -> URL {
        let client = YouTubeKitClient.shared
        await client.ensureVisitorData()

        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            throw URLError(.resourceUnavailable)
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("101", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(Self.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        let visitorData = client.model.visitorData
        if !visitorData.isEmpty {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": [
                "clientName": "VISIONOS", "clientVersion": Self.version,
                "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
                "osName": "visionOS", "osVersion": "26.5.23O471",
                "userAgent": Self.userAgent, "hl": "en", "timeZone": "UTC", "utcOffsetMinutes": 0,
            ] as [String: Any]],
            "videoId": videoID,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ] as [String: Any])

        let (data, _) = try await URLSession.shared.data(for: request)
        let response = try JSONDecoder().decode(Response.self, from: data)
        if let hls = response.streamingData?.hlsManifestUrl, let url = URL(string: hls) {
            return url
        }
        let files = (response.streamingData?.formats ?? []).filter { $0.url != nil }
        let best = files.filter { ($0.height ?? 0) <= maxHeight }.max { ($0.height ?? 0) < ($1.height ?? 0) }
        if let text = (best ?? files.first)?.url, let url = URL(string: text) {
            return url
        }
        AppLog(subsystem: "com.leshko.freetube", category: "VisionStream")
            .notice("No stream for \(videoID, privacy: .public): \(response.playabilityStatus?.status ?? "?", privacy: .public) \(response.playabilityStatus?.reason ?? "", privacy: .public)")
        throw URLError(.resourceUnavailable)
    }
}
