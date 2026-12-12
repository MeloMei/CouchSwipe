#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR/build"
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

unsigned=false
if [[ $# == 1 && $1 == --unsigned ]]; then
  unsigned=true
elif [[ $# != 0 ]]; then
  fail '用法：bash android/build_local.sh [--unsigned]'
fi

APP_VERSION=1.2.0
if [[ -f "$PROJECT_DIR/VERSION" ]]; then
  APP_VERSION="$(<"$PROJECT_DIR/VERSION")"
  APP_VERSION="${APP_VERSION%$'\r'}"
fi
# Two decimal places per component keep version codes monotonic and unique.
version_pattern='^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$'
[[ "$APP_VERSION" =~ $version_pattern ]] || fail 'VERSION 应为 x.y.z，次版本和补丁号均须在 0–99 之间。'
APP_VERSION_CODE=$(( BASH_REMATCH[1] * 10000 + BASH_REMATCH[2] * 100 + BASH_REMATCH[3] ))
(( APP_VERSION_CODE > 0 && APP_VERSION_CODE <= 2100000000 )) || fail 'VERSION 超出 Android versionCode 范围。'

[[ -n "$SDK_DIR" ]] || fail '请将 ANDROID_HOME 或 ANDROID_SDK_ROOT 设为 Android SDK 的目录。'
BUILD_TOOLS="$SDK_DIR/build-tools/35.0.0"
ANDROID_JAR="$SDK_DIR/platforms/android-34/android.jar"
[[ -f "$ANDROID_JAR" ]] || fail '请安装 Android SDK Platform 34（platforms;android-34）。'
for tool in aapt2 d8 zipalign; do
  [[ -x "$BUILD_TOOLS/$tool" ]] || fail '请安装 Android SDK Build-Tools 35.0.0（build-tools;35.0.0）。'
done

source "$SCRIPT_DIR/sign_apk.sh"
use_jdk17
for tool in java javac jar zip; do
  command -v "$tool" >/dev/null || fail "缺少 $tool，请安装 JDK 17 或更新版本和 zip。"
done
javac -version >/dev/null 2>&1 || fail '找不到可用的 JDK，请检查 JAVA_HOME 或 PATH。'

mkdir -p "$BUILD_DIR"
stage="$(mktemp -d "$BUILD_DIR/.build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

mkdir -p "$stage/assets/web" "$stage/gen" "$stage/classes" "$stage/dex"
cp "$PROJECT_DIR/web/"{index.html,icon.svg,manifest.webmanifest} "$stage/assets/web/"

"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$stage/res.zip"
"$BUILD_TOOLS/aapt2" link -I "$ANDROID_JAR" --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  --version-name "$APP_VERSION" --version-code "$APP_VERSION_CODE" \
  -A "$stage/assets" --java "$stage/gen" -o "$stage/unaligned.apk" "$stage/res.zip"

sources=()
while IFS= read -r -d '' source; do
  sources+=("$source")
done < <(find "$SCRIPT_DIR/src" "$stage/gen" -name '*.java' ! -name '._*' -type f -print0)
javac -encoding UTF-8 --release 11 -classpath "$ANDROID_JAR" -d "$stage/classes" "${sources[@]}"
jar cf "$stage/classes.jar" -C "$stage/classes" .
"$BUILD_TOOLS/d8" --min-api 26 --lib "$ANDROID_JAR" --output "$stage/dex" "$stage/classes.jar"
zip -qj "$stage/unaligned.apk" "$stage/dex/"classes*.dex
"$BUILD_TOOLS/zipalign" -f 4 "$stage/unaligned.apk" "$stage/aligned.apk"

unsigned_apk="$BUILD_DIR/CouchSwipe-unsigned.apk"
mv -f "$stage/aligned.apk" "$unsigned_apk"
printf '已生成未签名 APK（%s，%s）：%s\n' "$APP_VERSION" "$APP_VERSION_CODE" "$unsigned_apk"
if [[ "$unsigned" == false ]]; then
  sign_apk "$unsigned_apk"
fi
