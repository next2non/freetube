import Foundation
import OSLog

/// Persists the YouTube cookie header string in the Keychain. Per CLAUDE.md §2 cookies must
/// never touch disk, `UserDefaults`, plist, or logs — only Keychain in-memory access at runtime.
final class CookieStore {
    static let shared = CookieStore()

    nonisolated static let keychainKey = "com.leshko.freetube.cookies"
    nonisolated static let extractorKeychainKey = "com.leshko.freetube.cookies.extractor.v1"
    nonisolated static let guestKeychainKey = "com.leshko.freetube.cookies.guest.v1"

    /// CLAUDE.md §9 list. Login is only considered successful when *all* of these are present.
    static let requiredCookieNames: Set<String> = [
        "SAPISID",
        "__Secure-3PAPISID",
        "LOGIN_INFO",
        "SID",
        "HSID",
        "SSID",
        "APISID"
    ]

    private let log = AppLog(subsystem: "com.leshko.freetube", category: "CookieStore")

    private init() {}

    func storeHeader(_ header: String) {
        do {
            try KeychainHelper.set(header, for: Self.keychainKey)
            log.info("[cookies] keychain write OK (length=\(header.count, privacy: .public))")
        } catch {
            log.error("[cookies] keychain write FAILED: \(String(describing: error), privacy: .public)")
        }
    }

    func loadHeader() -> String? {
        let header = KeychainHelper.string(for: Self.keychainKey)
        log.info("[cookies] keychain read \(header == nil ? "miss" : "hit (length=\(header!.count))", privacy: .public)")
        return header
    }

    func clear(guest: Bool = true) {
        KeychainHelper.delete(Self.keychainKey)
        KeychainHelper.delete(Self.extractorKeychainKey)
        if guest { KeychainHelper.delete(Self.guestKeychainKey) }
        log.info("[cookies] account session cleared; guest reset=\(guest, privacy: .public)")
    }

    /// Keep the original YouTube-only scopes, paths and expiry for the Python cookie jar.
    /// The legacy flattened header remains for YouTubeKit only; it may contain Google
    /// cookies and must never be repurposed for arbitrary extraction.
    func storeExtractorSession(from cookies: [HTTPCookie]) {
        let scoped = cookies.compactMap { ExtractorSessionCookie(cookie: $0) }
        KeychainHelper.delete(Self.extractorKeychainKey)
        do {
            try KeychainHelper.set(JSONEncoder().encode(scoped), for: Self.extractorKeychainKey)
            log.info("[cookies] scoped extractor session saved (count=\(scoped.count, privacy: .public))")
        } catch {
            log.error("[cookies] could not save scoped extractor session")
        }
    }

    /// Save only ordinary anonymous visitor and consent cookies from the
    /// user-operated, isolated YouTube guest page. Never save account cookies.
    @discardableResult
    func storeGuestSession(from cookies: [HTTPCookie]) -> Bool {
        guard KeychainHelper.data(for: Self.keychainKey) == nil,
              !ExtractorSessionCookie.containsAccountCookies(cookies) else { return false }
        let guest = cookies.compactMap { ExtractorSessionCookie(cookie: $0) }
            .filter { $0.isGuestCookie && $0.isUsable() }
        guard !guest.isEmpty else { return false }
        do {
            try KeychainHelper.set(JSONEncoder().encode(guest), for: Self.guestKeychainKey)
            log.info("guest session saved (count=\(guest.count, privacy: .public))")
            return true
        } catch {
            log.error("guest session could not be saved")
            return false
        }
    }

    func clearGuestSession() {
        KeychainHelper.delete(Self.guestKeychainKey)
    }

    nonisolated static func hasGuestSession() -> Bool {
        guard KeychainHelper.data(for: keychainKey) == nil,
              let data = KeychainHelper.data(for: guestKeychainKey),
              let cookies = try? JSONDecoder().decode([ExtractorSessionCookie].self, from: data)
        else { return false }
        return cookies.contains { $0.isGuestCookie && $0.isUsable() }
    }

    /// Select one session only, on the Python worker immediately before the job.
    /// Guest mode never receives the account jar, even when the account jar is stale.
    nonisolated static func loadExtractorSession(for urls: [String]) -> (cookies: [ExtractorSessionCookie], account: Bool) {
        guard !urls.isEmpty, urls.allSatisfy(ExtractorSessionCookie.isYouTubeSource) else {
            return ([], false)
        }
        let account = KeychainHelper.data(for: keychainKey) != nil
        let key = account ? extractorKeychainKey : guestKeychainKey
        guard let data = KeychainHelper.data(for: key),
              let cookies = try? JSONDecoder().decode([ExtractorSessionCookie].self, from: data)
        else { return ([], account) }
        return (cookies.filter { $0.isUsable() && (account || $0.isGuestCookie) }, account)
    }

    /// Builds a `Cookie:` header string from a list of `HTTPCookie`. Filters to YouTube/Google
    /// cookies and **deduplicates by name**, preferring the entry with the most general domain
    /// scope.
    ///
    /// Why the dedupe matters: when the WKWebView's redirect chain visits
    /// `accounts.google.com → m.youtube.com → www.youtube.com`, YouTube sets multiple cookies
    /// with the same name but different domain attributes — e.g. one `SID` scoped to
    /// `m.youtube.com` and another scoped to `.youtube.com`. Concatenating both into a single
    /// `Cookie:` header sends `SID=mobile; SID=cross-domain;`, and YouTube's server picks one
    /// (often the first) which can be the mobile-only value that fails to validate at
    /// `www.youtube.com/youtubei/v1/...`. Picking the broadest-domain variant per name fixes
    /// the resulting "logged out despite valid cookies" symptom.
    func makeHeader(from cookies: [HTTPCookie]) -> String? {
        let scoped = cookies.filter {
            $0.domain.hasSuffix("youtube.com") || $0.domain.hasSuffix(".google.com")
        }

        // Domain inventory — quick way to confirm we have cookies from `.youtube.com` (cross-
        // subdomain) and not just `m.youtube.com` or `www.youtube.com` scoped variants.
        let domainSummary = Dictionary(grouping: scoped, by: \.domain)
            .map { "\($0.key)=\($0.value.count)" }
            .sorted()
            .joined(separator: ", ")
        log.info("[cookies] makeHeader: incoming \(cookies.count, privacy: .public) total / \(scoped.count, privacy: .public) yt+google-scoped — domains: [\(domainSummary, privacy: .public)]")

        // **Preference rules** (in order of priority — first wins):
        //   1. Prefer the YouTube-scoped cookie. The auth redirect lands on m.youtube.com which
        //      causes YouTube to set its session cookies AND Google to set its own session
        //      cookies under `.google.com`. We're sending the request to `www.youtube.com`, and
        //      a real browser would only attach cookies whose domain matches that host — never
        //      the `.google.com` variants. Picking the Google ones (as the old "shorter domain"
        //      heuristic did when both `.youtube.com` and `.google.com` were 12 chars long)
        //      produced "logged out" responses despite identical cookie names.
        //   2. Among multiple YouTube-scoped variants, prefer leading-dot (`.youtube.com` over
        //      `m.youtube.com`) since the dot version is cross-subdomain.
        //   3. Final tiebreaker: shorter domain string.
        func rank(_ cookie: HTTPCookie) -> (Int, Int, Int) {
            let dom = cookie.domain
            let ytScope: Int
            if dom.hasSuffix("youtube.com") {
                ytScope = 0           // best
            } else if dom.hasSuffix("google.com") {
                ytScope = 1           // worst — last resort
            } else {
                ytScope = 2
            }
            let dotFlag = dom.hasPrefix(".") ? 0 : 1
            return (ytScope, dotFlag, dom.count)
        }
        let grouped = Dictionary(grouping: scoped, by: \.name)
        var chosen: [HTTPCookie] = []
        for (name, duplicates) in grouped {
            guard let best = duplicates.min(by: { rank($0) < rank($1) }) else { continue }
            if duplicates.count > 1 {
                let droppedDomains = duplicates
                    .filter { $0 !== best }
                    .map(\.domain)
                    .sorted()
                    .joined(separator: ",")
                log.info("[cookies] dedupe \(name, privacy: .public): chose domain=\(best.domain, privacy: .public), dropped=[\(droppedDomains, privacy: .public)]")
            }
            chosen.append(best)
        }

        let chosenNames = Set(chosen.map(\.name))
        let missing = Self.requiredCookieNames.subtracting(chosenNames).sorted()
        guard missing.isEmpty else {
            log.notice("[cookies] makeHeader: incomplete — missing=[\(missing.joined(separator: ","), privacy: .public)]")
            return nil
        }
        let dropped = scoped.count - chosen.count
        let header = chosen.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        // Sanity-check the auth-critical names so we can confirm dedup didn't accidentally drop
        // them. We log presence + the domain we kept (not the value).
        let critical = ["SAPISID", "SID", "__Secure-1PSID", "__Secure-3PSID", "LOGIN_INFO"]
        for name in critical {
            if let cookie = chosen.first(where: { $0.name == name }) {
                log.info("[cookies] kept \(name, privacy: .public) domain=\(cookie.domain, privacy: .public) length=\(cookie.value.count, privacy: .public)")
            } else {
                log.notice("[cookies] MISSING after dedup: \(name, privacy: .public)")
            }
        }

        log.info("[cookies] makeHeader: built — kept=\(chosen.count, privacy: .public) dropped=\(dropped, privacy: .public) duplicates, header length=\(header.count, privacy: .public)")
        return header
    }
}
