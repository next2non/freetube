import Foundation
import FreeTubeEngine
import OSLog

/// The app's typed door to yt-dlp. Everything else in the app talks to this, never to Python.
///
/// yt-dlp ships inside the app, so it works on first launch without a download. A newer copy fetched
/// by `YtDlpUpdater` takes over at the next launch, or is discarded if it can't run here.
@available(iOS 17.0, *)
nonisolated enum YtDlp {
    typealias Priority = YtDlpEngine.Priority
    typealias Event = YtDlpEngine.Event

    private static let log = AppLog(subsystem: "com.leshko.freetube", category: "ytdlp")

    // MARK: - Results

    nonisolated struct Versions: Decodable, Sendable {
        let python: String
        let ytDlp: String
        let updateError: String?
    }

    nonisolated struct Stream: Decodable, Sendable {
        let url: String
        let kind: String
        let userAgent: String?
    }

    nonisolated struct DownloadedFile: Decodable, Sendable {
        let path: String
        let hasVideo: Bool
        let hasAudio: Bool
    }

    nonisolated struct Download: Decodable, Sendable {
        let files: [DownloadedFile]
    }

    nonisolated struct Media: Decodable, Sendable {
        nonisolated struct Format: Decodable, Sendable {
            let formatId: String
            let url: String?
            let ext: String?
            let width: Double?
            let height: Double?
            let fps: Double?
            let vbr: Double?
            let abr: Double?
            let `protocol`: String?
            let vcodec: String?
            let acodec: String?
            let filesize: Double?
        }

        let id: String?
        let title: String?
        let uploader: String?
        let channel: String?
        let webpageUrl: String?
        let thumbnail: String?
        let duration: Double?
        let description: String?
        let extractorKey: String?
        let extractor: String?
        let isLive: Bool
        let formats: [Format]
    }

    // MARK: - Commands

    static func versions() async throws -> Versions {
        try await call("versions", [:], priority: .high)
    }

    static func probe(url: String) async throws -> Media {
        try await call("probe", ["url": url], priority: .high)
    }

    /// Finds an address AVPlayer can open. Downloads nothing.
    static func stream(url: String, maxHeight: Int, priority: Priority) async throws -> Stream {
        try await call("stream", ["url": url, "max_height": maxHeight], priority: priority)
    }

    /// Downloads each selected format to `<stem>.<format id>.<ext>`.
    static func download(
        url: String, format: String, stem: String, fragments: Int, priority: Priority,
        onProgress: @escaping @Sendable (Event) -> Void
    ) async throws -> Download {
        try await call(
            "download", ["url": url, "format": format, "stem": stem, "fragments": fragments],
            priority: priority, onProgress: onProgress
        )
    }

    private static func call<Result: Decodable & Sendable>(
        _ command: String, _ arguments: [String: Any], priority: Priority,
        onProgress: (@Sendable (Event) -> Void)? = nil
    ) async throws -> Result {
        do {
            return try await run(command, arguments.merging(session(for: arguments["url"])) { old, _ in old },
                                 priority: priority, onProgress: onProgress)
        } catch let error as YtDlpEngine.EngineError {
            // Say what went wrong in plain words when we recognize it.
            let known = MediaExtractionFailure.classify(error.message)
            if known == .extraction { throw error }
            throw known
        }
    }

    /// The user's YouTube session, if there is one: their account, or a guest session's consent and
    /// visitor cookies. It goes only to YouTube addresses and stays in memory.
    private static func session(for url: Any?) -> [String: Any] {
        guard let url = url as? String else { return [:] }
        let session = CookieStore.loadExtractorSession(for: [url])
        guard !session.cookies.isEmpty else { return [:] }
        let cookies: [[String: Any]] = session.cookies.map { cookie in
            var item: [String: Any] = [
                "name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
            ]
            if let expires = cookie.expires { item["expires"] = Int(expires.timeIntervalSince1970) }
            return item
        }
        return ["cookies": cookies, "account": session.account]
    }

    private static func run<Result: Decodable & Sendable>(
        _ command: String, _ arguments: [String: Any], priority: Priority,
        onProgress: (@Sendable (Event) -> Void)?
    ) async throws -> Result {
        try await YtDlpEngine.shared.call(command, arguments, priority: priority) { event in
            guard event.type == "log" else {
                onProgress?(event)
                return
            }
            let message = event.message ?? ""
            switch event.level {
            case "error": log.error("\(message, privacy: .private)")
            case "warning": log.notice("\(message, privacy: .public)")
            default: log.debug("\(message, privacy: .private)")
            }
        }
    }

    // MARK: - Setup

    /// Where `YtDlpUpdater` puts a newer yt-dlp.
    static var updateURL: URL {
        URL.applicationSupportDirectory.appending(path: "yt-dlp-update.zip")
    }

    /// Call once at launch. Cheap: Python only starts when the first command runs.
    static func configure() {
        YtDlpEngine.shared.configure {
            let bundle = Bundle.main.bundleURL
            let caches = URL.cachesDirectory
            setenv("FREETUBE_YTDLP_UPDATE", updateURL.path, 1)
            setenv("SSL_CERT_FILE", bundle.appending(path: "python-packages/certifi/cacert.pem").path, 1)
            setenv("FREETUBE_CACHE", caches.appending(path: "yt-dlp").path, 1)
            return YtDlpEngine.Configuration(
                pythonHome: bundle.appending(path: "python").path,
                modulePaths: [bundle.appending(path: "python-packages").path],
                bytecodeCache: caches.appending(path: "python-bytecode").path,
                evaluateJavaScript: { try JSEvaluator.evaluate($0) }
            )
        }
    }
}
