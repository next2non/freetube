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
    PythonJSBridge.install()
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
public nonisolated func freetube_yt_dlp_extract_info(url: String) throws -> PythonObject {
    try YtDlpRuntime.prepare()
    PythonJSBridge.install()
    let module = try Python.attemptImport("yt_dlp")
    let sys = try Python.attemptImport("sys")
    let builtins = try Python.attemptImport("builtins")
    let previousStderr = sys.stderr
    let previousStdout = sys.stdout
    let sink = builtins.open("/dev/null", "w")
    sys.stderr = sink
    sys.stdout = sink
    defer {
        sys.stderr = previousStderr
        sys.stdout = previousStdout
        sink.close()
    }
    let (opts, _) = try parseOptions(module: module, args: [
        "--ignore-config", "--no-playlist", "--socket-timeout", "20", "--quiet",
        "--ffmpeg-location", "/dev/null/no-ffmpeg", "--", url
    ])
    configure(opts)
    let ydl = try module.YoutubeDL.throwing.dynamicallyCall(withArguments: [opts])
    return try ydl.extract_info.throwing.dynamicallyCall(withArguments: [PythonObject(url), PythonObject(false)])
}

private nonisolated func parseOptions(module: PythonObject, args: [String]) throws -> (PythonObject, PythonObject) {
    let (parser, _, urls, options) = try module.parse_options.throwing.dynamicallyCall(withKeywordArguments: ["argv": args]).tuple4
    parser.destroy()
    return (options, urls)
}

private nonisolated func configure(_ opts: PythonObject) {
    opts["js_runtimes"] = PythonObject(["deno": ["path": PythonJSBridge.fakeDenoPath]])
    opts["ffmpeg_location"] = PythonObject("/dev/null/no-ffmpeg")
}
