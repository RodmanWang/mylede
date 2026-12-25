#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077

LOG_FILE="${1:?log file required}"
BUILD_PHASE="${2:-unknown}"
BUILD_STATUS="${3:-1}"
RUN_ID="${4:?run id required}"
RUN_ATTEMPT="${5:-1}"
PRIVATE_REPO="${6:?private repository required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"

[[ -s "$LOG_FILE" ]] || { echo "No private build log to publish."; exit 0; }

WORK_DIR="$(mktemp -d "$RUNNER_TEMP/private-build-diagnostics.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
SAFE_LOG="$WORK_DIR/private-build.log"
SUMMARY="$WORK_DIR/README.txt"

# Redact credential-like values and every credential-bearing environment
# variable before any diagnostic data is uploaded.
python3 - "$LOG_FILE" "$SAFE_LOG" <<'PY'
import os, re, sys
from pathlib import Path

source, destination = map(Path, sys.argv[1:3])
text = source.read_text(encoding="utf-8", errors="replace")

secret_values = []
for name, value in os.environ.items():
    if re.search(r"(TOKEN|SECRET|PASSWORD|PASSWD|PRIVATE.?KEY|API.?KEY|CREDENTIAL)", name, re.I) and value and len(value) >= 6:
        secret_values.append(value)
for value in sorted(set(secret_values), key=len, reverse=True):
    text = text.replace(value, "[REDACTED_ENV_SECRET]")

patterns = [
    (re.compile(r"(?im)(-----BEGIN [^-]*PRIVATE KEY-----).*?(-----END [^-]*PRIVATE KEY-----)"), r"\1[REDACTED_PRIVATE_KEY]\2"),
    (re.compile(r"(https?://)[^/@\s:]+:[^/@\s]+@"), r"\1[REDACTED]@"),
    (re.compile(r"(?i)((?:password|passwd|token|secret|authorization|private[_-]?key|api[_-]?key)\s*[:=]\s*)\S+"), r"\1[REDACTED]"),
    (re.compile(r"(?i)(Bearer\s+)\S+"), r"\1[REDACTED]"),
    (re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"), "[REDACTED_GITHUB_TOKEN]"),
]
for pattern, replacement in patterns:
    text = pattern.sub(replacement, text)
destination.write_text(text, encoding="utf-8")
PY
chmod 600 "$SAFE_LOG"

python3 - "$SAFE_LOG" "$SUMMARY" "$BUILD_PHASE" "$BUILD_STATUS" "$RUN_ID" "$RUN_ATTEMPT" <<'PY'
import sys
from pathlib import Path
log_path, summary_path = map(Path, sys.argv[1:3])
phase, status, run_id, attempt = sys.argv[3:]
lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
chunk_size = 2500
for offset in range(0, len(lines), chunk_size):
    number = offset // chunk_size + 1
    part = log_path.parent / f"private-build-log-part-{number:03d}.txt"
    part.write_text("\n".join(lines[offset:offset + chunk_size]) + "\n", encoding="utf-8")
    part.chmod(0o600)
summary_path.write_text(
    "Private firmware build diagnostics (credential-redacted)\n"
    f"Workflow run: {run_id}, attempt: {attempt}\n"
    f"Failed phase: {phase}\n"
    f"Exit code: {status}\n"
    f"Total log lines: {len(lines)}\n"
    f"Segment size: {chunk_size} lines per file\n"
    "Segments are ordered by their numeric suffix.\n",
    encoding="utf-8",
)
PY

TAG="mylede-diagnostics-${RUN_ID}-${RUN_ATTEMPT}"
mapfile -t PARTS < <(find "$WORK_DIR" -maxdepth 1 -type f -name 'private-build-log-part-*.txt' -print | sort)
(( ${#PARTS[@]} > 0 )) || { echo "No diagnostic segments were generated."; exit 1; }

if gh release view "$TAG" --repo "$PRIVATE_REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" "$SUMMARY" "${PARTS[@]}" --repo "$PRIVATE_REPO" --clobber >/dev/null
else
  gh release create "$TAG" "$SUMMARY" "${PARTS[@]}" \
    --repo "$PRIVATE_REPO" \
    --title "Private build diagnostics #${RUN_ID}" \
    --notes "Credential-redacted, segmented private firmware build log. This is a diagnostic-only prerelease; it contains no firmware image and is not marked latest." \
    --prerelease >/dev/null
fi

echo "Segmented private build diagnostics published to $PRIVATE_REPO as $TAG (${#PARTS[@]} log segments)."
