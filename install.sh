#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Overridable so packaging, CI and verification never touch the installed app.
APP_DIR="${COUCHSWIPE_APP_DIR:-$HOME/Applications/躺刷.app}"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
WEB_SRC="$SCRIPT_DIR/web"
WEB_DST="$RESOURCES_DIR/web"
BINARY_PATH="$MACOS_DIR/CouchSwipe"
PLIST_PATH="$CONTENTS_DIR/Info.plist"
ICON_SRC="$SCRIPT_DIR/Assets/AppIcon.icns"
ICON_DST="$RESOURCES_DIR/AppIcon.icns"

# VERSION is the single source of truth for the app version.
VERSION_FILE="$SCRIPT_DIR/VERSION"
[ -f "$VERSION_FILE" ] || { echo "缺少 VERSION 文件: $VERSION_FILE" >&2; exit 1; }
APP_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
[[ "$APP_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || {
  echo "VERSION 应为 x.y.z（当前: '$APP_VERSION'）" >&2
  exit 1
}
BUNDLE_VERSION=$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]} ))

LAUNCH_AFTER_INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --launch)
      LAUNCH_AFTER_INSTALL=true
      ;;
    *)
      echo "未知参数: $arg" >&2
      exit 1
      ;;
  esac
done

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>躺刷</string>
  <key>CFBundleExecutable</key>
  <string>CouchSwipe</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.melomei.couchswipe</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>CouchSwipe</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUNDLE_VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_http._tcp</string>
  </array>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>用于同一 Wi-Fi 下的手机通过局域网网页遥控 Mac 抖音播放。</string>
</dict>
</plist>
EOF

# The plist is also linked into the binary so Bundle.main reports the same
# version when it runs outside the .app (self-test, development).
echo "正在编译 CouchSwipe (arm64)..."
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -framework AppKit \
  -framework SwiftUI \
  -framework Network \
  -framework CoreGraphics \
  -framework CoreImage \
  -framework ApplicationServices \
  -framework CoreAudio \
  -framework SystemConfiguration \
  -framework Security \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PLIST_PATH" \
  "$SCRIPT_DIR"/Sources/*.swift \
  -o "$BINARY_PATH"

rm -rf "$WEB_DST"
mkdir -p "$WEB_DST"
if [ -d "$WEB_SRC" ] && [ -n "$(ls -A "$WEB_SRC" 2>/dev/null || true)" ]; then
  cp -R "$WEB_SRC/." "$WEB_DST/"
  echo "已拷贝 web/ 到 $WEB_DST"
else
  echo "提示: $WEB_SRC 暂为空，已创建空的 $WEB_DST"
fi

rm -f "$ICON_DST"
if [ -f "$ICON_SRC" ]; then
  cp "$ICON_SRC" "$ICON_DST"
  echo "已拷贝图标到 $ICON_DST"
else
  echo "提示: 未找到 $ICON_SRC，使用系统默认图标"
fi

echo "正在签名..."
# "-" is ad-hoc signing for source builders without a certificate. A real identity
# (name or SHA-1) makes the designated requirement "bundle id + certificate", so the
# Accessibility grant survives updates and the updater can pin the signer.
# No --deep: the bundle has a single executable and plain resources, nothing nested to sign.
codesign_args=(--force --sign "${COUCHSWIPE_CODESIGN_IDENTITY:--}")
if [ -n "${COUCHSWIPE_CODESIGN_KEYCHAIN:-}" ]; then
  codesign_args+=(--keychain "$COUCHSWIPE_CODESIGN_KEYCHAIN")
fi
codesign "${codesign_args[@]}" "$APP_DIR"
codesign --verify --strict --verbose=2 "$APP_DIR"
codesign --display --requirements - "$APP_DIR"

# Refresh Finder/Dock icon metadata after the bundle changes.
touch "$APP_DIR"

echo "安装完成: $APP_DIR"

if [ "$LAUNCH_AFTER_INSTALL" = true ]; then
  REAL_APP_DIR="$(cd "$APP_DIR" && pwd -P)"
  REAL_BINARY_PATH="$REAL_APP_DIR/Contents/MacOS/CouchSwipe"
  old_pids=()
  while IFS= read -r line; do
    pid="${line%% *}"
    comm_path="${line#* }"
    if [ -n "$pid" ] && [ "$pid" != "$$" ] && { [ "$comm_path" = "$BINARY_PATH" ] || [ "$comm_path" = "$REAL_BINARY_PATH" ]; }; then
      old_pids+=("$pid")
    fi
  done < <(ps -axo pid=,comm= | sed -E 's/^[[:space:]]+//')

  if [ "${#old_pids[@]}" -gt 0 ]; then
    echo "正在平滑停止旧进程 (${old_pids[*]})..."
    kill -TERM "${old_pids[@]}" 2>/dev/null || true
    for _ in $(seq 1 50); do
      still_running=false
      for pid in "${old_pids[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
          still_running=true
          break
        fi
      done
      [ "$still_running" = false ] && break
      sleep 0.1
    done
    for pid in "${old_pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
    done
  fi

  env -u ELECTRON_RUN_AS_NODE open -g "$APP_DIR"
fi
