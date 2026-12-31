#!/usr/bin/env python3
"""Resolve firmware kernel version: manual > last successful Manifest > LEDE default."""
import json, re, sys
from pathlib import Path

VERSION = re.compile(r"[0-9]+(?:\.[0-9]+)+")

def main():
    if len(sys.argv) not in (4, 5):
        raise SystemExit("usage: resolve-kernel-version.py STATE_JSON X86_DIR REQUESTED_VERSION [LAST_MANIFEST_JSON]")
    state_path, x86_dir, requested = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].strip()
    manifest_path = Path(sys.argv[4]) if len(sys.argv) == 5 else None
    makefile = x86_dir / "Makefile"
    source = makefile.read_text(encoding="utf-8")
    matches = re.findall(r"(?m)^\s*KERNEL_PATCHVER\s*:?=\s*([0-9]+(?:\.[0-9]+)+)\s*(?:#.*)?$", source)
    if len(matches) != 1:
        raise SystemExit(f"Expected exactly one KERNEL_PATCHVER in {makefile}, found {len(matches)}")
    upstream = matches[0]
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        state = {}
    history = state.get("kernel_version", "")
    if manifest_path and manifest_path.is_file():
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise SystemExit(f"Cannot read last successful Manifest: {exc}") from exc
        manifest_version = manifest.get("kernel_version", "")
        if manifest_version:
            history = manifest_version
    if requested:
        selected, origin = requested, "manual input"
    elif isinstance(history, str) and history:
        selected, origin = history, "last successful Manifest"
    else:
        selected, origin = upstream, "LEDE KERNEL_PATCHVER"
    if not VERSION.fullmatch(selected):
        raise SystemExit(f"Invalid kernel version from {origin}: {selected!r}")
    if not (x86_dir / f"config-{selected}").is_file():
        raise SystemExit(f"Kernel {selected} is not supported by this LEDE x86 source (missing config-{selected})")
    print(f"kernel_version={selected}")
    print(f"kernel_version_source={origin}")
    print(f"upstream_kernel_version={upstream}")
    print(f"Resolved firmware Linux kernel: {selected} (source: {origin}; upstream default: {upstream})", file=sys.stderr)

if __name__ == "__main__":
    main()
