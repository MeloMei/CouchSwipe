<div align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CouchSwipe Icon" />
  <h1>CouchSwipe</h1>
  <p>Control Douyin Desktop on your big Mac display from bed or the couch using your phone.<br/>Native Swift · Zero dependencies · LAN-only (no cloud, no proxy traffic)</p>
  <p><strong>English</strong> · <a href="README.zh-CN.md">简体中文</a></p>
</div>

**CouchSwipe** (`躺刷`) turns your phone into a clean, responsive touchpad remote for the macOS Douyin desktop app—built for external monitors and relaxed bedside viewing.

## Highlights

- **Zero-dependency native macOS app** — Written in pure Swift using system frameworks (`AppKit`, `SwiftUI`, `Network`, `CoreGraphics`, `CoreAudio`) and compiled directly with `swiftc`. Closing the window (`⌘W`) keeps the remote server running quietly in the background; clicking the Dock icon or pressing `⌘0` brings it back, and `⌘Q` quits cleanly.
- **Clean touchpad, dark or light** — Follows the phone's appearance (switchable from the top bar) and keeps the pad itself empty: a first-run hint fades out after a few seconds, and `?` brings the gesture list back. Supports vertical swipe to switch videos, tap to pause/play, double-tap to like, press-and-hold for 2.0× speed (with a 60-second safety watchdog on Mac so keys never get stuck), and horizontal swipe to seek.
- **Right-edge volume rail with HDMI fallback** — Drag along the outermost 11% of the touchpad to adjust Mac system volume continuously. When audio is routed through an HDMI / DisplayPort monitor where macOS disables system volume control, the rail switches to steps and falls back to Douyin's in-app volume shortcuts (`Shift` + `=` / `-`). The Mac window has its own volume slider and mute button.
- **Dedicated comment-drawer scrolling** — Tap the **Comment** button to toggle Douyin's right-side comment drawer (`X`) and switch the touchpad into comment scroll mode. Dragging moves the pointer over the comment pane and sends smooth pixel scroll events with momentum—no accidental video skips.
- **Bedtime sleep timer & instant screen off** — Pick 15 / 30 / 60 minutes or any custom length (a 1–120 min dial on the phone, a 1–180 min field on the Mac); the last custom length is remembered on both. The countdown shows on the Mac Dock badge. Or double-tap **Sleep Now**. Before calling `pmset displaysleepnow`, CouchSwipe quits Douyin (or pauses and mutes it) so audio never keeps playing in the background—even if `caffeinate` is active.
- **Zero-install Web remote + optional native Android app**:
  - **Web / PWA**: Scan the QR code from any iOS or Android browser. Single self-contained HTML file with no external CDNs, Wake Lock support, and haptic feedback.
  - **Native Android client**: Pure Java + Android SDK with bundled UI, mDNS (`_http._tcp`) auto-discovery of your Mac on LAN (survives router IP changes without re-scanning), native `FLAG_KEEP_SCREEN_ON`, and native haptics.
- **Private LAN-only pairing** — Listens locally on port `17890` with a 128-bit random token (`SecRandomCopyBytes`, constant-time verification). Stored locally after first scan and resettable anytime from the Mac window.

## Quick Start

### 1. Build & install the Mac app

Make sure Xcode Command Line Tools (`xcode-select --install`) and [Douyin Desktop for macOS](https://www.douyin.com/) (`/Applications/抖音.app`) are installed, then clone and build:

```bash
git clone https://github.com/MeloMei/CouchSwipe.git
cd CouchSwipe
./install.sh --launch
```

This compiles, bundles, and ad-hoc signs the app to `~/Applications/躺刷.app` (omit `--launch` to install without opening).

### 2. Grant Accessibility permission

On first launch:

1. Click **前往授权** (Grant Permission) in the top status card and enable **躺刷** under **System Settings → Privacy & Security → Accessibility**.
2. Return to the app and click **重新检测** (Recheck) to confirm the status turns green.
3. If macOS prompts for **Local Network** permission on first phone connection, click **Allow**.

### 3. Connect your phone

Keep your phone and Mac on the same Wi-Fi network:

- **Option A: Mobile browser QR scan (zero install, recommended)**
  Click **配对** (Pair) in the top-right corner of the Mac window and scan the QR code with your phone camera or browser. On iOS Safari or Android Chrome, use **Add to Home Screen** for a full-screen launcher icon.

- **Option B: Native Android app (optional)**
  With JDK 17+, `zip`, and Android SDK (`platforms;android-34` and `build-tools;35.0.0`):
  ```bash
  export ANDROID_HOME="$HOME/Library/Android/sdk"
  ./android/build_local.sh
  ```
  Or build without a local Android SDK using `google-colab-cli` (run `colab usage` once to sign in):
  ```bash
  ./android/build_via_colab.sh
  ```
  The APK is output to `android/build/CouchSwipe.apk`. Once installed, it automatically discovers your Mac via mDNS; paste the pairing link or token once in **More → Re-pair** to bind permanently.

## Gestures & Controls

### Touchpad Gestures

| Zone / Mode | Gesture | Action | Mac Event |
| :--- | :--- | :--- | :--- |
| Touchpad (Video mode) | Swipe up | Next video | `↓` |
| Touchpad (Video mode) | Swipe down | Previous video | `↑` |
| Touchpad | Tap | Play / Pause | `Space` |
| Touchpad | Double-tap | Like | `Z` |
| Touchpad | Press & hold | 2.0× speed while held | Hold / release `→` (60s auto-release watchdog) |
| Touchpad | Swipe left / right | Seek backward / forward | `←` / `→` |
| Right edge (outer 11%) | Drag up / down | Adjust volume | System volume `0–100`, or `Shift` + `=` / `-` on HDMI |
| Touchpad (Comment mode) | Drag up / down | Scroll comments (with momentum) | Moves cursor to right comment drawer + pixel scroll |

### Quick Dock & Menus

| Location | Control | Action | Shortcut / System Action |
| :--- | :--- | :--- | :--- |
| Dock | Like (`点赞`) | Like current video | `Z` |
| Dock | Comment (`评论`) | Toggle comment drawer & comment scroll mode | `X` |
| Dock | Favorite (`收藏`) | Bookmark current video | `C` |
| Dock | Mute (`静音`) | Toggle system audio mute | `osascript` output mute |
| Top bar | Moon (`睡前休眠`) | Preset or dialled 1–180 min timer, quit-on-sleep toggle, double-tap instant sleep | Quit (or pause + mute) Douyin → `pmset displaysleepnow` |
| More sheet | Clean / Fullscreen / Web Fullscreen | Toggle clean-screen, fullscreen or web-fullscreen mode | `J` / `H` / `Y` |
| More sheet | Launch (`打开抖音`) | Open or focus Douyin and move it to the external display | Open `/Applications/抖音.app` + AX move |
| More sheet | Re-pair / Refresh | Update token or re-trigger mDNS discovery | Frontend & Android NSD |

> **Mac tips**: Press `⌘W` to hide the window while keeping the remote active, `⌘0` (or click the Dock icon) to show it again, and `⌘Q` to quit. From Terminal, run `~/Applications/躺刷.app/Contents/MacOS/CouchSwipe --check` for diagnostics , `--smoke-test` for a local HTTP/auth self-test, or `--render-preview <dir>` to write offscreen PNGs of the main window.

## Project Layout

```text
CouchSwipe/
├── Assets/          # App icons (AppIcon.png / AppIcon.icns)
├── Sources/         # Native macOS app (SwiftUI window, HTTP server, input/audio/sleep controller)
├── web/             # Single-file mobile touchpad UI (index.html, manifest.webmanifest, icon.svg)
├── android/         # Native Android client & Gradle-free build scripts
├── install.sh       # One-command macOS compile, bundle & ad-hoc sign script
├── README.md        # English documentation
├── README.zh-CN.md  # Simplified Chinese documentation
└── LICENSE          # MIT License
```

## Requirements

- **macOS**: Apple Silicon (`arm64`), macOS 14.0 (Sonoma) or later, Xcode Command Line Tools, [Douyin Desktop](https://www.douyin.com/) at `/Applications/抖音.app`.
- **Phone**: Any modern iOS or Android browser; optional Android client requires Android 8.0 (API 26) or later.

## FAQ

**1. Accessibility shows "Not Granted" after running `./install.sh` again, even though the toggle is on?**
`install.sh` uses ad-hoc local signing (`codesign --sign -`), so rebuilding changes the binary hash. In **System Settings → Privacy & Security → Accessibility**, toggle **躺刷** off and back on (or remove and re-add `~/Applications/躺刷.app`), then click **重新检测**.

**2. My phone and Mac are on the same Wi-Fi, why won't the remote connect?**
- **Proxy / VPN routing**: If your phone runs Clash, Surge, Shadowrocket, or Stash (especially TUN mode), make sure private LAN ranges (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`) and `*.local` are routed `DIRECT` so local traffic stays on your router and consumes zero proxy/ISP data.
- **Router / macOS permissions**: Ensure AP isolation is disabled on your Wi-Fi router, and allow **躺刷** under **System Settings → Privacy & Security → Local Network**.

**3. Why does HDMI / DisplayPort audio switch to step mode instead of exact volume percentage?**
macOS disables system-level digital volume control for most HDMI / DisplayPort outputs. CouchSwipe detects this automatically and sends Douyin's in-app volume shortcuts (`Shift` + `=` / `-`) instead.

**4. Where is configuration stored?**
In `~/Library/Application Support/CouchSwipe/config.json` (mode `0600`), defaulting to port `17890`. Edit `port` (`1024–65535`) and restart the app to change ports, or click **重置配对码** in the Mac window to revoke old tokens.

## License

Licensed under the [MIT License](LICENSE). Copyright (c) 2026 MeloMei.
