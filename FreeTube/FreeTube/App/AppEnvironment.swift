import SwiftUI
import OSLog

/// Shared singletons placed into the SwiftUI environment by `FreeTubeApp`.
/// Views observe these via `@Environment(PlayerStateManager.self)` etc.
@available(iOS 17.0, *)
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let playerStateManager = PlayerStateManager()

    private init() {
        // Touch `LogFileWriter.shared` first so the file-logging writer (if enabled)
        // captures every subsequent line in this init — audio session setup, remote
        // commands, BG task registration, yt-dlp TTL refresh. The writer's own first
        // entry timestamp is set to "1 minute ago" so it also grabs the pre-init logs
        // from app startup.
        _ = LogFileWriter.shared
        AudioSessionConfigurator.configure()
        RemoteCommandCenter.wire(to: playerStateManager)
        // iOS 27 sideload diagnostic: do not initialize the embedded Python runtime
        // from a cold launch. The first download/probe or Settings > Update now
        // still initializes it on demand. Older OS versions retain the weekly refresh.
        if #available(iOS 27.0, *) {
            AppLog(subsystem: "com.leshko.freetube", category: "Startup")
                .info("Cold-launch yt-dlp refresh deferred on iOS 27+")
        } else {
            YtDlpUpdater.shared.refreshIfStale()
        }
        #if DEBUG
        runJavaScriptCoreSmokeTest()
        #endif
    }

    #if DEBUG
    /// Phase 1 of the JS-runtime work plan: prove `JavaScriptCore` is wired correctly in our
    /// build and can evaluate the kinds of operations YouTube's n-cipher relies on (string
    /// methods, array methods, bitwise ops, IIFE-style functions). Logs pass/fail to the
    /// Console.app subsystem `com.leshko.freetube/JSEvaluator`. Remove or downgrade once the
    /// integration work is shipped.
    private func runJavaScriptCoreSmokeTest() {
        let log = AppLog(subsystem: "com.leshko.freetube", category: "JSEvaluator")

        struct Case { let name: String; let code: String; let expected: String }
        let cases: [Case] = [
            Case(name: "arithmetic",
                 code: "1 + 1",
                 expected: "2"),
            Case(name: "string reverse (IIFE)",
                 code: "(function(){ return 'hello'.split('').reverse().join(''); })()",
                 expected: "olleh"),
            Case(name: "array + bitwise (n-cipher-shaped)",
                 code: """
                 (function() {
                   var a = 'abc123'.split('');
                   var k = 7;
                   for (var i = 0; i < a.length; i++) {
                     a[i] = String.fromCharCode(a[i].charCodeAt(0) ^ k);
                   }
                   return a.join('');
                 })()
                 """,
                 expected: "fdd&47"),
            Case(name: "exception is captured",
                 code: "throw new Error('expected failure');",
                 expected: "<should throw>"),
        ]

        for c in cases {
            do {
                let result = try JSEvaluator.evaluate(c.code)
                if c.expected == "<should throw>" {
                    log.error("[smoke] \(c.name, privacy: .public) FAILED: expected exception, got '\(result, privacy: .public)'")
                } else if result == c.expected {
                    log.info("[smoke] \(c.name, privacy: .public) OK → '\(result, privacy: .public)'")
                } else {
                    log.error("[smoke] \(c.name, privacy: .public) FAILED: got '\(result, privacy: .public)' expected '\(c.expected, privacy: .public)'")
                }
            } catch {
                if c.expected == "<should throw>" {
                    log.info("[smoke] \(c.name, privacy: .public) OK (threw as expected): \(String(describing: error), privacy: .public)")
                } else {
                    log.error("[smoke] \(c.name, privacy: .public) FAILED (threw): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }
    #endif
}
