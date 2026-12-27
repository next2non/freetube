"""Python half of FreeTube's yt-dlp engine.

Swift never touches Python objects. It calls ``dispatch(name, json) -> json`` through the C bridge
(``CFreeTubePython.c``) and gets events back through the built-in ``_freetube`` module:

    _freetube.eval_js(code) -> str          run JavaScript in JavaScriptCore
    _freetube.emit(job, json) -> bool       log/progress event; True means "cancel this job"

iOS can't start processes, so ``subprocess.Popen`` is replaced by a class that answers for one
program only: a virtual ``deno`` backed by JavaScriptCore, which yt-dlp needs to solve YouTube's
signature challenges. Every other program (ffmpeg included) is "not installed"; Swift does the muxing.
"""
import errno
import http.cookiejar
import json
import os
import subprocess
import sys
import time

import _freetube

DENO = '/freetube/deno'
DENO_VERSION = '2.9.8'

_CONSOLE = '''(function() {
var __out = [];
var console = {
  log: function() { __out.push(Array.prototype.map.call(arguments, String).join(' ')); },
  error: function() {}, warn: function() {}, info: function() {}, debug: function() {}
};
%s
;return __out.join('\\n');
})()'''


class _EnginePopen(subprocess.Popen):
    """``subprocess.Popen`` for a platform without processes."""

    def __init__(self, args, *_, text=None, universal_newlines=None, encoding=None, errors=None, **__):
        self._child_created = False  # keeps the inherited __del__ quiet
        self.returncode = None
        self.stdin = self.stdout = self.stderr = None
        self.pid = 0
        self.args = args
        self._text = bool(text or universal_newlines or encoding or errors)
        argv = [args] if isinstance(args, (str, bytes, os.PathLike)) else list(args)
        if not argv or os.fspath(argv[0]) != DENO:
            name = argv[0] if argv else ''
            raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), name)
        self._argv = argv

    def communicate(self, input=None, timeout=None):
        out, err = '', ''
        self.returncode = 0
        if '--version' in self._argv:
            out = f'deno {DENO_VERSION}\n'
        else:
            code = input.decode() if isinstance(input, (bytes, bytearray)) else (input or '')
            try:
                out = _freetube.eval_js(_CONSOLE.replace('%s', code, 1))
            except RuntimeError as e:
                self.returncode, err = 1, str(e)
        return (out, err) if self._text else (out.encode(), err.encode())

    def poll(self):
        return self.returncode

    def wait(self, timeout=None):
        if self.returncode is None:
            self.returncode = 0
        return self.returncode

    def kill(self):
        pass

    terminate = kill

    def send_signal(self, sig):
        pass

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass


subprocess.Popen = _EnginePopen


# --- loading yt-dlp ----------------------------------------------------------------------------

_update_error = None


def _load_yt_dlp():
    """Import yt-dlp: a downloaded update if there is a working one, else the copy in the app."""
    global _update_error
    update = os.environ.get('FREETUBE_YTDLP_UPDATE')
    if update and os.path.isfile(update):
        sys.path.insert(0, update)
        try:
            import yt_dlp
            return yt_dlp
        except BaseException as e:  # yt_dlp raises ImportError/SystemExit on a too-old Python
            _update_error = f'{type(e).__name__}: {e}'
            sys.path.remove(update)
            for name in [n for n in sys.modules if n.split('.')[0] in ('yt_dlp', 'yt_dlp_ejs', 'yt_dlp_plugins')]:
                del sys.modules[name]
            sys.path_importer_cache.pop(update, None)
            try:
                os.remove(update)
            except OSError:
                pass
    import yt_dlp
    return yt_dlp


yt_dlp = _load_yt_dlp()


# --- helpers -----------------------------------------------------------------------------------

class _Logger:
    def __init__(self, job):
        self._job = job

    def _emit(self, level, message):
        _freetube.emit(self._job, json.dumps({'type': 'log', 'level': level, 'message': str(message)}))

    def debug(self, message):
        self._emit('debug' if message.startswith('[debug] ') else 'info', message)

    def info(self, message):
        self._emit('info', message)

    def warning(self, message, *_, **__):
        self._emit('warning', message)

    def error(self, message, *_, **__):
        self._emit('error', message)


def _options(job, **extra):
    return {
        'logger': _Logger(job),
        'noplaylist': True,
        'noprogress': True,
        'socket_timeout': 20,
        'retries': 3,
        'cachedir': os.environ.get('FREETUBE_CACHE') or False,
        'js_runtimes': {'deno': {'path': DENO}},
        **extra,
    }


def _sessions(args):
    """Cookie sets to try, in order. Guests have at most one (consent and visitor cookies). With an
    account, go without it first: that keeps the account out of requests that don't need it."""
    cookies = args.get('cookies') or []
    return [[], cookies] if cookies and args.get('account') else [cookies]


def _open(options, cookies):
    """A YoutubeDL that holds the session in memory only, each cookie limited to its own site."""
    ydl = yt_dlp.YoutubeDL(options)
    ydl.cookiejar.set_policy(http.cookiejar.DefaultCookiePolicy(
        strict_ns_domain=http.cookiejar.DefaultCookiePolicy.DomainStrictNonDomain))
    for c in cookies:
        shared = c['domain'].startswith('.')
        ydl.cookiejar.set_cookie(http.cookiejar.Cookie(
            0, c['name'], c['value'], None, False, c['domain'], shared, shared, c.get('path') or '/', True,
            True, c.get('expires'), c.get('expires') is None, None, None, {}))
    return ydl


def _each_session(args, options, work):
    """Run `work(ydl)` with each session until one succeeds."""
    sessions = _sessions(args)
    for i, cookies in enumerate(sessions):
        try:
            with _open(options, cookies) as ydl:
                return work(ydl)
        except yt_dlp.utils.DownloadCancelled:
            raise
        except yt_dlp.utils.YoutubeDLError:
            if i == len(sessions) - 1:
                raise


def _codec(value):
    return None if value in (None, '', 'none') else value


def _tracks(f):
    """(has video, has audio). Only the word 'none' rules a track out; sites often leave codecs unknown."""
    return f.get('vcodec') != 'none', f.get('acodec') != 'none'


def _single(info):
    """First real entry when an extractor answers with a playlist."""
    while info and info.get('_type') in ('playlist', 'multi_video') and info.get('entries'):
        info = next((e for e in info['entries'] if e), None)
    if not info:
        raise yt_dlp.utils.DownloadError('No media found at this address')
    return info


_FORMAT_KEYS = ('format_id', 'url', 'ext', 'width', 'height', 'fps', 'vbr', 'abr', 'tbr', 'protocol')


def _format(f):
    out = {k: f.get(k) for k in _FORMAT_KEYS}
    out['vcodec'] = _codec(f.get('vcodec'))
    out['acodec'] = _codec(f.get('acodec'))
    size = f.get('filesize') or f.get('filesize_approx')
    out['filesize'] = int(size) if size else None
    return out


# --- commands ----------------------------------------------------------------------------------

def versions(_args):
    try:
        from yt_dlp.dependencies import yt_dlp_ejs
        ejs = yt_dlp_ejs.version if yt_dlp_ejs else None
    except Exception:
        ejs = None
    return {
        'python': sys.version.split()[0],
        'yt_dlp': yt_dlp.version.__version__,
        'ejs': ejs,
        'update_error': _update_error,
    }


def probe(args):
    """Describe the media behind any address yt-dlp supports."""
    info = _each_session(args, _options(args.get('job', 0)),
                         lambda ydl: _single(ydl.extract_info(args['url'], download=False)))
    keys = ('id', 'title', 'uploader', 'channel', 'webpage_url', 'thumbnail', 'duration',
            'description', 'extractor_key', 'extractor')
    out = {k: info.get(k) for k in keys}
    out['is_live'] = bool(info.get('is_live'))
    formats = info.get('formats') or ([info] if info.get('url') else [])
    out['formats'] = [_format(f) for f in formats if f.get('format_id')]
    return out


def _pick_stream(info, max_height):
    """Something AVPlayer can open directly: an HLS master playlist, else one file with sound+video."""
    formats = [f for f in info.get('formats') or [] if not f.get('has_drm')]
    hls = [f for f in formats if str(f.get('protocol', '')).startswith('m3u8')]

    def found(f, url, kind):
        return {'url': url, 'kind': kind, 'user_agent': (f.get('http_headers') or {}).get('User-Agent')}

    for f in hls:
        if f.get('manifest_url'):
            return found(f, f['manifest_url'], 'hls')
    muxed = [f for f in formats if all(_tracks(f)) and f.get('url') and (f in hls or f.get('ext') == 'mp4')]
    if muxed:
        fits = [f for f in muxed if (f.get('height') or 0) <= max_height]
        best = (max(fits, key=lambda f: f.get('height') or 0) if fits
                else min(muxed, key=lambda f: f.get('height') or 0))
        return found(best, best['url'], 'hls' if best in hls else 'file')
    raise yt_dlp.utils.DownloadError('No streamable format')


def stream(args):
    """Resolve a playable address without downloading anything."""
    return _each_session(args, _options(args.get('job', 0)), lambda ydl: _pick_stream(
        _single(ydl.extract_info(args['url'], download=False)), args.get('max_height') or 1080))


def download(args):
    """Download to ``stem.<format id>.<ext>`` files; Swift joins them afterwards."""
    job = args.get('job', 0)
    files = {}
    last_event = 0

    def hook(d):
        nonlocal last_event
        if d.get('status') == 'downloading':
            if time.monotonic() - last_event < 0.2:
                return
            last_event = time.monotonic()
        info = d.get('info_dict') or {}
        video, audio = _tracks(info)
        event = {
            'type': 'progress',
            'status': d.get('status'),
            'downloaded': int(d.get('downloaded_bytes') or 0),
            'total': int(d.get('total_bytes') or d.get('total_bytes_estimate') or 0),
            'speed': int(d.get('speed') or 0),
            'eta': int(d.get('eta') or 0),
            'phase': 'stream' if video and audio else 'video' if video else 'audio' if audio else 'stream',
        }
        if d.get('status') == 'finished' and d.get('filename'):
            files[d['filename']] = {'path': d['filename'], 'has_video': video, 'has_audio': audio}
        if _freetube.emit(job, json.dumps(event)):
            raise yt_dlp.utils.DownloadCancelled('Cancelled')

    options = _options(
        job,
        format=args['format'],
        outtmpl={'default': args['stem'].replace('%', '%%') + '.%(format_id)s.%(ext)s'},
        concurrent_fragment_downloads=max(1, min(16, args.get('fragments') or 8)),
        progress_hooks=[hook],
        fixup='never',
        overwrites=True,
        # YouTube slows down each connection. "dashy" splits its files into 10 MB pieces, which then
        # download side by side like any other fragments.
        extractor_args={'youtube': {'formats': ['dashy']}},
    )

    def fetch(ydl):
        files.clear()
        ydl.extract_info(args['url'], download=True)
        if not files:
            raise yt_dlp.utils.DownloadError('Nothing was downloaded')

    _each_session(args, options, fetch)
    return {'files': list(files.values())}


_COMMANDS = {'versions': versions, 'probe': probe, 'stream': stream, 'download': download}


def dispatch(name, payload):
    try:
        return json.dumps({'ok': _COMMANDS[name](json.loads(payload))}, default=str)
    except BaseException as e:
        message = str(e) or type(e).__name__
        if isinstance(e, yt_dlp.utils.YoutubeDLError):
            message = yt_dlp.utils.remove_terminal_sequences(message).removeprefix('ERROR: ')
        return json.dumps({'error': {'type': type(e).__name__, 'message': message}})
