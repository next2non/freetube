import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class SettingsViewModel {
    private let preferences = UserPreferences()

    var preferredQuality: VideoQuality {
        didSet { preferences.preferredQuality = preferredQuality }
    }

    var appearanceMode: AppearanceMode {
        didSet { preferences.appearanceMode = appearanceMode }
    }

    var allowCellularDownloads: Bool {
        didSet { preferences.allowCellularDownloads = allowCellularDownloads }
    }

    var downloadIfStreamingFails: Bool {
        didSet { preferences.downloadIfStreamingFails = downloadIfStreamingFails }
    }

    var autoplayNext: Bool {
        didSet { preferences.autoplayNext = autoplayNext }
    }

    var prefetchNextInQueue: Bool {
        didSet { preferences.prefetchNextInQueue = prefetchNextInQueue }
    }

    // MARK: - Diagnostics

    /// Two-way binding for the "Save logs to file" toggle. Routes through
    /// `LogFileWriter.shared.setEnabled(_:)` so the writer starts/stops in addition to the
    /// persisted flag flipping — otherwise the toggle would change state on disk but
    /// nothing would actually start capturing until the next launch.
    var logToFile: Bool {
        get { LogFileWriter.shared.isEnabled }
        set { LogFileWriter.shared.setEnabled(newValue) }
    }

    /// Convenience pass-through so the Settings view doesn't need to import the writer
    /// directly when binding actions to its state.
    var currentLogFileURL: URL? { LogFileWriter.shared.currentLogFileURL }

    func clearLogFiles() {
        LogFileWriter.shared.clearAllLogs()
    }

    var restrictedSearchMode: Bool {
        didSet { preferences.restrictedSearchMode = restrictedSearchMode }
    }

    var downloadCacheLimit: DownloadCacheLimit {
        didSet {
            preferences.downloadCacheLimit = downloadCacheLimit
            DownloadsStore.shared.enforceCacheLimit(downloadCacheLimit.bytes)
        }
    }

    var concurrentFragments: Int {
        didSet { preferences.concurrentFragments = concurrentFragments }
    }

    init() {
        let persisted = UserPreferences()
        preferredQuality = persisted.preferredQuality
        appearanceMode = persisted.appearanceMode
        allowCellularDownloads = persisted.allowCellularDownloads
        downloadIfStreamingFails = persisted.downloadIfStreamingFails
        autoplayNext = persisted.autoplayNext
        prefetchNextInQueue = persisted.prefetchNextInQueue
        restrictedSearchMode = persisted.restrictedSearchMode
        downloadCacheLimit = persisted.downloadCacheLimit
        concurrentFragments = persisted.concurrentFragments
    }

    // MARK: - yt-dlp updater

    /// Currently-loaded yt-dlp version (e.g. `"2026.3.17"`). Empty until `YtDlpUpdater` has run
    /// at least once — the package's own first-run download happens before that, but the
    /// updater is what reads `__version__` back. Empty-string fallback keeps the Settings row
    /// renderable even when this hasn't been populated yet.
    var ytDlpVersion: String { YtDlpUpdater.shared.version }
    var ytDlpUpstreamVersion: String? { YtDlpUpdater.shared.upstreamVersion }
    var pythonVersion: String { YtDlpUpdater.shared.pythonVersion ?? "3.10" }

    /// Display string for the last successful yt-dlp refresh, formatted in the user's locale.
    /// `nil` ⇒ "Never" in the UI (initial-install state before the TTL check has fired).
    var ytDlpLastUpdatedDisplay: String? {
        guard let date = YtDlpUpdater.shared.lastUpdated else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    /// Drives the "Update now" button — disable while a refresh is in flight (either the
    /// launch-time TTL one or a previous user tap).
    var isUpdatingYtDlp: Bool { YtDlpUpdater.shared.isUpdating }

    /// Status line shown beneath the button: success / no-change / failure / hidden.
    var ytDlpUpdateStatus: YtDlpUpdater.UpdateResult? { YtDlpUpdater.shared.lastResult }

    /// User tapped "Update now". Forwards to the shared updater; the awaiting Task runs to
    /// completion even if the user leaves the Settings screen (we want the version row to
    /// reflect the new value when they come back).
    func updateYtDlpNow() {
        Task { await YtDlpUpdater.shared.updateNow() }
    }
}
