#!/bin/bash
# Creates a self-signed code-signing certificate ("VoxType Dev Signing") in
# the login keychain, once. A STABLE signing identity is what makes macOS
# TCC grants (Accessibility, Microphone) and Keychain items survive
# rebuilds — ad-hoc signing (--sign -) changes identity every build and
# silently invalidates them.
set -euo pipefail

IDENTITY="VoxType Dev Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$IDENTITY"; then
    echo "Signing identity '$IDENTITY' already exists — nothing to do."
    exit 0
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "Generating self-signed code-signing certificate '$IDENTITY'..."
cat > "$WORKDIR/ext.cnf" <<'EOF'
[ req ]
distinguished_name = dn
[ dn ]
[ codesign_ext ]
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
basicConstraints = critical,CA:false
EOF

openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
    -keyout "$WORKDIR/key.pem" -out "$WORKDIR/cert.pem" \
    -subj "/CN=$IDENTITY" \
    -config "$WORKDIR/ext.cnf" -extensions codesign_ext

openssl pkcs12 -export -legacy \
    -inkey "$WORKDIR/key.pem" -in "$WORKDIR/cert.pem" \
    -name "$IDENTITY" -out "$WORKDIR/identity.p12" -passout pass:voxtype \
    2>/dev/null || \
openssl pkcs12 -export \
    -inkey "$WORKDIR/key.pem" -in "$WORKDIR/cert.pem" \
    -name "$IDENTITY" -out "$WORKDIR/identity.p12" -passout pass:voxtype

echo "Importing into login keychain (you may see a password prompt)..."
# -A: allow any app (i.e. codesign) to use the key without a per-build
# GUI approval dialog. Personal machine, personal cert.
security import "$WORKDIR/identity.p12" -k "$KEYCHAIN" -P voxtype -A

echo "Trusting the certificate for code signing (this may prompt for your login password)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$WORKDIR/cert.pem"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "$IDENTITY"; then
    echo "Done. '$IDENTITY' is ready; 'make install' will use it automatically."
else
    echo "Import finished but the identity is not yet valid for code signing." >&2
    echo "Open Keychain Access → login → My Certificates → '$IDENTITY' →" >&2
    echo "Trust → Code Signing → Always Trust, then re-run this script." >&2
    exit 1
fi
