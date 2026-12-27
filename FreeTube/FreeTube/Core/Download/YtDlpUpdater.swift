import Foundation
import Observation
import OSLog

/// Settings' "Update now": fetches the newest yt-dlp from its official GitHub releases.
///
/// The release file is a self-contained zip that also carries the matching signature solver. It is
/// loaded at the next launch. If it can't run on the app's Python, the engine deletes it and goes back
/// to the copy inside the app, so an update can never leave the app without a working yt-dlp.
@available(iOS 17.0, *)
@Observable
@MainActor
final class YtDlpUpdater {
    static let shared = YtDlpUpdater()

    private static let latestURL = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp")

    private let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpUpdater")
    private let preferences = UserPreferences()

    private(set) var isUpdating = false
    private(set) var version = UserPreferences().ytDlpVersion
    private(set) var lastUpdated = UserPreferences().lastYtDlpUpdate
    private(set) var lastResult: UpdateResult?

    enum UpdateResult: Equatable {
        case success(version: String)
        case noChange(version: String)
        case failure(message: String)
    }

    private init() {}

    /// Reads the running version for the Settings screen.
    func refreshVersion() async {
        do {
            let versions = try await YtDlp.versions()
            preferences.ytDlpVersion = versions.ytDlp
            version = versions.ytDlp
            log.info("yt-dlp \(versions.ytDlp, privacy: .public) on Python \(versions.python, privacy: .public)")
            if let problem = versions.updateError {
                log.error("Discarded a yt-dlp update: \(problem, privacy: .public)")
                lastResult = .failure(message: String(localized: "The last update can't run in this version of FreeTube, so the built-in yt-dlp is in use."))
            }
        } catch {
            log.error("Engine failed to start: \(error.localizedDescription, privacy: .public)")
            lastResult = .failure(message: error.localizedDescription)
        }
    }

    func updateNow() async {
        guard !isUpdating, let latest = Self.latestURL else { return }
        isUpdating = true
        defer { isUpdating = false }
        do {
            let (file, response) = try await URLSession.shared.download(from: latest)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

            // The final address names the release: …/releases/download/2026.12.12/yt-dlp. GitHub may
            // hide it behind its file host, in which case we only know that it is the latest one.
            let parts = response.url?.pathComponents ?? []
            let newest = parts.firstIndex(of: "download").flatMap { $0 + 1 < parts.count ? parts[$0 + 1] : nil }
            if let newest, newest == version {
                lastResult = .noChange(version: newest)
                return
            }

            let destination = YtDlp.updateURL
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            preferences.lastYtDlpUpdate = Date()
            lastUpdated = Date()
            lastResult = .success(version: newest ?? String(localized: "the latest version"))
        } catch {
            log.error("Update failed: \(error.localizedDescription, privacy: .public)")
            lastResult = .failure(message: error.localizedDescription)
        }
    }
}
