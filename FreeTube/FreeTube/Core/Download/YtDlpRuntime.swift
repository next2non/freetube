import CryptoKit
import Darwin
import Foundation
import OSLog
import PythonKit

/// Experimental independently embedded CPython 3.13. PythonKit sees one interpreter;
/// every synchronous Python operation runs under its GIL, with errors converted to Swift
/// values before returning to another executor.
@available(iOS 17.0, *)
nonisolated enum YtDlpRuntime {
    static let version = "2026.12.12"
    static let sha256 = "64dc23fcd1838b1c085d20b4e60c63add7d8847f93348f58f28dc91ddf9a07cf"
    private static var library: UnsafeMutableRawPointer?
    private static var runtimeReady = false
    private static let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpRuntime")

    static func withInterpreter<T>(_ work: () throws -> T) throws -> T {
        try initialize()
        guard let handle = library,
              let ensureSymbol = dlsym(handle, "PyGILState_Ensure"),
              let releaseSymbol = dlsym(handle, "PyGILState_Release") else { throw RuntimeError.missingRuntime }
        let ensure = unsafeBitCast(ensureSymbol, to: (@convention(c) () -> Int32).self)
        let release = unsafeBitCast(releaseSymbol, to: (@convention(c) (Int32) -> Void).self)
        let state = ensure()
        defer { release(state) }
        do {
            try prepare()
            return try work()
        } catch let error as PythonError {
            // Do not move PythonObject-backed exceptions off the Python worker.
            throw MediaExtractionFailure.classify(String(describing: error))
        }
    }

    private static func initialize() throws {
        if library != nil { return }
        guard let frameworks = Bundle.main.privateFrameworksURL,
              let archive = Bundle.main.url(forResource: "yt-dlp-compatible", withExtension: "zip"),
              let resources = Bundle.main.resourceURL else { throw RuntimeError.missingRuntime }
        let home = resources.appendingPathComponent("python")
        let packages = resources.appendingPathComponent("python-packages")
        let stdlib = home.appendingPathComponent("lib/python3.13")
        guard FileManager.default.fileExists(atPath: stdlib.appendingPathComponent("encodings/__init__.py").path)
                || FileManager.default.fileExists(atPath: stdlib.appendingPathComponent("encodings/__init__.pyc").path) else {
            throw RuntimeError.missingRuntime
        }
        let data = try Data(contentsOf: archive)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else { throw RuntimeError.invalidArchive }
        guard let ca = Bundle.main.url(forResource: "freetube-ca-bundle", withExtension: "pem"),
              let caData = try? Data(contentsOf: ca),
              SHA256.hash(data: caData).map({ String(format: "%02x", $0) }).joined()
                == "bb92c6ac31c92f4f553bffd6bf093db02c858c23e111b0b4df9bafa3fdbe00d1" else {
            throw RuntimeError.certificatesUnavailable
        }
        setenv("SSL_CERT_FILE", ca.path, 1)
        let path = frameworks.appendingPathComponent("Python.framework/Python").path
        setenv("PYTHONHOME", home.path, 1)
        setenv("PYTHONPATH", [stdlib.path, stdlib.appendingPathComponent("lib-dynload").path, packages.path, archive.path].joined(separator: ":"), 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
        setenv("PYTHONNOUSERSITE", "1", 1)
        setenv("PYTHONUTF8", "1", 1)
        setenv("PYTHONUNBUFFERED", "1", 1)
        guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL),
              let initSymbol = dlsym(handle, "Py_Initialize"),
              let saveSymbol = dlsym(handle, "PyEval_SaveThread") else { throw RuntimeError.missingRuntime }
        PythonLibrary.useLibrary(at: path)
        try PythonLibrary.loadLibrary()
        let initialize = unsafeBitCast(initSymbol, to: (@convention(c) () -> Void).self)
        let saveThread = unsafeBitCast(saveSymbol, to: (@convention(c) () -> UnsafeMutableRawPointer?).self)
        initialize()
        _ = saveThread()
        library = handle
    }

    /// Called only under the GIL. All assets are bundled and checksummed; no imported
    /// engine files are hot-swapped on disk.
    static func prepare() throws {
        guard !runtimeReady else { return }
        let sys = try Python.attemptImport("sys")
        guard Int(sys.version_info.major) == 3, Int(sys.version_info.minor) == 13 else { throw RuntimeError.versionMismatch }
        let ssl = try Python.attemptImport("ssl")
        let context = try ssl.create_default_context.throwing.dynamicallyCall(withArguments: [])
        let stats = try context.cert_store_stats.throwing.dynamicallyCall(withArguments: [])
        guard let roots = stats.checking["x509_ca"].flatMap(Int.init), roots > 0 else {
            throw RuntimeError.certificatesUnavailable
        }
        log.info("Python TLS trust store loaded: \(roots, privacy: .public) CA certificates")
        _ = try Python.attemptImport("yt_dlp_ejs")
        // CPython on iOS cannot launch subprocesses. The existing JSCore bridge is
        // layered onto this inert base before yt-dlp imports its Popen subclass.
        try runCode("""
        import subprocess
        import errno
        class FreeTubeDisabledProcess:
            def __init__(self, *args, **kwargs):
                raise FileNotFoundError(errno.ENOENT, 'External processes unavailable on iOS')
            def communicate(self, *args, **kwargs):
                return ('', '')
            def kill(self, *args, **kwargs):
                pass
            def wait(self, *args, **kwargs):
                return 0
            def __enter__(self):
                return self
            def __exit__(self, *args):
                pass
        subprocess.Popen = FreeTubeDisabledProcess
        """)
        let module = try Python.attemptImport("yt_dlp.version")
        guard String(module.__version__) == version else { throw RuntimeError.versionMismatch }
        runtimeReady = true
    }

    static func runCode(_ source: String) throws {
        let builtins = try Python.attemptImport("builtins")
        let main = try Python.attemptImport("__main__")
        _ = try builtins.exec.throwing.dynamicallyCall(withArguments: [PythonObject(source), main.__dict__])
    }

    enum RuntimeError: LocalizedError {
        case invalidArchive, versionMismatch, missingRuntime, certificatesUnavailable
        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "The bundled experimental yt-dlp archive failed verification."
            case .versionMismatch: return "The embedded Python or yt-dlp version does not match this build."
            case .missingRuntime: return "The bundled Python 3.13 runtime could not be loaded."
            case .certificatesUnavailable: return "Python TLS trust certificates are missing or invalid."
            }
        }
    }
}
