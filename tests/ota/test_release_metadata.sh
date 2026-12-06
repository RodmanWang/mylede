#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)"
grep -Fq '+coreutils-base64' "$ROOT/luci-app-myupdate/Makefile"
grep -Fq "'coreutils-base64_*.ipk'" "$ROOT/scripts/build-myupdate-package.sh"
EXTRACTOR="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/extract-release-metadata.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

printf '%s\n' '{"schema_version":2,"image":{"asset":"firmware.img.gz"}}' > "$TMP/manifest.json"
printf '%s\n' 'untrusted-test-signature-payload' > "$TMP/manifest.minisig"
MANIFEST_B64="$(base64 < "$TMP/manifest.json" | tr -d '\n')"
SIGNATURE_B64="$(base64 < "$TMP/manifest.minisig" | tr -d '\n')"

cat > "$TMP/release-body" <<EOF
Release notes visible to users.

<!-- MYLEDE_OTA_METADATA_V1
manifest.json.base64:$MANIFEST_B64
manifest.minisig.base64:$SIGNATURE_B64
-->
EOF

sh "$EXTRACTOR" "$TMP/release-body" "$TMP/extracted-manifest.json" "$TMP/extracted-manifest.minisig"
cmp "$TMP/manifest.json" "$TMP/extracted-manifest.json"
cmp "$TMP/manifest.minisig" "$TMP/extracted-manifest.minisig"

# Missing metadata and duplicate metadata must fail closed.
printf '%s\n' 'No OTA metadata here.' > "$TMP/invalid-body"
if sh "$EXTRACTOR" "$TMP/invalid-body" "$TMP/bad-manifest" "$TMP/bad-signature"; then
    echo "ERROR: extractor accepted a Release body without metadata" >&2
    exit 1
fi

cat >> "$TMP/release-body" <<EOF
<!-- MYLEDE_OTA_METADATA_V1
manifest.json.base64:$MANIFEST_B64
manifest.minisig.base64:$SIGNATURE_B64
-->
EOF
if sh "$EXTRACTOR" "$TMP/release-body" "$TMP/bad-manifest" "$TMP/bad-signature"; then
    echo "ERROR: extractor accepted duplicate metadata blocks" >&2
    exit 1
fi

echo "Release metadata extraction tests passed."
