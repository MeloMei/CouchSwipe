#!/usr/bin/env bash
# Builds, verifies and zips the Mac app exactly as UpdateManager expects it:
# CouchSwipe-macOS-arm64.zip containing a single top-level 躺刷.app.
#
# Signing is configured through the variables install.sh understands
# (COUCHSWIPE_CODESIGN_IDENTITY, COUCHSWIPE_CODESIGN_KEYCHAIN); the default is
# an ad-hoc signature. The zip lands in $COUCHSWIPE_DIST_DIR (default: build/).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
DIST_DIR="${COUCHSWIPE_DIST_DIR:-$ROOT_DIR/build}"
APP_NAME="躺刷.app"
ASSET_NAME="CouchSwipe-macOS-arm64.zip"
BUNDLE_ID="com.melomei.couchswipe"
SIGN_IDENTITY="${COUCHSWIPE_CODESIGN_IDENTITY:--}"

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/couchswipe-package.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

app_dir="$work_dir/build/$APP_NAME"
COUCHSWIPE_APP_DIR="$app_dir" "$ROOT_DIR/install.sh"

expected_version="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
binary="$app_dir/Contents/MacOS/CouchSwipe"

plist_value() {
  plutil -extract "$2" raw -o - "$1/Contents/Info.plist"
}

# Same checks UpdateManager.extractVerifyAndLaunch runs on the downloaded app.
verify_app() {
  local app="$1"
  [[ "$(plist_value "$app" CFBundleIdentifier)" == "$BUNDLE_ID" ]] || fail "Bundle ID 不是 $BUNDLE_ID"
  [[ "$(plist_value "$app" CFBundleShortVersionString)" == "$expected_version" ]] ||
    fail "Info.plist 版本与 VERSION ($expected_version) 不一致"
  codesign --verify --strict --deep "$app"
  local details
  details="$(codesign -dvv "$app" 2>&1)"
  if [[ "$SIGN_IDENTITY" == "-" ]]; then
    grep -q '^Signature=adhoc' <<< "$details" || fail "期望临时签名，但签名信息不是 adhoc"
  else
    ! grep -q '^Signature=adhoc' <<< "$details" && grep -q '^Authority=' <<< "$details" ||
      fail "期望使用身份 $SIGN_IDENTITY 签名，但实际是临时签名或未签名"
  fi
}

echo "正在校验构建产物..."
verify_app "$app_dir"
smoke_log="$work_dir/smoke-test.json"
"$binary" --smoke-test > "$smoke_log" || { cat "$smoke_log" >&2; fail "--smoke-test 未通过"; }

zip_path="$work_dir/$ASSET_NAME"
ditto -c -k --keepParent --norsrc --noextattr --noqtn "$app_dir" "$zip_path"

echo "正在校验压缩包..."
extract_dir="$work_dir/extract"
mkdir "$extract_dir"
ditto -x -k "$zip_path" "$extract_dir"
shopt -s nullglob dotglob
extracted=("$extract_dir"/*)
[[ ${#extracted[@]} == 1 && "${extracted[0]##*/}" == "$APP_NAME" ]] || fail "压缩包顶层必须只有 $APP_NAME"
verify_app "${extracted[0]}"

mkdir -p "$DIST_DIR"
mv -f "$zip_path" "$DIST_DIR/$ASSET_NAME"
printf '%s  %s 字节\n' "$DIST_DIR/$ASSET_NAME" "$(stat -f %z "$DIST_DIR/$ASSET_NAME")"
shasum -a 256 "$DIST_DIR/$ASSET_NAME"
