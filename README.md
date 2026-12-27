# FreeTube

A native SwiftUI YouTube client for iOS. Cookie-based auth, AVPlayer playback, offline downloads, no Google API key.

For personal use, sideload, or TestFlight only — **not** for public App Store submission.

---

## ⚠️ Disclaimer

FreeTube is a hobby project provided **for personal and educational purposes only**.

- The author is **not responsible** for any potential copyright infringements, terms-of-service violations, or other legal issues arising from your use of this software.
- By using FreeTube you acknowledge that you are **solely responsible** for ensuring your usage complies with YouTube's Terms of Service, the terms of any other site you choose to download from via the "Link" tab, and applicable copyright law in your jurisdiction.
- Downloaded content remains the property of the original rights holders. Do not redistribute material you don't own.
- No warranty of any kind is provided. **Use at your own risk.**

If you do not agree with these terms, do not install or use this software.

---

## Screenshots

<table>
  <tr>
    <td align="center" width="33%">
      <img src="screenshots/01_search_recent_dark_gentleman.jpg" alt="Search tab with recent queries" width="260"><br>
      <sub><b>Search</b> · recent queries pinned above the home feed</sub>
    </td>
    <td align="center" width="33%">
      <img src="screenshots/02_search_keyboard_dance_autocomplete.jpg" alt="Search autocomplete suggestions" width="260"><br>
      <sub><b>Autocomplete</b> · live suggestions as you type</sub>
    </td>
    <td align="center" width="33%">
      <img src="screenshots/03_search_results_dance_music.jpg" alt="Search results list" width="260"><br>
      <sub><b>Results</b> · videos, playlists, channels in one list</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/05_player_dj_silviu_intro.jpg" alt="Full-screen player playing a video" width="260"><br>
      <sub><b>Player</b> · LNPopupUI-driven expanded surface</sub>
    </td>
    <td align="center">
      <img src="screenshots/06_player_controls_club_mix.jpg" alt="Native AVPlayer transport controls" width="260"><br>
      <sub><b>System controls</b> · scrubber, PiP, AirPlay, mute</sub>
    </td>
    <td align="center">
      <img src="screenshots/04_player_downloading_video.jpg" alt="Player showing in-flight yt-dlp download" width="260"><br>
      <sub><b>Live download</b> · yt-dlp progress before playback starts</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/07_library_account_andrew_breus.jpg" alt="Library tab signed in" width="260"><br>
      <sub><b>Library</b> · history, playlists, liked, Watch Later</sub>
    </td>
    <td align="center">
      <img src="screenshots/13_downloads_saved_videos.jpg" alt="Saved-on-device downloads list" width="260"><br>
      <sub><b>Downloads</b> · saved videos, offline-playable</sub>
    </td>
    <td align="center">
      <img src="screenshots/08_downloads_transfer_queue.jpg" alt="Transfer queue with progress" width="260"><br>
      <sub><b>Transfer queue</b> · active downloads with cancel</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/10_link_paste_url.jpg" alt="Link tab with URL field" width="260"><br>
      <sub><b>Link</b> · paste any URL from ~2,000 yt-dlp sites</sub>
    </td>
    <td align="center">
      <img src="screenshots/11_link_preview_instagram_reel.jpg" alt="Format picker for an Instagram reel" width="260"><br>
      <sub><b>Preview</b> · pick format + transcode options</sub>
    </td>
    <td align="center">
      <img src="screenshots/09_settings_downloads_ytdlp.jpg" alt="Settings showing yt-dlp version" width="260"><br>
      <sub><b>Settings</b> · cache limits + yt-dlp auto-refresh</sub>
    </td>
  </tr>
</table>

<sub>Screenshots taken on iPhone 17 Pro · iOS 26 · dark appearance is the only mode.</sub>

---

## Status

| Area | Status |
|---|---|
| Home / Search / Video detail | ✓ |
| Login (Google cookies via WKWebView) | ✓ |
| Subscriptions / Library / History | ✓ |
| Channel screen / Playlist screen | ✓ |
| Like / dislike / save-to-playlist | ✓ |
| Comments (read / write / reply / rate / translate) | ✓ |
| Background audio + lock-screen controls + AirPlay + PiP | ✓ |
| Streaming first; downloads only on request | ✓ |
| "Link" tab — universal downloader for ~2,000 sites via yt-dlp | ✓ |
| Localization: en / es / ru / fr / de | ✓ |
| CarPlay | ✗ |
| Chromecast | ✗ (out of scope) |

---

## Requirements

- Xcode 26 or later
- iOS 17.0 or later (real device recommended — Python / yt-dlp work, but Simulator can be flaky for ffmpeg-heavy paths)
- A Google account (or family-managed account); login is performed inside the app via a WebView

---

## Build

```bash
git clone <this repo>
bash FreeTube/Engine/scripts/bootstrap.sh   # once; fetches Python and yt-dlp, builds FFmpeg
open FreeTube/FreeTube.xcodeproj
```

Set your signing team on the FreeTube target, then ⌘R.

**No Mac?** On GitHub, open Actions → "Build Claude FreeTube IPA" and download the IPA from the finished run. It is unsigned: AltStore, SideStore or Sideloadly sign it with your Apple ID.

### Releases

Each test version has a number: branch `claude-freetube-N`, home screen name "Claude FreeTube N", and the same number in `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`. The bundle ID stays `com.leshko.freetube.claude`, so a new version replaces the last one and keeps its data, next to any other FreeTube build on the phone.

---

## Architecture

```
SwiftUI Views
   ↓ @Environment
@Observable ViewModels (Features/*)
   ↓ async / await
Services (Core/Networking/*)        ←  one Service per YouTubeKit response family
   ↓
YouTubeKitClient (cookies + visitor data)  +  DownloadManager (yt-dlp + ffmpeg)
   ↓
b5i/YouTubeKit  +  FreeTube/Engine (yt-dlp, FFmpeg)
```

**MVVM with a service layer:**

- Views never `import YouTubeKit` or `FreeTubeEngine`.
- ViewModels never network directly; they call services.
- Services are the only place that talks to YouTubeKit, yt-dlp, or ffmpeg.

See `CLAUDE.md` § 6 for the exact mapping from YouTubeKit response types to service methods.

---

## Tech stack

| Layer | Library |
|---|---|
| UI | SwiftUI (`@Observable`, iOS 17+) |
| YouTube API | [`b5i/YouTubeKit`](https://github.com/b5i/YouTubeKit) — cookie-based, no API key |
| Stream extraction | yt-dlp on embedded Python 3.13 (`FreeTube/Engine`) |
| In-process ffmpeg | FFmpeg 9.1 (`FreeTube/Engine`) |
| Playback | `AVFoundation` / `AVKit` (`AVQueuePlayer`, `AVPlayerViewController`, `AVPictureInPictureController`) |
| Mini / expanded player | `LNPopupUI` |
| Now-playing animation | `SwimplyPlayIndicator` |
| Images | `Kingfisher` |
| Persistence | `SwiftData` (`@Model` + `@ModelActor` writer for history/favorites/search) + file extended attributes for downloads metadata |
| Secure storage | Keychain via `Security.framework` |
| Logging | `os.Logger`, subsystem `com.leshko.freetube` (matches the app bundle id) |

---

## Playback pipeline

Playing never saves anything. `PlaybackResolver` picks the first of these that works:

1. **Downloaded file**, if the user saved the video earlier.
2. **`VisionStreamService`**: one request to YouTube as the visionOS client, which needs no token and no JavaScript. Usually returns an HLS playlist.
3. **yt-dlp** (`YtDlp.stream`): slower to start, but follows YouTube's changes.
4. **YouTubeKit**: iOS client, then TV client.

Streaming and downloads work signed in or as a guest. Requests go out without the account first; yt-dlp uses the account only when that fails.

If a stream is refused or breaks off, `PlayerStateManager.recover` carries on from the same position with the next provider. If none works, the player says so and points to Download. Stream addresses are cached in memory for 30 minutes, and "Prefetch next video" looks up the next address without downloading the video.

## Engine

The engine is the local Swift package `FreeTube/Engine`:

| Part | Version | Where |
|---|---|---|
| Python | 3.13.18 (BeeWare's iOS build) | `Frameworks/Python.xcframework` |
| yt-dlp, yt-dlp-ejs, certifi | 2026.12.12, 0.9.0, 2026.11.20 | `python/requirements.txt` |
| FFmpeg, LAME | 9.1, 3.100 | `scripts/build-ffmpeg.sh` |

`Engine/scripts/bootstrap.sh` fetches and builds these; they are not in git. The "Install Python" build phase copies Python and yt-dlp into the app.

---

## Workarounds you should know about

These are the non-obvious bits. If you're refactoring `Core/`, read them first.

### Python runs on one thread, behind JSON

CPython 3.12+ keeps its state per thread. `YtDlpEngine` owns the only thread that calls Python, and only JSON text crosses between Swift and Python.

### ffmpeg runs one job at a time

The ffmpeg tool keeps options and file lists in global variables. `FFmpegRunner` queues every call. The build script adds a reset, so the tool can run repeatedly in one process.

### iOS can't start processes

yt-dlp thinks ffmpeg isn't installed, so Swift joins video and audio. For YouTube's signature challenges, `freetube_engine.py` presents JavaScriptCore to yt-dlp as `deno`.

### Cookie de-duplication prefers `.youtube.com`

Post-login, Apple's `WKHTTPCookieStore` returns identical cookies under both `.youtube.com` and `.google.com` scopes. YouTube only accepts the `.youtube.com` value. `CookieStore.dedupe` enforces that — length-based tiebreaking failed in practice (both scopes were 12 chars).

### Login WebView must use an ephemeral data store

`WKWebsiteDataStore.default()` reuses prior sessions and captures stale cookies. Login flow uses `.nonPersistent()`.

### `SubscriptionRegistry` reconciles YouTubeKit's gaps

YouTubeKit's `subscribeStatus` parser doesn't follow `pageHeaderRenderer` entity-key indirection. Channel screens always showed "Subscribe" even on subscribed channels until we added a `UserDefaults`-backed registry that subscribe/unsubscribe actions flip optimistically.

### `AVQueuePlayer.replaceCurrentItem(with:)` is a no-op on an empty queue

Use `removeAllItems()` + `insert(_:after:)`. The `loadItem` helper does this correctly.

### Don't log from SwiftUI body paths

`DownloadManager.localFile(for:)` is called from `Menu` bodies re-evaluating dozens of times per second under the player's KVO storm. Even `log.debug` floods the device log. Pure functions called from view bodies must be allocation-free and log-free.

---

## Authentication

1. `LoginScreen` shows a `WKWebView` against `accounts.google.com` using an **ephemeral** `WKWebsiteDataStore`.
2. After redirect to `youtube.com`, the cookies are read, de-duplicated (prefer `.youtube.com` scope), serialized to a Cookie-header string, and stored in Keychain.
3. `SessionManager.bootstrap()` reloads them at every app launch.
4. Required cookies: `SAPISID`, `__Secure-3PAPISID`, `LOGIN_INFO`, `SID`, `HSID`, `SSID`, `APISID`. All must be present for `.loggedIn`.
5. On expiry / 401: Keychain is wiped, `AuthState.loggedOut` is set, root routes to Login.

Cookies typically last 1-2 weeks of inactivity. There is no refresh mechanism — YouTube doesn't expose one for cookie-based clients.

---

## Downloads

Two paths into `DownloadManager.ensureDownloaded`:

1. **Download** in a video's ••• menu, in lists and in the player.
2. **Download All** on a playlist.

Plus a third entry point for non-YouTube content:

3. **"Link" tab.** Paste any URL from one of ~2,000 sites yt-dlp supports (Vimeo, Twitter/X, TikTok, SoundCloud, Instagram, …). `YtDlpInfoService` probes via `extract_info`, the Preview screen renders a format picker, and the chosen variant is downloaded by `URLDownloadManager`. Optional on-device transcode to H.264 / MP3 via FFmpeg's `h264_videotoolbox` and `libmp3lame` encoders.

Requests the user is waiting for go ahead of queued background work. Cancelling stops a running download.

All downloaded files land at the **Documents root** and are visible in the iOS Files app under "On My iPhone" (gated by `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` in Info.plist). Metadata (title, channel, original URL, compressed thumbnail, duration) travels with each file as an **extended attribute** — no SwiftData row, no sidecar files.

Settings:
- **Allow cellular data** (default on) — `NWPathMonitor` gates `ensureDownloaded`.
- **Prefetch next video** (default on) — looks up the next item's stream so Next starts at once. Saves nothing.
- **Concurrent fragments** — yt-dlp `--concurrent-fragments`, default 4.
- **Download cache limit** — bytes. When exceeded, oldest downloads get evicted.

---

## Localization

`Localizable.xcstrings` is fully translated for **English / Spanish / Russian / French / German** (236 keys).

To add a string: use `String(localized:)` / `LocalizedStringKey` in code, build once, then translate the new `state: "new"` entries in the catalog.

---

## What this app does not do

Honest list:

- **Doesn't bypass YouTube's PoT enforcement.** Affected content streams via HLS instead of downloading. (N-cipher *is* solved in-process via the JSC bridge.)
- **Doesn't attempt App Store distribution.** Sideload, TestFlight, or personal use only.
- **Doesn't include analytics, telemetry, or remote logging.** Everything goes to `os.Logger`.
- **Doesn't have a refresh-token flow.** Cookies expire, you re-login.
- **Doesn't support Chromecast / Google Cast.** AirPlay only.
- **Doesn't have CarPlay** yet.

---

## Repository layout

```
FreeTube/                    # The Xcode workspace
└── FreeTube/
    ├── App/                 # FreeTubeApp + RootView + AppEnvironment
    ├── Core/
    │   ├── Networking/      # YouTubeKit-backed services
    │   ├── Auth/            # Cookies, Keychain, Login, AuthState, SubscriptionRegistry
    │   ├── Player/          # PlayerStateManager + queue + audio session + now-playing
    │   ├── Download/        # DownloadManager (yt-dlp + ffmpeg + URLSession.background)
    │   ├── Persistence/     # @Model types + PersistenceWriter @ModelActor + DownloadsStore (xattr-backed)
    │   ├── Engine/          # Typed access to yt-dlp (see FreeTube/Engine)
    │   ├── JavaScript/      # JavaScriptCore evaluator for yt-dlp's signature solver
    │   └── Models/          # Domain types
    ├── Features/            # One folder per screen, Screen + ViewModel
    ├── UI/
    │   ├── Player/          # FullScreenPlayer, PlayerSurface, progress overlay
    │   ├── Components/      # Cards, rows, sheets
    │   └── Modifiers/       # ErrorToastModifier
    └── Localizable.xcstrings
```

---

## Contributing

Read `CLAUDE.md` first — it documents the constraints, conventions, and the workarounds in `Core/` that are easy to break by accident.

Tests live in `FreeTubeTests/` mirroring the source structure. Run them before opening a PR.

---

## License

Personal-use / sideload distribution. No public re-distribution intended. See the **Disclaimer** at the top of this README for the full terms under which this software is provided.
