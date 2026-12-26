import Foundation
import SwiftData
import OSLog

/// Owns the SwiftData `ModelContainer`. Inject the container into the SwiftUI scene via
/// `.modelContainer(_:)` so any `@Query` view picks it up automatically.
@available(iOS 17.0, *)
enum PersistenceController {
    static let log = AppLog(subsystem: "com.leshko.freetube", category: "Persistence")

    static var sharedContainer: ModelContainer? { startup.container }
    static var isTemporary: Bool { startup.isTemporary }

    private static let startup: (container: ModelContainer?, isTemporary: Bool) = {
        // Downloads moved to file-system + xattr storage (`DownloadsStore`) — no `DownloadedVideo`
        // model registered here anymore. Existing installs with stale `DownloadedVideo` tables in
        // the on-disk SQLite store are left untouched; SwiftData ignores tables for models that
        // aren't in the active schema.
        let schema = Schema([
            WatchHistoryEntry.self,
            SearchHistoryEntry.self,
            FavoriteVideo.self,
            FavoritePlaylist.self
        ])
        let config = ModelConfiguration(schema: schema)
        do {
            return (try ModelContainer(for: schema, configurations: [config]), false)
        } catch {
            log.fault("Failed to construct ModelContainer: \(String(describing: error), privacy: .public)")
            // Preserve the original SQLite store. A memory-only recovery lets
            // the user open the app and test playback without erasing their data.
            let temporary = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            do {
                return (try ModelContainer(for: schema, configurations: [temporary]), true)
            } catch {
                log.fault("Temporary ModelContainer creation failed: \(String(describing: error), privacy: .public)")
                return (nil, false)
            }
        }
    }()
}
