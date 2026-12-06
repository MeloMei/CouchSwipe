#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR/build"
APK_OUT="$BUILD_DIR/CouchSwipe.apk"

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

mkdir -p "$STAGE_DIR/source/android" "$STAGE_DIR/source/web"
cp "$SCRIPT_DIR/"{AndroidManifest.xml,build_local.sh} "$STAGE_DIR/source/android/"
cp -R "$SCRIPT_DIR/"{src,res} "$STAGE_DIR/source/android/"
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
run("bash", work / "android/build_local.sh", env=env)
PYEOF

started=true
colab --config "$COLAB_CFG" new -s "$SESSION"
colab --config "$COLAB_CFG" upload -s "$SESSION" "$SRC_TAR" /content/couchswipe-source.tar.gz
colab --config "$COLAB_CFG" exec -s "$SESSION" --timeout 0 -f "$REMOTE_PY"
colab --config "$COLAB_CFG" download -s "$SESSION" /content/couchswipe/android/build/CouchSwipe.apk "$STAGE_DIR/CouchSwipe.apk"
mkdir -p "$BUILD_DIR"
mv -f "$STAGE_DIR/CouchSwipe.apk" "$APK_OUT"
printf 'APK 已生成：%s\n' "$APK_OUT"
