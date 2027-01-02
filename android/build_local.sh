#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR/build"
DEPS_DIR="$BUILD_DIR/deps"
ZXING_URL="https://repo1.maven.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar"
ZXING_SHA256="8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82"
ZXING_JAR="$DEPS_DIR/zxing-core-3.5.3.jar"
ZXING_DEX_JAR="$DEPS_DIR/zxing-core-3.5.3-dex.jar"
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$SDK_DIR" ]]; then
  for candidate in "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
    if [[ -d "$candidate" ]]; then
      SDK_DIR="$candidate"
      break
    fi
  done
fi

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    fail '缺少 sha256sum 或 shasum，无法校验依赖完整性。'
  fi
}

ensure_zxing_jar() {
  local actual_sha=''
  mkdir -p "$DEPS_DIR"
  if [[ -f "$ZXING_JAR" ]]; then
    actual_sha="$(sha256_file "$ZXING_JAR")"
    if [[ "$actual_sha" == "$ZXING_SHA256" ]]; then
      return 0
    fi
    rm -f "$ZXING_JAR" "$ZXING_DEX_JAR"
  fi
  local tmp_jar
  tmp_jar="$(mktemp "$DEPS_DIR/.zxing.XXXXXX")"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 "$ZXING_URL" -o "$tmp_jar" || {
      rm -f "$tmp_jar"
      fail '下载 zxing-core 依赖失败。'
    }
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' "$ZXING_URL" "$tmp_jar" || {
      rm -f "$tmp_jar"
      fail '下载 zxing-core 依赖失败。'
    }
  else
    rm -f "$tmp_jar"
    fail '缺少 curl 或 python3，无法下载 zxing-core 依赖。'
  fi
  actual_sha="$(sha256_file "$tmp_jar")"
  if [[ "$actual_sha" != "$ZXING_SHA256" ]]; then
    rm -f "$tmp_jar"
    fail "zxing-core JAR SHA-256 校验失败（期望 $ZXING_SHA256，实际 $actual_sha）。"
  fi
  rm -f "$ZXING_DEX_JAR"
  mv -f "$tmp_jar" "$ZXING_JAR"
}

ensure_zxing_dex() {
  [[ -s "$ZXING_DEX_JAR" && "$ZXING_DEX_JAR" -nt "$ZXING_JAR" ]] && return 0
  local tmp_dex
  tmp_dex="$(mktemp "$DEPS_DIR/.zxing-dex.XXXXXX")"
  rm -f "$tmp_dex"
  local tmp_dex_zip="${tmp_dex}.jar"
  "$BUILD_TOOLS/d8" --intermediate --min-api 26 --lib "$ANDROID_JAR" --output "$tmp_dex_zip" "$ZXING_JAR" || {
    rm -f "$tmp_dex_zip"
    fail '预编译 zxing-core DEX 失败。'
  }
  mv -f "$tmp_dex_zip" "$ZXING_DEX_JAR"
}

unsigned=false
if [[ $# == 1 && $1 == --unsigned ]]; then
  unsigned=true
elif [[ $# != 0 ]]; then
  fail '用法：bash android/build_local.sh [--unsigned]'
fi

# VERSION is the single source of truth for the app version.
[[ -f "$PROJECT_DIR/VERSION" ]] || fail "缺少 VERSION 文件：$PROJECT_DIR/VERSION"
APP_VERSION="$(<"$PROJECT_DIR/VERSION")"
APP_VERSION="${APP_VERSION%$'\r'}"
# Two decimal places per component keep version codes monotonic and unique.
version_pattern='^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$'
[[ "$APP_VERSION" =~ $version_pattern ]] || fail 'VERSION 应为 x.y.z，次版本和补丁号均须在 0–99 之间。'
APP_VERSION_CODE=$(( BASH_REMATCH[1] * 10000 + BASH_REMATCH[2] * 100 + BASH_REMATCH[3] ))
(( APP_VERSION_CODE > 0 && APP_VERSION_CODE <= 2100000000 )) || fail 'VERSION 超出 Android versionCode 范围。'

[[ -n "$SDK_DIR" && -d "$SDK_DIR" ]] || fail '请将 ANDROID_HOME 或 ANDROID_SDK_ROOT 设为 Android SDK 的目录。'
export ANDROID_HOME="$SDK_DIR"
BUILD_TOOLS="$SDK_DIR/build-tools/35.0.0"
if [[ ! -d "$BUILD_TOOLS" && -d "$SDK_DIR/build-tools" ]]; then
  BUILD_TOOLS="$(find "$SDK_DIR/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
fi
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
ensure_zxing_jar
ensure_zxing_dex
javac -encoding UTF-8 --release 11 -Xlint:all,-serial -classpath "$ANDROID_JAR:$ZXING_JAR" -d "$stage/classes" "${sources[@]}"
jar cf0 "$stage/classes.jar" -C "$stage/classes" .
"$BUILD_TOOLS/d8" --min-api 26 --lib "$ANDROID_JAR" --output "$stage/dex" "$stage/classes.jar" "$ZXING_DEX_JAR"
zip -qj "$stage/unaligned.apk" "$stage/dex/"classes*.dex
"$BUILD_TOOLS/zipalign" -f 4 "$stage/unaligned.apk" "$stage/aligned.apk"

unsigned_apk="$BUILD_DIR/CouchSwipe-unsigned.apk"
mv -f "$stage/aligned.apk" "$unsigned_apk"
printf '已生成未签名 APK（%s，%s）：%s\n' "$APP_VERSION" "$APP_VERSION_CODE" "$unsigned_apk"
if [[ "$unsigned" == false ]]; then
  sign_apk "$unsigned_apk"
fi
