import Foundation
import OSLog

/// Asks YouTube for a stream the way Apple Vision Pro's client does.
///
/// Of the clients yt-dlp 2026.12.12 knows, this one needs neither a proof-of-origin token nor
/// JavaScript, so a single request is enough to start playback. The values below mirror its
/// `INNERTUBE_CLIENTS['visionos']`. Requests are always anonymous, so playback works the same for guests
/// and signed-in users. If YouTube retires the values or wants a sign-in, `PlaybackResolver`
/// falls back to yt-dlp, which can use the account.
nonisolated struct VisionStreamService: Sendable {
    private static let version = "1.02"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private nonisolated struct Response: Decodable {
        nonisolated struct Status: Decodable { let status: String?; let reason: String? }
        nonisolated struct Format: Decodable { let url: String?; let height: Int? }
        nonisolated struct Streaming: Decodable { let hlsManifestUrl: String?; let formats: [Format]? }
        nonisolated struct Context: Decodable { let visitorData: String? }
        let responseContext: Context?
        let playabilityStatus: Status?
        let streamingData: Streaming?
    }

    /// Remembers the visitor id YouTube hands out, as a browser would.
    private actor Visitor {
        static let shared = Visitor()
        private var id: String?

        func current() async -> String? {
            if id == nil {
                id = try? await VisionStreamService.send("visitor_id", body: [:], visitorID: nil).responseContext?.visitorData
            }
            return id
        }

        func reset() { id = nil }
    }

    private static func send(_ endpoint: String, body: [String: Any], visitorID: String?) async throws -> Response {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("101", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        if let visitorID { request.setValue(visitorID, forHTTPHeaderField: "X-Goog-Visitor-Id") }
        var body = body
        body["context"] = ["client": [
            "clientName": "VISIONOS", "clientVersion": version,
            "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
            "osName": "visionOS", "osVersion": "26.5.23O471",
            "userAgent": userAgent, "hl": "en", "timeZone": "UTC", "utcOffsetMinutes": 0,
        ] as [String: Any]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(Response.self, from: data)
    }

    func streamURL(videoID: String, maxHeight: Int) async throws -> URL {
        let response = try await Self.send("player", body: [
            "videoId": videoID,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ], visitorID: await Visitor.shared.current())
        if let hls = response.streamingData?.hlsManifestUrl, let url = URL(string: hls) {
            return url
        }
        let files = (response.streamingData?.formats ?? []).filter { $0.url != nil }
        let best = files.filter { ($0.height ?? 0) <= maxHeight }.max { ($0.height ?? 0) < ($1.height ?? 0) }
        if let text = (best ?? files.first)?.url, let url = URL(string: text) {
            return url
        }
        await Visitor.shared.reset()
        AppLog(subsystem: "com.leshko.freetube", category: "VisionStream")
            .notice("No stream for \(videoID, privacy: .public): \(response.playabilityStatus?.status ?? "?", privacy: .public) \(response.playabilityStatus?.reason ?? "", privacy: .public)")
        throw URLError(.resourceUnavailable)
    }
}
