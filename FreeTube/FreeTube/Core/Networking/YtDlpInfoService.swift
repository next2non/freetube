import Foundation
import OSLog

/// Shared metadata probe for Links, playback and downloads. Only decoded Swift
/// values leave the Python worker; source error details and URLs remain private.
@available(iOS 17.0, *)
final class YtDlpInfoService: Sendable {
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpInfoService")

    func probe(url: String) async throws -> RemoteMedia {
        let startedAt = Date()
        log.info("[probe] start")
        do {
            let data = try await PythonRunner.shared.runIsolated {
                try freetube_yt_dlp_extract_info(url: url)
            }
            let media = try RemoteMediaDecoder.decode(data, originalURL: url)
            let duration = Date().timeIntervalSince(startedAt)
            log.info("[probe] OK formats=\(media.formats.count, privacy: .public) seconds=\(duration, privacy: .public)")
            return media
        } catch {
            let category = (error as? MediaExtractionFailure)?.rawValue ?? "runtime"
            log.error("[probe] failed category=\(category, privacy: .public)")
            throw error
        }
    }
}
