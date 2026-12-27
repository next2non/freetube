import Foundation

/// Diagnostics safe to display and export: no source URLs, cookies, or traceback data.
nonisolated enum MediaExtractionFailure: String, LocalizedError, Sendable {
    case empty, invalidData, noFormats, tls, network, access, authentication, verification, forbidden, rateLimited, engine, bridge, extraction

    var errorDescription: String? {
        switch self {
        case .empty: return "The extractor returned no video information."
        case .invalidData: return "The extractor returned invalid video information."
        case .noFormats: return "No usable media formats were returned."
        case .tls: return "The extractor could not verify the server's TLS certificate."
        case .network: return "The extractor could not connect to the media source."
        case .access: return "The source does not allow access to this media."
        case .authentication: return "The source requires a valid sign-in. Sign out and sign in again in FreeTube."
        case .verification: return "YouTube requires verification. If signed out, try Settings → Guest session. If YouTube requires sign-in, guest playback or download is unavailable for this request."
        case .forbidden: return "The media source rejected the request (HTTP 403)."
        case .rateLimited: return "The media source is limiting requests (HTTP 429). Wait before retrying."
        case .engine: return "The embedded Python extractor could not load a required component."
        case .bridge: return "The embedded JavaScript runtime failed its self-test."
        case .extraction: return "The media extractor failed. Check the diagnostic log."
        }
    }

    /// Do not retry an explicit access or verification response as a download.
    var shouldStopRetrying: Bool {
        switch self {
        case .access, .authentication, .verification, .forbidden, .rateLimited: return true
        default: return false
        }
    }

    /// The actual exception takes priority over unrelated warnings emitted earlier.
    static func classifyFailure(exception: String, diagnostic: String) -> Self {
        let primary = classify(exception)
        if primary != .extraction { return primary }
        let lastError = diagnostic.split(whereSeparator: { $0.isNewline }).last {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("ERROR:")
        }
        return lastError.map { classify(String($0)) } ?? .extraction
    }

    static func classify(_ detail: String) -> Self {
        let value = detail.lowercased()
        if value.contains("certificate_verify_failed") || value.contains("certificate verify failed")
            || value.contains("sslerror") || value.contains("certificate has expired") {
            return .tls
        }
        if value.contains("not a bot") || value.contains("confirm you’re not a bot")
            || value.contains("confirm you're not a bot") || value.contains("captcha")
            || value.contains("verification required") || value.contains("verify that you") {
            return .verification
        }
        if value.contains("http error 429") || value.contains("too many requests") {
            return .rateLimited
        }
        if value.contains("http error 403") || value.contains("403 forbidden") {
            return .forbidden
        }
        if value.contains("http error 401") || value.contains("sign in") || value.contains("sign-in")
            || value.contains("login required") || value.contains("authentication required") {
            return .authentication
        }
        if value.contains("private video") || value.contains("members-only")
            || value.contains("not available in your country") || value.contains("access denied") {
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
        if value.contains("modulenotfounderror") || value.contains("importerror") || value.contains("invalid python module") {
            return .engine
        }
        if value.contains("freetube-jscore-shim") || value.contains("challenge solving")
            || value.contains("javascript runtime") || value.contains("eval_js") {
            return .bridge
        }
        return .extraction
    }
}
