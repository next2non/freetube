import Foundation
import Observation
import OSLog
import PythonKit
import YoutubeDL

@available(iOS 17.0, *)
@Observable
@MainActor
final class YtDlpUpdater {
    static let shared = YtDlpUpdater()
    static let ttl: TimeInterval = 7 * 24 * 60 * 60

    private let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpUpdater")
    private let preferences = UserPreferences()
    private(set) var isUpdating = false
    private(set) var lastResult: UpdateResult?
    private(set) var version: String
    private(set) var lastUpdated: Date?
    private(set) var upstreamVersion: String?
    private(set) var pythonVersion: String?

    enum UpdateResult: Equatable {
        case success(version: String)
        case noChange(version: String)
        case failure(message: String)
    }

    private init() {
        let persisted = UserPreferences()
        let compatibleVersion = persisted.ytDlpVersion == YtDlpRuntime.version ? persisted.ytDlpVersion : ""
        version = compatibleVersion
        lastUpdated = compatibleVersion.isEmpty ? nil : persisted.lastYtDlpUpdate
    }

    func refreshIfStale() {
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < Self.ttl { return }
        Task { await updateNow() }
    }

    /// Verify/install the latest release that this Python ABI can actually load.
    /// Do not fetch the incompatible latest upstream release.
    @discardableResult
    func updateNow() async -> UpdateResult {
        guard !isUpdating else { return lastResult ?? .failure(message: "Update already in progress") }
        isUpdating = true
        lastResult = nil
        defer { isUpdating = false }

        do {
            let versions = try await PythonRunner.shared.runIsolated { () -> EngineVersions in
                try await YtDlpRuntime.prepare()
                _ = try await YtDlp()
                let module = try Python.attemptImport("yt_dlp.version")
                guard let current = String(module.__version__), current == YtDlpRuntime.version else {
                    throw YtDlpRuntime.RuntimeError.versionMismatch
                }
                let sys = try Python.attemptImport("sys")
                let python = String(sys.version).map { String($0.split(separator: " ").first ?? "") } ?? "3.10"
                return EngineVersions(ytDlp: current, python: python)
            }
            let loaded = versions.ytDlp
            pythonVersion = versions.python
            let result: UpdateResult = version == loaded ? .noChange(version: loaded) : .success(version: loaded)
            version = loaded
            lastUpdated = Date()
            preferences.ytDlpVersion = loaded
            preferences.lastYtDlpUpdate = lastUpdated
            lastResult = result
            upstreamVersion = await Self.fetchLatestUpstreamVersion()
            return result
        } catch {
            let message = "Engine check failed: \(String(describing: error))"
            log.error("yt-dlp engine check failed")
            let result = UpdateResult.failure(message: message)
            lastResult = result
            return result
        }
    }
    private struct Release: Decodable { let tag_name: String }
    private nonisolated struct EngineVersions: Sendable {
        let ytDlp: String
        let python: String
    }

    private static func fetchLatestUpstreamVersion() async -> String? {
        guard let url = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try? JSONDecoder().decode(Release.self, from: data) else { return nil }
        return release.tag_name
    }

}
