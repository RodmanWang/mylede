#!/bin/sh
set -eu
umask 077

[ "$#" -eq 3 ] || exit 2
BODY="$1"
MANIFEST_OUT="$2"
SIGNATURE_OUT="$3"
[ -r "$BODY" ] || exit 1

TMP="$(mktemp -d "${TMPDIR:-/tmp}/myupdate-release-meta.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

awk -v manifest="$TMP/manifest.b64" -v signature="$TMP/signature.b64" '
BEGIN { inside=0; seen=0; closed=0; manifest_count=0; signature_count=0; invalid=0 }
$0 == "<!-- MYLEDE_OTA_METADATA_V1" {
    if (seen || inside) { invalid=1; next }
    seen=1
    inside=1
    next
}
inside && $0 == "-->" {
    inside=0
    closed=1
    next
}
inside {
    if (index($0, "manifest.json.base64:") == 1) {
        manifest_count++
        sub(/^manifest\.json\.base64:/, "")
        print > manifest
    } else if (index($0, "manifest.minisig.base64:") == 1) {
        signature_count++
        sub(/^manifest\.minisig\.base64:/, "")
        print > signature
    } else if ($0 !~ /^[[:space:]]*$/) {
        invalid=1
    }
}
END {
    if (!seen || inside || !closed || invalid ||
        manifest_count != 1 || signature_count != 1) exit 1
}
' "$BODY" || exit 1

for payload in "$TMP/manifest.b64" "$TMP/signature.b64"; do
    [ -s "$payload" ] || exit 1
    if grep -q '[^A-Za-z0-9+/=]' "$payload"; then exit 1; fi
done

base64 -d < "$TMP/manifest.b64" > "$TMP/manifest.json" || exit 1
base64 -d < "$TMP/signature.b64" > "$TMP/manifest.minisig" || exit 1
[ -s "$TMP/manifest.json" ] && [ -s "$TMP/manifest.minisig" ] || exit 1

mkdir -p "$(dirname "$MANIFEST_OUT")" "$(dirname "$SIGNATURE_OUT")"
mv "$TMP/manifest.json" "$MANIFEST_OUT"
mv "$TMP/manifest.minisig" "$SIGNATURE_OUT"
chmod 600 "$MANIFEST_OUT" "$SIGNATURE_OUT"
