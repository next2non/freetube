"""End-to-end check of the engine without an iPhone.

Usage: python3.13 run_tests.py <folder with unpacked yt_dlp, yt_dlp_ejs and certifi>
Needs gcc, node, ffmpeg and the Python 3.13 development files.
"""
import functools, http.server, json, os, pathlib, shutil, subprocess, sys, tempfile, threading, zipfile

here = pathlib.Path(__file__).resolve().parent
engine = here.parent
packages = pathlib.Path(sys.argv[1]).resolve()
tmp = pathlib.Path(tempfile.mkdtemp(prefix='ftengine'))
sh = lambda *a, **k: subprocess.run([str(x) for x in a], check=True, **k)

flags = subprocess.check_output(['python3.13-config', '--includes', '--ldflags', '--embed'], text=True).split()
sh('gcc', '-Wall', '-O1', '-g', f'-I{engine}/Sources/CFreeTubePython/include', here / 'harness.c',
   engine / 'Sources/CFreeTubePython/CFreeTubePython.c', '-o', tmp / 'harness', *flags, '-lpthread')

# The shipped engine module, told it is on iOS.
(tmp / 'mod').mkdir()
(tmp / 'mod/freetube_engine.py').write_text(
    "import sys, types; sys.platform = 'ios'; s = types.ModuleType('_ios_support'); s.objc = None\n"
    "s.get_platform_ios = lambda: ('iOS', '27.0', 'iPhone', False); sys.modules['_ios_support'] = s\n"
    f"__file__ = {str(engine / 'python/freetube_engine.py')!r}\n"
    "exec(compile(open(__file__).read(), __file__, 'exec'))\n")

media = tmp / 'media'; media.mkdir()
src = ['-f', 'lavfi', '-i', 'testsrc=size=320x180:rate=25:duration=12', '-f', 'lavfi', '-i', 'sine=duration=12']
ff = ['ffmpeg', '-v', 'error', '-y']
sh(*ff, *src, '-c:v', 'libx264', '-g', '25', '-pix_fmt', 'yuv420p', '-c:a', 'aac', media / 'clip.mp4')
sh(*ff, '-i', media / 'clip.mp4', '-c', 'copy', '-hls_time', '1', '-hls_list_size', '0', '-hls_playlist_type', 'vod', media / 'v.m3u8')
(media / 'master.m3u8').write_text('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,CODECS="avc1.64000d,mp4a.40.2"\nv.m3u8\n')
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Quiet, directory=str(media)))
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{server.server_port}'

def run(*calls, **env):
    argv = [x if isinstance(x, str) else json.dumps(x) for x in calls]
    e = {'PATH': os.environ['PATH'], 'HOME': str(tmp), 'ENGINE_CACHE': str(tmp / 'pyc'), 'FREETUBE_CACHE': str(tmp / 'cache'),
         'no_proxy': '127.0.0.1', 'ENGINE_PATHS': f'{tmp / "mod"}:{packages}', **env}
    p = subprocess.run([tmp / 'harness', *argv], env=e, capture_output=True, text=True, timeout=180)
    if os.environ.get('VERBOSE'): print(p.stderr)
    assert p.returncode == 0, (p.returncode, p.stdout, p.stderr)
    return [(int(n), json.loads(r)) for _, n, r in (l.split('\t', 2) for l in p.stdout.splitlines())]

def check(name, ok, detail=''):
    print(('PASS ' if ok else 'FAIL ') + name, detail)
    if not ok: check.failed = True
check.failed = False

plain = lambda r: {k: r.get('ok', {}).get(k) for k in ('url', 'kind')}
(_, v), = run('versions', {})
v = v['ok']; check('versions', v['yt_dlp'] == '2026.12.12' and v['ejs'] == '0.9.0' and v['python'].startswith('3.13'), v)

(_, p), (_, s), (_, s2), (_, bad) = run(
    'probe', {'url': f'{base}/master.m3u8'}, 'stream', {'url': f'{base}/master.m3u8'},
    'stream', {'url': f'{base}/clip.mp4'}, 'probe', {'url': f'{base}/missing.mp4'})
check('probe HLS', p['ok']['formats'][0]['protocol'] == 'm3u8_native' and p['ok']['formats'][0]['vcodec'], p['ok']['formats'][0]['format_id'])
check('stream HLS returns the master playlist', plain(s) == {'url': f'{base}/master.m3u8', 'kind': 'hls'}, s)
check('stream a plain mp4', plain(s2) == {'url': f'{base}/clip.mp4', 'kind': 'file'}, s2)
check('missing media is an error, not a crash', 'error' in bad, bad.get('error', {}).get('message', '')[:80])

(n, d), (_, c), (_, again) = run(
    'download', {'url': f'{base}/master.m3u8', 'format': 'bv/b', 'stem': str(tmp / 'out100%'), 'fragments': 4, 'job': 1},
    'cancel', '2', 'download', {'url': f'{base}/clip.mp4', 'format': 'b', 'stem': str(tmp / 'gone'), 'job': 2},
    'versions', {})
f = d['ok']['files'][0]
check('threaded fragment download', n > 1 and os.path.getsize(f['path']) > 10000, (n, f))
check('cancel', c.get('error', {}).get('type') == 'DownloadCancelled', c)
check('engine still works after cancel', 'ok' in again)

# The signature solver: real solver scripts, real yt-dlp provider, bare JavaScript context.
(tmp / 'mod/freetube_engine.py').write_text((tmp / 'mod/freetube_engine.py').read_text() + '''
def solver(_):
    from yt_dlp.extractor.youtube.jsc._builtin.deno import DenoJCP
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import ScriptType
    logs = []
    class Log:
        def __getattr__(self, n): return lambda m, *a, **k: logs.append(n + ": " + str(m))
    with yt_dlp.YoutubeDL(_options(0)) as ydl:
        ie = ydl.get_info_extractor("Youtube"); ie.set_downloader(ydl)
        p = DenoJCP(ie, Log(), {})
        ok = p.is_available()
        from yt_dlp.extractor.youtube.jsc.provider import JsChallengeRequest, JsChallengeType, NChallengeInput
        req = [JsChallengeRequest(JsChallengeType.N, NChallengeInput("https://x/player.js", ["abc123"]))]
        solved = json.loads(p._run_js_runtime(p._construct_stdin(
            "_result.n = x => x.split('').reverse().join('')", True, req)))
        try:
            parsed = p._run_js_runtime(p._construct_stdin("var a = (function(){ var _yt = {}; return _yt; })();", False, req))
        except Exception as e:
            parsed = "ERR " + str(e)[:200]
        return {"available": ok, "version": p.runtime_info.version, "source": p._lib_script.source.value,
                "solved": solved["responses"][0], "parsed": parsed[:200], "logs": logs}
_COMMANDS["solver"] = solver
''')
(_, j), = run('solver', {})
j = j.get('ok', j)
check('signature solver scripts load and run', j.get('available') is True and j.get('solved', {}).get('data') == {'abc123': '321cba'}, j)

# Sessions: guests send their visitor cookies; accounts are only used when the guest attempt fails.
seen = []
class Gate(http.server.BaseHTTPRequestHandler):
    """Needs a cookie for /private/, and answers ?range=a-b slowly, like YouTube's per-connection limit."""
    blob = os.urandom(8 << 20)
    def log_message(self, *a): pass
    def do_HEAD(self): self.do_GET()
    def do_GET(self):
        seen.append((self.path, self.headers.get('Cookie')))
        if self.path.startswith('/private/') and 'member=yes' not in (self.headers.get('Cookie') or ''):
            self.send_error(403); return
        body = b'0' * 5000
        if 'range=' in self.path:
            a, b = map(int, self.path.split('range=')[1].split('-')); body = self.blob[a:b + 1]
        self.send_response(200); self.send_header('Content-Type', 'video/mp4')
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        if self.command == 'GET':
            for i in range(0, len(body), 1 << 17):
                self.wfile.write(body[i:i + (1 << 17)])
                if 'range=' in self.path: __import__('time').sleep(0.05)
gate = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Gate)
threading.Thread(target=gate.serve_forever, daemon=True).start()
site = f'http://127.0.0.1:{gate.server_port}'
jar = [{'name': 'member', 'value': 'yes', 'domain': '127.0.0.1', 'path': '/', 'expires': 4102444800},
       {'name': 'other', 'value': 'secret', 'domain': '.youtube.com', 'path': '/'}]
engine_file = tmp / 'mod/freetube_engine.py'
engine_file.write_text(engine_file.read_text() + "\nimport http.cookiejar as _c; _orig=_c.Cookie.__init__\n"
    "def _plain(self,*a,**k): _orig(self,*a,**k); self.secure = False  # the test server has no TLS\n_c.Cookie.__init__=_plain\n" + '''
def pieces(args):
    size, step = 8 << 20, 1 << 20
    info = {"id": "x", "title": "x", "extractor": "t", "extractor_key": "T", "formats": [{
        "format_id": "1", "ext": "mp4", "url": args["url"], "protocol": "http_dash_segments", "filesize": size, "vcodec": "avc1", "acodec": "none",
        "fragments": [{"url": f"{args['url']}?range={a}-{a + step - 1}"} for a in range(0, size, step)]}]}
    with yt_dlp.YoutubeDL(_options(0, outtmpl={"default": args["stem"]}, fixup="never", concurrent_fragment_downloads=args["n"])) as ydl:
        t = time.monotonic(); ydl.process_ie_result(info, download=True)
        return time.monotonic() - t
_COMMANDS["pieces"] = pieces
''')
(_, guest), = run('stream', {'url': f'{site}/private/a.mp4'})
check('no session: refused', 'error' in guest, guest.get('error', {}).get('message', '')[:60])
seen.clear()
(_, acc), = run('stream', {'url': f'{site}/private/a.mp4', 'cookies': jar, 'account': True})
check('account is used after the guest attempt fails', 'ok' in acc and seen[0][1] is None and 'member=yes' in seen[-1][1], acc)
check('cookies stay on their own site', not any('secret' in (c or '') for _, c in seen))
seen.clear()
run('stream', {'url': f'{site}/a.mp4', 'cookies': jar, 'account': True})
check('account is not sent when it is not needed', all(c is None for _, c in seen), len(seen))
(_, one), = run('pieces', {'url': f'{site}/p.mp4', 'stem': str(tmp / 'p1'), 'n': 1})
(_, eight), = run('pieces', {'url': f'{site}/p.mp4', 'stem': str(tmp / 'p8'), 'n': 8})
same = (tmp / 'p8').read_bytes() == Gate.blob
check('8 pieces at once beat 1, and the file is intact', same and eight['ok'] < one['ok'] / 2.5, (round(one['ok'], 2), round(eight['ok'], 2), same))
gate.shutdown()

# Update handling: a good update is used; a broken one is dropped for the built-in copy.
good = tmp / 'good.zip'
with zipfile.ZipFile(good, 'w') as z:
    for pkg in ('yt_dlp', 'yt_dlp_ejs'):
        for q in (packages / pkg).rglob('*'):
            if q.is_file() and '__pycache__' not in q.parts:
                data = q.read_bytes()
                if q.name == 'version.py': data = data.replace(b'2026.12.12', b'2099.01.01')
                z.writestr(str(q.relative_to(packages)), data)
(_, u), = run('versions', {}, FREETUBE_YTDLP_UPDATE=str(good))
check('downloaded update is used', u['ok']['yt_dlp'] == '2099.01.01', u['ok'])
broken = tmp / 'broken.zip'
with zipfile.ZipFile(broken, 'w') as z: z.writestr('yt_dlp/__init__.py', 'raise ImportError("needs Python 3.99")')
(_, u), = run('versions', {}, FREETUBE_YTDLP_UPDATE=str(broken))
check('broken update falls back', u['ok']['yt_dlp'] == '2026.12.12' and not broken.exists(), u['ok'])

server.shutdown(); shutil.rmtree(tmp)
sys.exit(check.failed)
