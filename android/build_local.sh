#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR/build"
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

[[ -n "$SDK_DIR" ]] || fail '请将 ANDROID_HOME 或 ANDROID_SDK_ROOT 设为 Android SDK 的目录。'
BUILD_TOOLS="$SDK_DIR/build-tools/35.0.0"
ANDROID_JAR="$SDK_DIR/platforms/android-34/android.jar"
[[ -f "$ANDROID_JAR" ]] || fail '请安装 Android SDK Platform 34（platforms;android-34）。'
for tool in aapt2 d8 zipalign apksigner; do
  [[ -x "$BUILD_TOOLS/$tool" ]] || fail '请安装 Android SDK Build-Tools 35.0.0（build-tools;35.0.0）。'
done

if [[ -n "${JAVA_HOME:-}" ]]; then
  export PATH="$JAVA_HOME/bin:$PATH"
fi
for tool in java javac jar keytool zip; do
  command -v "$tool" >/dev/null || fail "缺少 $tool，请安装 JDK 17 或更新版本和 zip。"
done
javac -version >/dev/null 2>&1 || fail '找不到可用的 JDK，请检查 JAVA_HOME 或 PATH。'

mkdir -p "$BUILD_DIR"
stage="$(mktemp -d "$BUILD_DIR/.build.XXXXXX")"
key_stage=''
cleanup() {
  rm -rf "$stage"
  if [[ -n "$key_stage" ]]; then
    rm -rf "$key_stage"
  fi
}
trap cleanup EXIT

mkdir -p "$stage/assets/web" "$stage/gen" "$stage/classes" "$stage/dex"
cp "$PROJECT_DIR/web/"{index.html,icon.svg,manifest.webmanifest} "$stage/assets/web/"

"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$stage/res.zip"
"$BUILD_TOOLS/aapt2" link -I "$ANDROID_JAR" --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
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

key_dir="${ANDROID_USER_HOME:-$HOME/.android}"
debug_key="$key_dir/debug.keystore"
if [[ ! -f "$debug_key" ]]; then
  mkdir -p "$key_dir"
  key_stage="$(mktemp -d "$key_dir/.couchswipe-key.XXXXXX")"
  keytool -genkeypair -keystore "$key_stage/debug.keystore" -storetype JKS \
    -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=Android Debug,O=Android,C=US'
  chmod 600 "$key_stage/debug.keystore"
  if ! ln "$key_stage/debug.keystore" "$debug_key" 2>/dev/null && [[ ! -f "$debug_key" ]]; then
    fail "无法创建调试签名文件 $debug_key"
  fi
fi

"$BUILD_TOOLS/apksigner" sign --ks "$debug_key" --ks-key-alias androiddebugkey \
  --ks-pass pass:android --key-pass pass:android --out "$stage/CouchSwipe.apk" "$stage/aligned.apk"
"$BUILD_TOOLS/apksigner" verify "$stage/CouchSwipe.apk"
mv -f "$stage/CouchSwipe.apk" "$BUILD_DIR/CouchSwipe.apk"
printf 'APK 已生成并通过签名校验：%s\n' "$BUILD_DIR/CouchSwipe.apk"
