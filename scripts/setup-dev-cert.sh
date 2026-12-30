#!/usr/bin/env bash
set -euo pipefail

# Creates a persistent self-signed Code Signing certificate in the user's Login Keychain.
# Using a stable local certificate prevents macOS TCC from invalidating Screen Recording,
# Microphone, and Speech Recognition permissions whenever Local AI.app is rebuilt.

CERT_NAME="${CERT_NAME:-Local AI Dev Signer}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
  echo "Persistent code-signing identity already exists: ${CERT_NAME}"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cfg" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = dn
prompt             = no
x509_extensions    = codesign_ext

[ dn ]
CN = ${CERT_NAME}
O  = Local AI

[ codesign_ext ]
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cfg" >/dev/null 2>&1

openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -passout pass:localai-dev-temp \
  -legacy >/dev/null 2>&1 || \
openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -passout pass:localai-dev-temp >/dev/null 2>&1

security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P localai-dev-temp \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null

# Mark trusted for code signing in the user trust domain
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem" || true

echo "Created persistent local code-signing identity: ${CERT_NAME}"
security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "${CERT_NAME}" || true
