import Foundation

/// Diagnostics safe to display and export: no source URLs, cookies, or traceback data.
nonisolated enum MediaExtractionFailure: String, LocalizedError, Sendable {
    case empty, invalidData, noFormats, tls, network, access, engine, bridge, extraction

    var errorDescription: String? {
        switch self {
        case .empty: return "The extractor returned no video information."
        case .invalidData: return "The extractor returned invalid video information."
        case .noFormats: return "No usable media formats were returned."
        case .tls: return "The extractor could not verify the server's TLS certificate."
        case .network: return "The extractor could not connect to the media source."
        case .access: return "The media source denied access or requires verification."
        case .engine: return "The embedded Python extractor could not load a required component."
        case .bridge: return "The embedded JavaScript runtime failed its self-test."
        case .extraction: return "The media extractor failed. Check the diagnostic log."
        }
    }

    static func classify(_ detail: String) -> Self {
        let value = detail.lowercased()
        if value.contains("certificate_verify_failed") || value.contains("certificate verify failed")
            || value.contains("sslerror") || value.contains("certificate has expired") {
            return .tls
        }
        if value.contains("http error 403") || value.contains("http error 401")
            || value.contains("http error 429") || value.contains("sign in")
            || value.contains("not a bot") || value.contains("private video") {
            return .access
        }
        if value.contains("timed out") || value.contains("connection refused")
            || value.contains("network is unreachable") || value.contains("getaddrinfo")
            || value.contains("urlerror") {
            return .network
        }
        if value.contains("no video formats") || value.contains("requested format is not available") {
            return .noFormats
        }
        if value.contains("modulenotfounderror") || value.contains("importerror") {
            return .engine
        }
        if value.contains("freetube-jscore-shim") || value.contains("challenge solving")
            || value.contains("javascript runtime") || value.contains("eval_js") {
            return .bridge
        }
        return .extraction
    }
}
