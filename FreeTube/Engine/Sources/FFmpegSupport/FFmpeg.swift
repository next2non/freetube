import CFFmpegTool
import Foundation

/// Runs the ffmpeg tool in-process and returns its exit code. `args[0]` is the program name.
/// Not re-entrant: callers must run one call at a time.
public func ffmpeg(_ args: [String]) -> Int {
    // `-nostdin`: an app has no terminal for ffmpeg to take over.
    let full = args.prefix(1) + ["-nostdin"] + args.dropFirst()
    var argv: [UnsafeMutablePointer<CChar>?] = full.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    return Int(ft_ffmpeg(Int32(full.count), &argv))
}
