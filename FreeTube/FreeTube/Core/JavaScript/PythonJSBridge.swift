import Foundation
import OSLog
import PythonKit

/// Connects the bundled EJS provider to JavaScriptCore on the Python worker.
/// The in-process adapter is validated before the extractor uses it.
@available(iOS 17.0, *)
nonisolated enum PythonJSBridge {
    private static let log = AppLog(subsystem: "com.leshko.freetube", category: "JSBridge")

    /// The fake path we pass as `js_runtimes={'deno': {'path': ...}}` and recognize in our
    /// patched `Pop.__init__`. Doesn't have to be a real path — yt-dlp only uses it as the
    /// argv[0] of `Popen` calls, which our shim intercepts before any filesystem access.
    static let fakeDenoPath = "/dev/null/freetube-deno"

    /// Strong reference to the `eval_js` callable. PythonKit's `PythonFunction` wraps a
    /// heap-allocated bridge; we keep a Swift-side strong ref so the bridge isn't torn
    /// down while Python still holds the function as `builtins.eval_js`.
    private static var retainedEvalJS: PythonFunction?
    private static var installed = false

    /// Verify the callback, packaged solver resources and actual process adapter
    /// using a local synthetic script; no media or network request is needed.
    static func install() throws {
        guard !installed else { return }
        do {
            installEvalJSBuiltin()
            try installRuntimeStub()
            try installPopenExtension()
            try YtDlpRuntime.runCode("""
            import subprocess
            from yt_dlp.utils import Popen
            from yt_dlp.utils._jsruntime import DenoJsRuntime
            from yt_dlp_ejs.yt.solver import core, lib
            assert core() and lib()
            assert DenoJsRuntime('/dev/null/freetube-deno').info.supported
            _out, _err, _code = Popen.run(
                ['/dev/null/freetube-deno', 'run', '-'],
                input="console.log('freetube-bridge-ok');",
                text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert _code == 0 and not _err and _out.strip() == 'freetube-bridge-ok'
            """)
            installed = true
            log.info("Python/EJS JavaScript adapter self-test passed")
        } catch {
            log.error("Python/EJS JavaScript adapter self-test failed")
            throw MediaExtractionFailure.bridge
        }
    }

    // MARK: - 1. eval_js builtin

    /// Installs `builtins.eval_js(code: str) -> str`.
    ///
    /// Wraps the caller's JS source in a prologue that captures `console.log` to an array
    /// and a trailing expression that joins the captures — this lets yt-dlp's solver code
    /// (which writes its JSON result via `console.log(JSON.stringify(...))`) work without
    /// modification. `JSContext` doesn't ship a `console` global, so the prologue defines
    /// one inside the evaluation scope.
    private static func installEvalJSBuiltin() {
        let evalJS = PythonFunction { (args: PythonObject) -> PythonConvertible in
            guard let code = String(args) else {
                let builtins = Python.import("builtins")
                let err = builtins.TypeError("eval_js: first argument must be a string")
                throw PythonError.exception(err, traceback: nil)
            }

            let wrapped = wrapForStdoutCapture(code)
            do {
                let result = try JSEvaluator.evaluate(wrapped)
                return PythonObject(result)
            } catch {
                let builtins = Python.import("builtins")
                let err = builtins.RuntimeError("eval_js: \(String(describing: error))")
                throw PythonError.exception(err, traceback: nil)
            }
        }
        retainedEvalJS = evalJS

        let builtins = Python.import("builtins")
        builtins.eval_js = evalJS.pythonObject
    }

    /// Wraps yt-dlp's stdin-style JS payload in an IIFE that:
    ///   - defines a fake `console` that pushes log args to an array,
    ///   - executes the user code in the same scope (so top-level `var` declarations from
    ///     `lib.min.js` and `core.min.js` are visible to each other and to the trailing
    ///     `console.log` call yt-dlp appends),
    ///   - returns the joined captured output as the IIFE result.
    ///
    /// The trailing newline before `})()` matters: `core.min.js` ends without a trailing
    /// newline and yt-dlp's payload glues scripts with newlines, so we mirror that.
    private static func wrapForStdoutCapture(_ userCode: String) -> String {
        return """
        ;(function() {
            var __ftStdout = [];
            var console = {
                log: function() {
                    var parts = Array.prototype.map.call(arguments, function(a) { return String(a); });
                    __ftStdout.push(parts.join(' '));
                },
                error: function() {}, warn: function() {}, info: function() {}, debug: function() {}
            };
        \(userCode)
            return __ftStdout.join('\\n');
        })()
        """
    }

    // MARK: - 3. DenoJsRuntime info stub

    /// Replaces `yt_dlp.utils._jsruntime.DenoJsRuntime._info` with a function that returns
    /// a synthetic supported `JsRuntimeInfo`. Without this, yt-dlp's `_js_runtimes['deno']
    /// .info` would call the real `_info`, which spawns `deno --version` via
    /// `Popen.run(...)`. Our `Pop` patch handles that path too, but the cleaner contract
    /// is to short-circuit the probe — yt-dlp's other call sites for `runtime_info` (e.g.
    /// `is_available`) check the cached property, so a stub here covers them all.
    private static func installRuntimeStub() throws {
        try YtDlpRuntime.runCode(runtimeStubPython)
        log.info("DenoJsRuntime._info stub installed")
    }

    private static let runtimeStubPython = """
    try:
        from yt_dlp.utils._jsruntime import DenoJsRuntime, JsRuntimeInfo
        from yt_dlp.utils._jsruntime import _determine_runtime_path

        def _freetube_deno_info(self):
            path = _determine_runtime_path(self._path, 'deno')
            return JsRuntimeInfo(
                name='deno', path=path,
                version='2.3.0', version_tuple=(2, 3, 0),
                supported=True,
            )

        # Idempotency: only patch once.
        if not getattr(DenoJsRuntime, '_freetube_patched', False):
            DenoJsRuntime._info = _freetube_deno_info
            DenoJsRuntime._freetube_patched = True
    except Exception as _e:
        import sys
        raise
    """

    // MARK: - 4. Pop extension (subprocess.Popen monkey-patch)

    /// Extends the YoutubeDL-iOS `Pop` class (already installed as `subprocess.Popen` by
    /// `injectFakePopen`) to also handle the fake-deno argv path. `yt_dlp.utils.Popen` is
    /// a subclass of `Pop`, so `super().__init__` from yt-dlp's wrapper reaches our
    /// patched `__init__` and `super().communicate` reaches our patched `communicate`.
    ///
    /// **Why monkey-patch the class instead of replacing `subprocess.Popen`:** by the
    /// time we're called, `yt_dlp.utils` has already imported and frozen its `class
    /// Popen(subprocess.Popen):` with the *original* (pre-patch) `Pop` as its base.
    /// Rebinding `subprocess.Popen` to a new class wouldn't affect that MRO. Modifying
    /// the existing `Pop`'s methods does — Python looks up methods dynamically.
    private static func installPopenExtension() throws {
        let fakePathPyLiteral = "'\(fakeDenoPath)'"
        let py = popenExtensionPython.replacingOccurrences(of: "__FAKE_DENO_PATH__", with: fakePathPyLiteral)
        try YtDlpRuntime.runCode(py)
        log.info("Pop class extended with deno handler (path=\(fakeDenoPath, privacy: .public))")
    }

    private static let popenExtensionPython = """
    import subprocess
    import builtins

    _Pop = subprocess.Popen
    _FAKE_DENO_PATH = __FAKE_DENO_PATH__

    if not getattr(_Pop, '_freetube_patched', False):
        _orig_init = _Pop.__init__
        _orig_communicate = _Pop.communicate

        def _is_deno_argv(args):
            try:
                cmd = args[0]
            except Exception:
                return False
            if not isinstance(cmd, (list, tuple)) or len(cmd) == 0:
                return False
            return cmd[0] == _FAKE_DENO_PATH

        def _patched_init(self, *args, **kwargs):
            self._ft_deno = False
            if _is_deno_argv(args):
                self._ft_deno = True
                self._ft_cmd = args[0]
                self.returncode = None
                # yt_dlp.utils.Popen.__init__ sets self.__text_mode via name-mangling
                # (Popen__text_mode). We honor that via the text-mode kwargs the caller
                # passed: yt-dlp's deno provider passes text=True, so stdout/stderr we
                # return must be `str`. Track it so communicate returns the right type.
                self._ft_text_mode = bool(
                    kwargs.get('text')
                    or kwargs.get('universal_newlines')
                    or kwargs.get('encoding')
                    or kwargs.get('errors')
                )
                # Some yt-dlp code paths read .stdin/.stdout/.stderr on the proc object;
                # set placeholders so attribute access doesn't AttributeError.
                self.stdin = None
                self.stdout = None
                self.stderr = None
                return
            _orig_init(self, *args, **kwargs)

        def _patched_communicate(self, *args, **kwargs):
            if not getattr(self, '_ft_deno', False):
                return _orig_communicate(self, *args, **kwargs)

            # communicate(input=None, timeout=None) — yt-dlp passes the JS source
            # positionally as `input`.
            if args:
                stdin = args[0]
            else:
                stdin = kwargs.get('input', None)

            if stdin is None:
                stdin_str = ''
            elif isinstance(stdin, (bytes, bytearray)):
                stdin_str = stdin.decode('utf-8', errors='replace')
            else:
                stdin_str = str(stdin)

            text_mode = getattr(self, '_ft_text_mode', True)
            try:
                result = builtins.eval_js(stdin_str)
                self.returncode = 0
                if text_mode:
                    return (str(result), '')
                else:
                    return (str(result).encode('utf-8'), b'')
            except Exception as e:
                self.returncode = 1
                err_msg = f'freetube-jscore-shim: {e}'
                if text_mode:
                    return ('', err_msg)
                else:
                    return ('', err_msg.encode('utf-8'))

        def _patched_kill(self, *args, **kwargs):
            if getattr(self, '_ft_deno', False):
                return
            # Original Pop.kill takes no args; yt_dlp.utils.Popen.kill calls super().kill()
            # with no args. Pass through cleanly.
            try:
                return _orig_kill(self)
            except TypeError:
                return _orig_kill(self, *args, **kwargs)

        def _patched_wait(self, *args, **kwargs):
            if getattr(self, '_ft_deno', False):
                return self.returncode if self.returncode is not None else 0
            return _orig_wait(self, *args, **kwargs)

        _orig_kill = _Pop.kill
        _orig_wait = _Pop.wait

        _Pop.__init__ = _patched_init
        _Pop.communicate = _patched_communicate
        _Pop.kill = _patched_kill
        _Pop.wait = _patched_wait
        _Pop._freetube_patched = True
    """
}
