import Foundation
import OSLog
import PythonKit

/// Direct yt-dlp API wrapper for the experimental CPython 3.13 runtime. All calls,
/// including conversion of Python objects, take place inside PythonRunner's GIL scope.
@available(iOS 17.0, *)
nonisolated func freetube_yt_dlp(
    argv: [String],
    progress: @escaping @Sendable (ExtractorProgress) -> Void,
    log: @escaping @Sendable (String, String) -> Void
) throws {
    try YtDlpRuntime.prepare()
    try PythonJSBridge.install()
    let module = try Python.attemptImport("yt_dlp")
    let (opts, urls) = try parseOptions(module: module, args: argv)
    // Python owns the logger and callback; only primitive values leave the interpreter.
    opts["logger"] = PythonClass("FreeTubeLogger", members: [
        "debug": PythonInstanceMethod { args in log("debug", String(args[1]) ?? ""); return Python.None },
        "info": PythonInstanceMethod { args in log("info", String(args[1]) ?? ""); return Python.None },
        "warning": PythonInstanceMethod { args in log("warning", String(args[1]) ?? ""); return Python.None },
        "error": PythonInstanceMethod { args in log("error", String(args[1]) ?? ""); return Python.None }
    ]).pythonObject()
    opts["progress_hooks"] = [PythonFunction { (data: PythonObject) in
        let status = data.checking["status"].flatMap(String.init) ?? ""
        let track = data.checking["info_dict"].flatMap { $0.checking["format_id"] }
            .flatMap(String.init) ?? "media"
        let fraction = TransferProgress.fraction(
            received: data.checking["downloaded_bytes"].flatMap(Int.init).map { Int64($0) },
            total: data.checking["total_bytes"].flatMap(Int.init).map { Int64($0) },
            estimate: data.checking["total_bytes_estimate"].flatMap(Int.init).map { Int64($0) },
            fragmentIndex: data.checking["fragment_index"].flatMap(Int.init).map { Int64($0) },
            fragmentCount: data.checking["fragment_count"].flatMap(Int.init).map { Int64($0) })
        progress(ExtractorProgress(status: status, fraction: status == "finished" ? 1 : fraction, track: track))
        return Python.None
    }.pythonObject]
    configure(opts)
    let ydl = try module.YoutubeDL.throwing.dynamicallyCall(withArguments: [opts])
    defer { _ = try? ydl.close.throwing.dynamicallyCall(withArguments: []) }
    let sourceURLs = [String](urls) ?? []
    try installExtractorSession(ydl: ydl, urls: sourceURLs)
    let status: PythonObject
    do {
        status = try ydl.download.throwing.dynamicallyCall(withArguments: [urls])
    } catch let error as PythonError {
        throw MediaExtractionFailure.classify(String(describing: error))
    }
    guard Int(status) == 0 else {
        throw NSError(domain: "FreeTube.YtDlp", code: Int(status) ?? -1,
                      userInfo: [NSLocalizedDescriptionKey: "yt-dlp did not complete the download."])
    }
}

@available(iOS 17.0, *)
public nonisolated func freetube_yt_dlp_extract_info(url: String) throws -> Data {
    try YtDlpRuntime.prepare()
    try PythonJSBridge.install()
    let module = try Python.attemptImport("yt_dlp")
    let sys = try Python.attemptImport("sys")
    let io = try Python.attemptImport("io")
    let json = try Python.attemptImport("json")
    let previousStderr = sys.stderr
    let previousStdout = sys.stdout
    let sink = try io.StringIO.throwing.dynamicallyCall(withArguments: [])
    sys.stderr = sink
    sys.stdout = sink
    defer {
        sys.stderr = previousStderr
        sys.stdout = previousStdout
        sink.close()
    }
    // Use API parameters directly rather than CLI defaults. A probe is not a download:
    // select one representative format without requiring an external merger.
    let opts = PythonObject([
        "noplaylist": PythonObject(true), "socket_timeout": PythonObject(20),
        "quiet": PythonObject(true), "skip_download": PythonObject(true),
        "format": PythonObject("best/bestvideo/bestaudio"), "cachedir": PythonObject(false)
    ])
    configure(opts)
    do {
        let ydl = try module.YoutubeDL.throwing.dynamicallyCall(withArguments: [opts])
        defer { _ = try? ydl.close.throwing.dynamicallyCall(withArguments: []) }
        try installExtractorSession(ydl: ydl, urls: [url])
        let info = try ydl.extract_info.throwing.dynamicallyCall(withArguments: [PythonObject(url), PythonObject(false)])
        guard info != Python.None else { throw MediaExtractionFailure.empty }
        let sanitized = try ydl.sanitize_info.throwing.dynamicallyCall(withArguments: [info])
        let encoded = try json.dumps.throwing.dynamicallyCall(withArguments: [sanitized])
        guard let output = String(encoded) else { throw MediaExtractionFailure.invalidData }
        return Data(output.utf8)
    } catch let error as PythonError {
        // Classify in memory, never persist raw Python errors or temporary signed URLs.
        throw MediaExtractionFailure.classifyFailure(exception: String(describing: error), diagnostic: String(sink.getvalue()) ?? "")
    }
}

private nonisolated func parseOptions(module: PythonObject, args: [String]) throws -> (PythonObject, PythonObject) {
    let (parser, _, urls, options) = try module.parse_options.throwing.dynamicallyCall(withKeywordArguments: ["argv": args]).tuple4
    parser.destroy()
    return (options, urls)
}

private nonisolated func configure(_ opts: PythonObject) {
    // CLI defaults can suppress extraction errors and return None as if successful.
    opts["ignoreerrors"] = PythonObject(false)
    opts["extract_flat"] = PythonObject(false)
    opts["cookiefile"] = Python.None
    opts["cookiesfrombrowser"] = Python.None
    opts["js_runtimes"] = PythonObject(["deno": ["path": PythonJSBridge.fakeDenoPath]])
    opts["ffmpeg_location"] = PythonObject("/dev/null/no-ffmpeg")
}

/// Import only the user's captured same-site session into this operation's own
/// cookie jar. Keep host-only scope strict, require HTTPS, and never write a
/// cookies.txt file or pass a global Cookie request header.
private nonisolated func installExtractorSession(ydl: PythonObject, urls: [String]) throws {
    let log = AppLog(subsystem: "com.leshko.freetube", category: "ExtractorSession")
    let session = CookieStore.loadExtractorSession(for: urls)
    let cookies = session.cookies
    guard !cookies.isEmpty else {
        if session.account {
            log.notice("session=legacy_or_expired; sign out and sign back in to refresh scoped session")
        } else {
            log.info("session=guest")
        }
        return
    }
    let cookieModule = try Python.attemptImport("http.cookiejar")
    let builtins = try Python.attemptImport("builtins")
    let jar = try builtins.getattr.throwing.dynamicallyCall(withArguments: [ydl, PythonObject("cookiejar")])
    let policy = try cookieModule.DefaultCookiePolicy.throwing.dynamicallyCall(withKeywordArguments: [
        "strict_ns_domain": cookieModule.DefaultCookiePolicy.DomainStrictNonDomain
    ])
    _ = try jar.set_policy.throwing.dynamicallyCall(withArguments: [policy])
    for item in cookies {
        let expiry = item.expires.map { PythonObject(Int($0.timeIntervalSince1970)) } ?? Python.None
        let attributes: [String: PythonObject] = item.httpOnly ? ["HttpOnly": Python.None] : [:]
        // CPython Cookie(version, name, value, port, port_specified, domain,
        // domain_specified, domain_initial_dot, path, path_specified, secure,
        // expires, discard, comment, comment_url, rest, rfc2109).
        let args: [PythonConvertible] = [
            0, item.name, item.value, Python.None, false, item.domain,
            item.isDomainCookie, item.isDomainCookie, item.path, true, true,
            expiry, item.expires == nil, Python.None, Python.None,
            PythonObject(attributes), false
        ]
        let cookie = try cookieModule.Cookie.throwing.dynamicallyCall(withArguments: args)
        _ = try jar.set_cookie.throwing.dynamicallyCall(withArguments: [cookie])
    }
    log.info("session=\(session.account ? "authenticated_cookie_jar" : "guest_cookie_jar", privacy: .public) count=\(cookies.count, privacy: .public)")
}
