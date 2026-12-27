import Foundation

/// Scoped, in-memory representation of a cookie captured during the user's own
/// YouTube login. Never use a flattened Cookie header with an arbitrary URL.
nonisolated struct ExtractorSessionCookie: Codable, Sendable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expires: Date?
    let httpOnly: Bool

    var isDomainCookie: Bool { domain.hasPrefix(".") }

    /// Only normal anonymous preference, consent and visitor cookies. Account
    /// credentials and unknown cookies never enter the guest session.
    private static let guestCookieNames: Set<String> = [
        "PREF", "CONSENT", "SOCS", "VISITOR_INFO1_LIVE",
        "VISITOR_PRIVACY_METADATA", "YSC"
    ]

    var isGuestCookie: Bool { Self.guestCookieNames.contains(name) }

    static func containsAccountCookies(_ cookies: [HTTPCookie]) -> Bool {
        cookies.contains { cookie in
            guard isYouTubeDomain(cookie.domain.lowercased()) else { return false }
            let name = cookie.name
            return ["LOGIN_INFO", "SID", "HSID", "SSID", "APISID", "SAPISID"].contains(name)
                || name.hasPrefix("__Secure-1PSID") || name.hasPrefix("__Secure-3PSID")
                || name == "__Secure-1PAPISID" || name == "__Secure-3PAPISID"
        }
    }

    init?(cookie: HTTPCookie, now: Date = Date()) {
        let domain = cookie.domain.lowercased()
        guard Self.isYouTubeDomain(domain),
              !cookie.name.isEmpty,
              !cookie.name.contains(where: { $0.isWhitespace || $0.isNewline || $0 == ";" || $0 == "=" }),
              !cookie.value.contains(where: { $0.isNewline || $0 == "\u{0000}" }),
              cookie.path.hasPrefix("/"),
              cookie.expiresDate.map({ $0 > now }) ?? true else { return nil }
        self.name = cookie.name
        self.value = cookie.value
        self.domain = domain
        self.path = cookie.path
        self.expires = cookie.expiresDate
        self.httpOnly = cookie.isHTTPOnly
    }

    private static func isYouTubeDomain(_ domain: String) -> Bool {
        let host = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        // Exact domain boundary and valid DNS labels: no lookalikes or Google-wide cookies.
        guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."),
              !host.contains(".."),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }) else {
            return false
        }
        return host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    static func isYouTubeSource(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), !host.hasPrefix(".") else { return false }
        return host == "youtu.be" || isYouTubeDomain(host)
    }

    func isUsable(now: Date = Date()) -> Bool {
        Self.isYouTubeDomain(domain) && (expires.map { $0 > now } ?? true)
    }
}
