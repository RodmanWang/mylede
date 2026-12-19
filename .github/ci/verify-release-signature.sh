#!/usr/bin/env bash
# Verify a release manifest with the pinned MyLEDE production Minisign public key.
set -Eeuo pipefail

if [[ "$#" -ne 3 ]]; then
  echo "Usage: $0 <minisign-binary> <manifest.json> <manifest.minisig>" >&2
  exit 2
fi

MINISIGN_BIN="$1"
MANIFEST="$2"
SIGNATURE="$3"
PUBLIC_KEY="${MINISIGN_PUBLIC_KEY_FILE:-${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/../.." && pwd)}/build-config/minisign.pub}"

fail() {
  echo "::error::$*" >&2
  exit 1
}

[[ -x "$MINISIGN_BIN" ]] || fail "Minisign executable is missing: $MINISIGN_BIN"
[[ -s "$PUBLIC_KEY" ]] || fail "Production Minisign public key is missing: $PUBLIC_KEY"
[[ -s "$MANIFEST" ]] || fail "Manifest is missing or empty: $MANIFEST"
[[ -s "$SIGNATURE" ]] || fail "Manifest signature is missing or empty: $SIGNATURE"

"$MINISIGN_BIN" -Vm "$MANIFEST" -x "$SIGNATURE" -p "$PUBLIC_KEY" -q \
  || fail "Production Minisign signature verification failed: $MANIFEST"

# Negative control: a one-byte content change must invalidate the same signature.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
cp "$MANIFEST" "$TMP_DIR/manifest.tampered.json"
printf '\n' >> "$TMP_DIR/manifest.tampered.json"
if "$MINISIGN_BIN" -Vm "$TMP_DIR/manifest.tampered.json" -x "$SIGNATURE" -p "$PUBLIC_KEY" -q >/dev/null 2>&1; then
  fail "Tampered manifest was accepted by the production public key."
fi

echo "Production Minisign signature verified; tamper-negative test rejected the modified manifest."
