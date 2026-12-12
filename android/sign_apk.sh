#!/usr/bin/env bash
# Shared by the two build entry points, sourced on the signing Mac only.
APKSIGNER_JAR="$HOME/.cache/couchswipe/apksigner.jar"

try_jdk17() {
  local home="$1" version
  [[ -n "$home" && -x "$home/bin/java" && -x "$home/bin/javac" ]] || return 1
  version="$("$home/bin/java" -XshowSettings:properties -version 2>&1 |
    awk '$1 == "java.specification.version" {print $3}')" || return 1
  [[ "$version" =~ ^[0-9]+$ ]] && (( version >= 17 )) || return 1
  export JAVA_HOME="$home"
  if [[ "${PATH%%:*}" != "$home/bin" ]]; then
    export PATH="$home/bin:$PATH"
  fi
}

use_jdk17() {
  local home
  for home in "${JAVA_HOME:-}" /{opt/homebrew,usr/local}/opt/{openjdk@17,openjdk@21,openjdk}/libexec/openjdk.jdk/Contents/Home; do
    try_jdk17 "$home" && return 0
  done
  if [[ -x /usr/libexec/java_home ]] && home="$(/usr/libexec/java_home -v '17+' 2>/dev/null)"; then
    try_jdk17 "$home" && return 0
  fi
  echo '需要 JDK 17 或更新版本，请执行 brew install openjdk@17 或 brew install openjdk，并检查 JAVA_HOME。' >&2
  return 1
}

find_apksigner() {
  local sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
  if [[ -x "$sdk/build-tools/35.0.0/apksigner" ]]; then
    printf '%s\n' "$sdk/build-tools/35.0.0/apksigner"
  else
    command -v apksigner
  fi
}

sign_apk() (
  set -euo pipefail
  use_jdk17
  unsigned_apk="$1"
  key_stage=''
  build_dir="$(dirname "$unsigned_apk")"
  sign_stage="$(mktemp -d "$build_dir/.sign.XXXXXX")"
  trap 'rm -rf "$sign_stage"; if [[ -n "$key_stage" ]]; then rm -rf "$key_stage"; fi' EXIT

  local -a signer
  if signer_path="$(find_apksigner)"; then
    signer=("$signer_path")
  elif [[ -s "$APKSIGNER_JAR" ]]; then
    signer=(java -jar "$APKSIGNER_JAR")
  else
    printf '缺少 apksigner，请安装 Android SDK Build-Tools 35.0.0。未签名 APK 已保留：%s\n' "$unsigned_apk" >&2
    exit 1
  fi

  COUCHSWIPE_KEYSTORE="${COUCHSWIPE_KEYSTORE:-$HOME/.config/couchswipe/android-release.keystore}"
  export COUCHSWIPE_KEYSTORE_PASS="${COUCHSWIPE_KEYSTORE_PASS:-couchswipe-local-keystore}"
  umask 077
  key_dir="$(dirname "$COUCHSWIPE_KEYSTORE")"
  mkdir -p "$key_dir"
  key_dir="$(cd "$key_dir" && pwd -P)"
  if [[ "$key_dir/" == "$PROJECT_DIR/"* || -L "$COUCHSWIPE_KEYSTORE" ]] ||
      git -C "$key_dir" rev-parse --git-dir >/dev/null 2>&1; then
    echo '签名密钥须位于 Git 仓库外的独立目录，不能使用符号链接。' >&2
    exit 1
  fi
  if [[ ! -O "$key_dir" || "$key_dir" == "$HOME" || "$key_dir" == "$HOME/.config" ]]; then
    echo '请为 COUCHSWIPE_KEYSTORE 指定独立的私有目录。' >&2
    exit 1
  fi
  chmod 700 "$key_dir"
  if [[ ! -f "$COUCHSWIPE_KEYSTORE" ]]; then
    key_stage="$(mktemp -d "$key_dir/.key.XXXXXX")"
    keytool -genkeypair -keystore "$key_stage/release.keystore" -storetype PKCS12 \
      -storepass:env COUCHSWIPE_KEYSTORE_PASS -keypass:env COUCHSWIPE_KEYSTORE_PASS \
      -alias couchswipe -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=CouchSwipe'
    # A simultaneous build must never replace the first key.
    ln "$key_stage/release.keystore" "$COUCHSWIPE_KEYSTORE" || exit 1
  fi
  chmod 600 "$COUCHSWIPE_KEYSTORE"
  "${signer[@]}" sign --ks "$COUCHSWIPE_KEYSTORE" --ks-key-alias couchswipe \
    --ks-pass env:COUCHSWIPE_KEYSTORE_PASS --key-pass env:COUCHSWIPE_KEYSTORE_PASS \
    --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
    --out "$sign_stage/CouchSwipe.apk" "$unsigned_apk"
  "${signer[@]}" verify --verbose "$sign_stage/CouchSwipe.apk"
  mv -f "$sign_stage/CouchSwipe.apk" "$build_dir/CouchSwipe.apk"
  rm -f "$unsigned_apk"
  printf 'APK 已通过本机签名校验：%s\n' "$build_dir/CouchSwipe.apk"
)
