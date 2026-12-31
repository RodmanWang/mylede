#!/usr/bin/env python3
"""Validate x86 partition defaults in the pinned LEDE Kconfig source."""
from pathlib import Path
import re
import sys


def find_x86_default(text: str, symbol: str) -> int:
    lines = text.splitlines()
    header = re.compile(r"[ \\t]*config[ \\t]+" + re.escape(symbol) + r"[ \\t]*")
    starts = [i for i, line in enumerate(lines) if header.fullmatch(line)]
    if len(starts) != 1:
        raise ValueError(f"{symbol}: expected exactly one Kconfig definition, found {len(starts)}")

    start = starts[0] + 1
    end = next(
        (i for i in range(start, len(lines))
         if re.match(r"[ \\t]*(?:config|menuconfig)[ \\t]+", lines[i])),
        len(lines),
    )
    defaults = []
    for line in lines[start:end]:
        active = line.split("#", 1)[0].strip()
        match = re.fullmatch(r"default[ \\t]+([0-9]+)(?:[ \\t]+if[ \\t]+(.*))?", active)
        if match:
            defaults.append((int(match.group(1)), match.group(2)))

    x86_defaults = [
        value for value, condition in defaults
        if condition and "TARGET_x86" in condition.split()
    ]
    if len(x86_defaults) == 1:
        return x86_defaults[0]
    if len(x86_defaults) > 1:
        raise ValueError(f"{symbol}: multiple TARGET_x86 defaults found: {x86_defaults}")

    unconditional = [value for value, condition in defaults if condition is None]
    if len(unconditional) == 1:
        return unconditional[0]
    raise ValueError(f"{symbol}: cannot uniquely resolve x86 or unconditional default: {defaults}")


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("usage: verify_x86_partition_defaults.py CONFIG_IMAGES KERNEL_MIB ROOTFS_MIB")
    path = Path(sys.argv[1])
    text = path.read_text(encoding="utf-8")
    for symbol, expected_text in (
        ("TARGET_KERNEL_PARTSIZE", sys.argv[2]),
        ("TARGET_ROOTFS_PARTSIZE", sys.argv[3]),
    ):
        actual = find_x86_default(text, symbol)
        expected = int(expected_text)
        if actual != expected:
            raise SystemExit(f"{symbol} x86 source default mismatch: {actual} != {expected}")
    print(f"x86 Kconfig source defaults verified: Kernel={sys.argv[2]} MiB, Rootfs={sys.argv[3]} MiB")


if __name__ == "__main__":
    main()
