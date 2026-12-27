import Foundation
import PythonKit

/// Direct yt-dlp API wrapper for the experimental CPython 3.13 runtime. All calls,
/// including conversion of Python objects, take place inside PythonRunner's GIL scope.
@available(iOS 17.0, *)
public nonisolated func freetube_yt_dlp(
    argv: [String],
    progress: @escaping @Sendable ([String: PythonObject]) -> Void,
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
        let values: [String: PythonObject] = Dictionary(data) ?? [:]
        progress(values)
        return Python.None
    }.pythonObject]
    configure(opts)
    let ydl = try module.YoutubeDL.throwing.dynamicallyCall(withArguments: [opts])
    let status = try ydl.download.throwing.dynamicallyCall(withArguments: [urls])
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
        let info = try ydl.extract_info.throwing.dynamicallyCall(withArguments: [PythonObject(url), PythonObject(false)])
        guard info != Python.None else { throw MediaExtractionFailure.empty }
        let sanitized = try ydl.sanitize_info.throwing.dynamicallyCall(withArguments: [info])
        let encoded = try json.dumps.throwing.dynamicallyCall(withArguments: [sanitized])
        guard let output = String(encoded) else { throw MediaExtractionFailure.invalidData }
        return Data(output.utf8)
    } catch let error as PythonError {
        // Classify in memory, never persist raw Python errors or temporary signed URLs.
        let details = (String(sink.getvalue()) ?? "") + " " + String(describing: error)
        throw MediaExtractionFailure.classify(details)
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
    opts["js_runtimes"] = PythonObject(["deno": ["path": PythonJSBridge.fakeDenoPath]])
    opts["ffmpeg_location"] = PythonObject("/dev/null/no-ffmpeg")
}
