#!/usr/bin/env bash
# Creates the self-signed code-signing identity used to sign CouchSwipe releases.
#
#   COUCHSWIPE_IDENTITY_PASSPHRASE=... scripts/create_codesign_identity.sh <keychain-file> <backup.p12>
#   COUCHSWIPE_IDENTITY_PASSPHRASE_FILE=... scripts/create_codesign_identity.sh <keychain-file> <backup.p12>
#
# The passphrase protects both the dedicated keychain and the .p12 backup. It is read
# from the environment or a file and never appears in argv or in the output.
#
# Build with the result:
#   security unlock-keychain <keychain-file>          # once per login session / after reboot
#   COUCHSWIPE_CODESIGN_IDENTITY=<sha1> COUCHSWIPE_CODESIGN_KEYCHAIN=<keychain-file> ./install.sh
#
# The login keychain and the user keychain search list are never touched: codesign finds the
# identity through --keychain alone, even though the certificate is untrusted.
set -euo pipefail

# Apple's LibreSSL on purpose: OpenSSL 3+ writes PKCS#12 files (PBKDF2/AES, SHA-256 MAC)
# that `security import` rejects with "MAC verification failed".
OPENSSL=/usr/bin/openssl
CERT_NAME="CouchSwipe Release Signing"
BUNDLE_ID="com.melomei.couchswipe"
VALID_DAYS=3650

if [ "$#" -ne 2 ]; then
  echo "用法: $0 <钥匙串文件路径> <p12 导出路径>" >&2
  exit 64
fi
KEYCHAIN_PATH="$1"
P12_PATH="$2"

if [ -n "${COUCHSWIPE_IDENTITY_PASSPHRASE_FILE:-}" ]; then
  PASSPHRASE="$(tr -d '\r\n' < "$COUCHSWIPE_IDENTITY_PASSPHRASE_FILE")"
else
  PASSPHRASE="${COUCHSWIPE_IDENTITY_PASSPHRASE:-}"
fi
# The passphrase is fed to `security -i` as text, so keep it free of quoting characters.
if ! [[ "$PASSPHRASE" =~ ^[A-Za-z0-9+/=_.@%^~-]{12,}$ ]]; then
  echo "需要通过 COUCHSWIPE_IDENTITY_PASSPHRASE 或 COUCHSWIPE_IDENTITY_PASSPHRASE_FILE 提供口令：至少 12 位，仅限 A-Z a-z 0-9 + / = _ . @ % ^ ~ -（可用 openssl rand -base64 24 生成）" >&2
  exit 64
fi
for target in "$KEYCHAIN_PATH" "$P12_PATH"; do
  if [ -e "$target" ]; then
    echo "拒绝覆盖已存在的文件: $target" >&2
    exit 73
  fi
done

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
export COUCHSWIPE_IDENTITY_PASSPHRASE_INTERNAL="$PASSPHRASE"

cat > "$WORK_DIR/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CERT_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days "$VALID_DAYS" \
  -config "$WORK_DIR/openssl.cnf" -keyout "$WORK_DIR/key.pem" -out "$WORK_DIR/cert.pem" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$WORK_DIR/key.pem" -in "$WORK_DIR/cert.pem" -name "$CERT_NAME" \
  -out "$WORK_DIR/identity.p12" -passout env:COUCHSWIPE_IDENTITY_PASSPHRASE_INTERNAL
CERT_SHA1="$("$OPENSSL" x509 -in "$WORK_DIR/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"

mkdir -p "$(dirname "$KEYCHAIN_PATH")" "$(dirname "$P12_PATH")"

# `security -i` takes the commands from stdin, which keeps the passphrase out of the process list.
# set-key-partition-list lets Apple tools (codesign) use the key without an access prompt; no -t
# on set-keychain-settings means the keychain never auto-locks.
{
  echo "create-keychain -p $PASSPHRASE \"$KEYCHAIN_PATH\""
  echo "set-keychain-settings \"$KEYCHAIN_PATH\""
  echo "unlock-keychain -p $PASSPHRASE \"$KEYCHAIN_PATH\""
  echo "import \"$WORK_DIR/identity.p12\" -k \"$KEYCHAIN_PATH\" -P $PASSPHRASE -T /usr/bin/codesign"
  echo "set-key-partition-list -S apple-tool:,apple: -s -k $PASSPHRASE \"$KEYCHAIN_PATH\""
} | security -i > /dev/null

install -m 600 "$WORK_DIR/identity.p12" "$P12_PATH"

# Prove the setup end to end: sign a copy of a system binary with the new identity.
cp /usr/bin/true "$WORK_DIR/probe"
codesign --force --sign "$CERT_SHA1" --keychain "$KEYCHAIN_PATH" --identifier "$BUNDLE_ID" "$WORK_DIR/probe" 2> /dev/null

echo "证书 SHA-1:      $CERT_SHA1"
echo "钥匙串:          $KEYCHAIN_PATH"
echo "p12 备份:        $P12_PATH"
echo "designated requirement（用它签出的包）:"
codesign --display --requirements - "$WORK_DIR/probe" 2>&1 | sed -n 's/^designated => /  /p'
echo
echo "使用: security unlock-keychain \"$KEYCHAIN_PATH\"（重启后需要再解锁一次，否则 codesign 会弹窗并卡住）"
echo "      COUCHSWIPE_CODESIGN_IDENTITY=$CERT_SHA1 COUCHSWIPE_CODESIGN_KEYCHAIN=\"$KEYCHAIN_PATH\" ./install.sh"
