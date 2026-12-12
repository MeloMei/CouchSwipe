#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR/build"
DEPS_DIR="$BUILD_DIR/deps"
ZXING_URL="https://repo1.maven.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar"
ZXING_SHA256="8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82"
ZXING_JAR="$DEPS_DIR/zxing-core-3.5.3.jar"
source "$SCRIPT_DIR/sign_apk.sh"
use_jdk17
# Colab only needs the unsigned build inputs.
export -n COUCHSWIPE_KEYSTORE COUCHSWIPE_KEYSTORE_PASS

if ! command -v colab >/dev/null; then
  echo '请先安装 google-colab-cli。' >&2
  exit 1
fi
if [[ ! -f "$HOME/.config/colab-cli/token.json" ]] &&
  ! { command -v security >/dev/null && security find-generic-password -s google-colab-cli >/dev/null 2>&1; }; then
  echo 'Colab 未登录，请先在终端执行 colab usage。' >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/couchswipe-colab.XXXXXX")"
COLAB_CFG="$STAGE_DIR/colab.json"
SESSION="couchswipe-apk"
SRC_TAR="$STAGE_DIR/source.tar.gz"
REMOTE_PY="$STAGE_DIR/build.py"
started=false

cleanup() {
  if [[ "$started" == true ]]; then
    colab --config "$COLAB_CFG" stop -s "$SESSION" >/dev/null 2>&1 || true
  fi
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

ensure_local_zxing() {
  local actual_sha=''
  if [[ -f "$ZXING_JAR" ]]; then
    actual_sha="$(shasum -a 256 "$ZXING_JAR" | awk '{print tolower($1)}')"
    if [[ "$actual_sha" == "$ZXING_SHA256" ]]; then
      return 0
    fi
    rm -f "$ZXING_JAR"
  fi
  local tmp_jar="$STAGE_DIR/zxing.part"
  curl -fsSL --retry 3 "$ZXING_URL" -o "$tmp_jar" || {
    rm -f "$tmp_jar"
    echo '下载 zxing-core 依赖失败。' >&2
    exit 1
  }
  actual_sha="$(shasum -a 256 "$tmp_jar" | awk '{print tolower($1)}')"
  if [[ "$actual_sha" != "$ZXING_SHA256" ]]; then
    rm -f "$tmp_jar"
    echo "zxing-core JAR SHA-256 校验失败（期望 $ZXING_SHA256，实际 $actual_sha）。" >&2
    exit 1
  fi
  mkdir -p "$DEPS_DIR"
  mv -f "$tmp_jar" "$ZXING_JAR"
}

ensure_local_zxing

mkdir -p "$STAGE_DIR/source/android/build/deps" "$STAGE_DIR/source/web"
cp "$SCRIPT_DIR/"{AndroidManifest.xml,build_local.sh} "$STAGE_DIR/source/android/"
cp "$ZXING_JAR" "$STAGE_DIR/source/android/build/deps/zxing-core-3.5.3.jar"
# The unsigned builder needs the JDK checks, never the signing code or credentials.
declare -f try_jdk17 use_jdk17 > "$STAGE_DIR/source/android/sign_apk.sh"
(
  cd "$PROJECT_DIR"
  while IFS= read -r -d '' file; do
    mkdir -p "$STAGE_DIR/source/$(dirname "$file")"
    cp "$file" "$STAGE_DIR/source/$file"
  done < <(find android/src android/res -type f \
    \( -name '*.java' -o -name '*.xml' -o -name '*.png' \) ! -name '._*' -print0)
  if [[ -f VERSION ]]; then
    cp VERSION "$STAGE_DIR/source/"
  fi
)
cp "$PROJECT_DIR/web/"{index.html,icon.svg,manifest.webmanifest} "$STAGE_DIR/source/web/"
COPYFILE_DISABLE=1 tar --no-xattrs --exclude='._*' --exclude='.DS_Store' \
  -czf "$SRC_TAR" -C "$STAGE_DIR/source" .

cat > "$REMOTE_PY" <<'PYEOF'
import os
from pathlib import Path
import subprocess
from urllib.request import urlretrieve


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


work = Path("/content/couchswipe")
work.mkdir(exist_ok=True)
run("tar", "-xzf", "/content/couchswipe-source.tar.gz", "-C", work)
run("apt-get", "update", "-qq")
run("apt-get", "install", "-y", "-qq", "openjdk-17-jdk-headless", "unzip", "zip")

sdk = Path("/content/android-sdk")
env = {
    **os.environ,
    "JAVA_HOME": "/usr/lib/jvm/java-17-openjdk-amd64",
    "ANDROID_HOME": str(sdk),
    "ANDROID_SDK_ROOT": str(sdk),
}
env["PATH"] = f"{env['JAVA_HOME']}/bin:{env['PATH']}"
sdkmanager = sdk / "cmdline-tools/latest/bin/sdkmanager"
if not sdkmanager.exists():
    cmdline = sdk / "cmdline-tools"
    cmdline.mkdir(parents=True, exist_ok=True)
    archive = sdk / "cmdline-tools.zip"
    urlretrieve(
        "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip",
        archive,
    )
    run("unzip", "-q", "-o", archive, "-d", cmdline)
    (cmdline / "cmdline-tools").rename(cmdline / "latest")
    archive.unlink()

run(sdkmanager, "--licenses", env=env, input=b"y\n" * 64)
run(sdkmanager, "platforms;android-34", "build-tools;35.0.0", env=env)
run("bash", work / "android/build_local.sh", "--unsigned", env=env)
PYEOF

started=true
colab --config "$COLAB_CFG" new -s "$SESSION"
colab --config "$COLAB_CFG" upload -s "$SESSION" "$SRC_TAR" /content/couchswipe-source.tar.gz
colab --config "$COLAB_CFG" exec -s "$SESSION" --timeout 0 -f "$REMOTE_PY"
unsigned_apk="$BUILD_DIR/CouchSwipe-unsigned.apk"
mkdir -p "$BUILD_DIR"
colab --config "$COLAB_CFG" download -s "$SESSION" /content/couchswipe/android/build/CouchSwipe-unsigned.apk "$STAGE_DIR/CouchSwipe-unsigned.apk"
mv -f "$STAGE_DIR/CouchSwipe-unsigned.apk" "$unsigned_apk"
printf '已下载未签名 APK：%s\n' "$unsigned_apk"
if ! find_apksigner >/dev/null && [[ ! -s "$APKSIGNER_JAR" ]]; then
  mkdir -p "$(dirname "$APKSIGNER_JAR")"
  colab --config "$COLAB_CFG" download -s "$SESSION" /content/android-sdk/build-tools/35.0.0/lib/apksigner.jar "$STAGE_DIR/apksigner.jar"
  mv -f "$STAGE_DIR/apksigner.jar" "$APKSIGNER_JAR"
fi
sign_apk "$unsigned_apk"
