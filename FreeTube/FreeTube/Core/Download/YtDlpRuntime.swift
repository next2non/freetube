import CryptoKit
import Foundation
import PythonKit
import YoutubeDL

/// Last upstream release supporting the embedded Python 3.10 and bundled EJS 0.8.0.
/// Keep the version and SHA-256 in sync with the build workflow. Never import an
/// incompatible archive or overwrite a loaded Python module while a job is running.
@available(iOS 17.0, *)
nonisolated enum YtDlpRuntime {
    static let version = "2026.10.21"
    static let sha256 = "b7af77f686e95f7845ce8d09d21957718febb8b48b30555adb9dd2292ad7bf14"

    private static func valid(_ data: Data) -> Bool {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256
    }

    /// Called exclusively inside PythonRunner's serialized work queue.
    static func prepare() async throws {
        let destination = YoutubeDL.pythonModuleURL.deletingLastPathComponent()
            .appendingPathComponent("yt-dlp-\(version).zip")
        // An old, incompatible archive at the package's default path is ignored.
        if let data = try? Data(contentsOf: destination), valid(data) {
            YoutubeDL.pythonModuleURL = destination
            return
        }
        let data: Data
        if let bundled = Bundle.main.url(forResource: "yt-dlp-compatible", withExtension: "zip"),
           let bundledData = try? Data(contentsOf: bundled), valid(bundledData) {
            data = bundledData
        } else {
            // Supports local Xcode builds as well as the CI-built IPA.
            guard let url = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download/\(version)/yt-dlp") else {
                throw RuntimeError.invalidArchive
            }
            let (downloaded, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, valid(downloaded) else {
                throw RuntimeError.invalidArchive
            }
            data = downloaded
        }
        try data.write(to: destination, options: .atomic)
        YoutubeDL.pythonModuleURL = destination
    }

    enum RuntimeError: LocalizedError {
        case invalidArchive, versionMismatch
        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "The compatible yt-dlp archive could not be verified."
            case .versionMismatch: return "The loaded yt-dlp version does not match the compatible engine. Restart FreeTube."
            }
        }
    }
}
