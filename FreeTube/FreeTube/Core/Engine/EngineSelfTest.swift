import FFmpegSupport
import Foundation

/// Started with `-engineSelfTest`, the app checks that Python, yt-dlp, the JavaScript bridge and FFmpeg
/// run on this device and prints the result. The GitHub build uses it on an iOS 27 simulator.
@available(iOS 17.0, *)
enum EngineSelfTest {
    static func runIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-engineSelfTest") else { return }
        Task {
            do {
                let versions = try await YtDlp.versions()
                let javaScript = try JSEvaluator.evaluate("[1, 2, 3].map(x => x * 2).join()")
                let exit = await FFmpegRunner.shared.run(["ffmpeg", "-hide_banner", "-version"])
                print("SELFTEST python=\(versions.python) yt-dlp=\(versions.ytDlp) js=\(javaScript) ffmpeg=\(exit)")
            } catch {
                print("SELFTEST FAILED \(error.localizedDescription)")
            }
        }
    }
}
