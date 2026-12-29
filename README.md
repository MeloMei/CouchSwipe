<div align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CouchSwipe Icon" />
  <h1>CouchSwipe</h1>
  <p>Control Douyin Desktop on your big Mac display from bed or the couch using your phone.<br/>Native Swift · Zero dependencies · LAN-only (no cloud, no proxy traffic)</p>
  <p><strong>English</strong> · <a href="README.zh-CN.md">简体中文</a></p>
</div>

<p align="center">
  <img src="docs/screenshots/remote.png" width="30%" alt="Touchpad with the series capsule" />
  <img src="docs/screenshots/comments.png" width="30%" alt="Big-type comment reader" />
  <img src="docs/screenshots/finish-up.png" width="30%" alt="Finish up: sleep timer and slide to turn off the display" />
</p>

**CouchSwipe** (`躺刷`) turns your phone into a touchpad remote for the macOS Douyin desktop app—built for external monitors and relaxed bedside viewing.

## Highlights

- **Zero-dependency native macOS app** — Pure Swift on system frameworks (`AppKit`, `SwiftUI`, `Network`, `CoreGraphics`, `CoreAudio`), compiled directly with `swiftc`. Closing the window (`⌘W`) keeps the remote server running in the background. It can launch Douyin and moves its window to the external display when one is connected.
- **A touchpad that follows your finger** — Swipe vertically to switch videos, tap to pause/play, double-tap to like, press and hold for 2.0× speed (with a 60-second watchdog on the Mac so keys never get stuck), swipe horizontally to seek. Haptics fire the moment your finger lands; the direction is read after 14px, so a diagonal upward swipe still switches videos, and swipes that start on the dock or the series capsule work too.
- **Volume in sync with the Mac** — The outermost 11% of the touchpad is a volume rail that reads and writes system volume through CoreAudio; changing volume on the Mac (keys or Control Center) shows up on the phone right away. When audio goes through an HDMI / DisplayPort monitor that macOS can't adjust, the rail switches to steps and sends Douyin's in-app volume shortcuts. The Android app can also drive Mac volume with the phone's hardware volume keys.
- **Big-type comment reader** — Read the current video's comments and replies on the phone at an adjustable size. Photos in comments open full screen with pinch zoom, double-tap zoom and drag to dismiss.
- **Series: next episode in one tap** — When a video belongs to a series (`合集`), a capsule appears above the dock: tap **下一集** for the next episode, or the series name for a big-type episode list.
- **Finish up (`收工`)** — Stop playback and turn off the display after 15 / 30 / 45 / 60 minutes, with the remaining minutes on the Mac Dock badge. Or slide to turn off the display now, or quit Douyin only (tap twice within 3 seconds). CouchSwipe quits Douyin (or pauses and mutes it) before calling `pmset displaysleepnow`, so nothing keeps playing and the display turns off even with `caffeinate` active.
- **Live status** — The phone holds a status request open until something changes on the Mac, so Douyin going to the background, volume, finish-up settings and series titles update right away without constant polling.
- **Zero-install Web remote + native Android app**:
  - **Web / PWA**: Scan the QR code from any iOS or Android browser. A single self-contained HTML file with no external CDNs, Wake Lock and haptics. Dark by default, with a light theme in the top bar.
  - **Native Android client**: Pure Java + Android SDK with the web UI bundled, mDNS (`_http._tcp`) discovery of your Mac (survives router IP changes), and a system Back on the main screen that asks for a second Back before leaving.
- **Private LAN-only pairing** — Listens on port `17890` with a 128-bit random token (`SecRandomCopyBytes`, constant-time comparison), resettable anytime from the Mac window. Nothing goes through a cloud server.
- **Signed releases and in-app updates** — Releases are signed with a fixed certificate, so the Accessibility grant survives upgrades. Both the Mac and Android apps can update themselves; the Mac app only accepts updates signed by the same certificate.

## Quick Start

### 1. Install the Mac app

**Download a release (recommended)**: Get `CouchSwipe-macOS-arm64.zip` from [Releases](https://github.com/MeloMei/CouchSwipe/releases/latest), unzip it, and drag **躺刷** into `~/Applications` or `/Applications`. The app is signed with a self-signed certificate and not notarized by Apple, so macOS blocks the first launch: click **Open Anyway** at the bottom of **System Settings → Privacy & Security**. You won't be asked again.

**Build from source**: With Xcode Command Line Tools installed (`xcode-select --install`):

```bash
git clone https://github.com/MeloMei/CouchSwipe.git
cd CouchSwipe
./install.sh --launch
```

This compiles, bundles and signs the app to `~/Applications/躺刷.app` (omit `--launch` to install without opening). It signs ad-hoc by default; see [Code signing](#code-signing) to keep the Accessibility grant across rebuilds.

Either way, [Douyin Desktop for macOS](https://www.douyin.com/) must be installed at `/Applications/抖音.app`.

### 2. Grant Accessibility permission

On first launch, click **前往授权** (Grant Permission) in the status card and enable **躺刷** under **System Settings → Privacy & Security → Accessibility**. The window switches to **已授权** (Granted) on its own. If macOS asks for **Local Network** access when the phone first connects, click **Allow**.

### 3. Connect your phone

Keep the phone and Mac on the same Wi-Fi network:

- **Option A: Browser QR scan (zero install)**
  Click **扫码连接** (Scan to connect) in the Mac window and scan the QR code with the phone camera or browser. On iOS Safari or Android Chrome, use **Add to Home Screen** for a full-screen launcher.

- **Option B: Android app**
  Download `CouchSwipe.apk` from [Releases](https://github.com/MeloMei/CouchSwipe/releases/latest). It finds your Mac on the LAN; scan or paste the pairing link once and it connects directly from then on.

  To build it yourself you need JDK 17+, `zip` and the Android SDK (`platforms;android-34` and `build-tools;35.0.0`):
  ```bash
  export ANDROID_HOME="$HOME/Library/Android/sdk"
  ./android/build_local.sh
  ```
  Or build in a cloud sandbox with `google-colab-cli` (run `colab usage` once to sign in):
  ```bash
  ./android/build_via_colab.sh
  ```
  The APK is written to `android/build/CouchSwipe.apk`.

## Gestures & Controls

### Touchpad

| Zone / Mode | Gesture | Action | Mac Event |
| :--- | :--- | :--- | :--- |
| Touchpad (video mode) | Swipe up | Next video | `↓` |
| Touchpad (video mode) | Swipe down | Previous video | `↑` |
| Dock / series capsule | Press and swipe up / down | Same as the touchpad; without moving it's a normal tap | `↓` / `↑` |
| Touchpad | Tap | Play / pause | `Space` |
| Touchpad | Double-tap | Like | `Z` |
| Touchpad | Press & hold | 2.0× speed while held | Hold / release `→` (60s auto-release) |
| Touchpad | Swipe left / right | Seek backward / forward | `←` / `→` |
| Right edge (outer 11%) | Drag up / down | Adjust volume | CoreAudio system volume `0–100`, or `Shift` + `=` / `-` on HDMI |
| Touchpad (comment scroll mode, fallback when the reader can't load comments) | Drag up / down | Scroll Douyin's comment pane on the big screen (with momentum) | Moves the cursor to the comment drawer + pixel scroll |

### Buttons & Sheets

| Location | Control | Action | Shortcut / System Action |
| :--- | :--- | :--- | :--- |
| Dock | Like (`点赞`) | Like the current video | `Z` |
| Dock | Comment (`评论`) | Open the comment reader on the phone | Opens and reads Douyin's comment pane |
| Dock | Favorite (`收藏`) | Bookmark the current video | `C` |
| Dock | Mute (`静音`) | Toggle system mute | CoreAudio output mute |
| Dock | Fullscreen (`全屏`) | Toggle Douyin fullscreen | `H` |
| Top bar | Sun / Moon | Switch dark / light | — |
| Top bar | Power | Finish up: sleep timer, display off now, quit Douyin only | Quit (or pause + mute) Douyin → `pmset displaysleepnow` |
| Series capsule | Series name / 下一集 | Episode list / next episode | Drives Douyin's series sidebar |
| More sheet | Clean screen / Web fullscreen | Toggle Douyin clean-screen or web-fullscreen | `J` / `Y` |
| More sheet | Refresh / Re-pair | Re-check the connection or change the pairing token | Frontend state & mDNS rescan |
| More sheet | Volume keys control Mac (Android) | Use the phone's volume keys for Mac volume | CoreAudio system volume |
| More sheet | Glass / Check for updates | Tune the glass material; check for and install updates | — |

> **Mac tips**: `⌘W` hides the window while the remote keeps running, `⌘0` (or the Dock icon) brings it back, `⌘Q` quits. From Terminal, `~/Applications/躺刷.app/Contents/MacOS/CouchSwipe --check` prints diagnostics, `--smoke-test` runs a local self-test, and `--render-preview <dir>` writes offscreen PNGs of the main window.

## Code signing

macOS ties the Accessibility grant to the code signature. An ad-hoc signature changes with every build, so a rebuild needs a fresh grant. With a fixed certificate the grant is keyed to "bundle id + certificate" and survives upgrades, and the in-app updater checks that a new build carries the same certificate.

To sign your own builds the same way, create a self-signed identity in a dedicated keychain (the login keychain is never touched):

```bash
COUCHSWIPE_IDENTITY_PASSPHRASE_FILE=<passphrase file> \
  scripts/create_codesign_identity.sh <keychain file> <backup.p12>
security unlock-keychain <keychain file>   # once per login / after reboot
COUCHSWIPE_CODESIGN_IDENTITY=<certificate SHA-1> COUCHSWIPE_CODESIGN_KEYCHAIN=<keychain file> ./install.sh
```

## Project Layout

```text
CouchSwipe/
├── Assets/          # App icons
├── Sources/         # Native macOS app (SwiftUI window, HTTP server, input/audio control, finish up, updater)
├── web/             # Single-file phone touchpad (index.html, manifest.webmanifest, icon.svg)
├── android/         # Native Android client & Gradle-free build scripts
├── ios/             # Native iOS client (SwiftUI)
├── scripts/         # Mac packaging, signing identity setup
├── tools/icon/      # Draws the Mac and iOS app icons from web/icon.svg
├── tools/preview/   # Web UI preview: stand-in Mac service, headless Pixel screenshots, flow checks
├── docs/            # README screenshots
├── install.sh       # One-command macOS compile, bundle & sign
└── VERSION          # Single source of the app version
```

## Development

- **Preview the web UI**: `node tools/preview/scenes.mjs --theme both --out <dir>` captures every main phone state at Pixel 9 size without a phone or a Mac. See [tools/preview/README.md](tools/preview/README.md).
- **Check the web UI**: `node --test tools/preview/flows.test.mjs` drives the main phone flows by touch against the stand-in Mac and checks both the requests sent and what the screen shows.
- **CI**: Pushes to `main` and pull requests build the Mac app (with its self-test) and the Android app and run the phone UI checks on GitHub Actions, depending on what changed.
- **Releases**: Bump `VERSION` and push a `v<version>` tag. The workflow builds and signs the Mac zip and the APK and creates a draft release; write the notes and publish it by hand.

## Requirements

- **macOS**: Apple Silicon (`arm64`), macOS 14.0 (Sonoma) or later; [Douyin Desktop](https://www.douyin.com/), verified with 8.8.1. The comment reader and series detection depend on Douyin's UI structure and may break on other versions. Building from source needs Xcode Command Line Tools.
- **Phone**: Any modern iOS or Android browser; the Android app needs Android 8.0 (API 26) or later.

## FAQ

**1. Accessibility shows "not granted" after an upgrade or rebuild, even though the toggle is on?**
The old entry doesn't match the new signature. In **System Settings → Privacy & Security → Accessibility**, toggle **躺刷** off and back on (or remove and re-add it); the window switches back to granted on its own. Releases use a fixed certificate from 1.5.0 on, so upgrading from 1.4.0 or earlier needs this once and later upgrades don't. Ad-hoc source builds need it after every rebuild—use [Code signing](#code-signing) to avoid that.

**2. My phone and Mac are on the same Wi-Fi, why won't the remote connect?**
- **Proxy / VPN routing**: If the phone runs Clash, Surge, Shadowrocket or Stash (especially in TUN mode), route private LAN ranges (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`) and `*.local` as `DIRECT` so local traffic stays on your router.
- **Router / macOS permissions**: Make sure AP isolation is off on the router, and allow **躺刷** under **System Settings → Privacy & Security → Local Network**.

**3. Why does volume move in steps and mute not work on HDMI / DisplayPort audio?**
macOS offers no system volume control for most HDMI / DisplayPort outputs. CouchSwipe detects this and sends Douyin's in-app volume shortcuts (`Shift` + `=` / `-`) instead.

**4. Where is configuration stored?**
In `~/Library/Application Support/CouchSwipe/config.json` (mode `0600`), port `17890` by default. Edit `port` (`1024–65535`) and restart the app to change it, or click **重置配对码** (Reset pairing code) in the Mac window to revoke old phones.

## License

Licensed under the [MIT License](LICENSE). Copyright (c) 2026 MeloMei.

Interface icons are from [Kubai Icons](https://github.com/kubai087/kubai-icons) (Line style), MIT License, Copyright (c) 2026 Kubai087 and the Kubai Icons contributors.
