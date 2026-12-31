#!/usr/bin/env python3
import json
import re
import sys
from pathlib import Path

if len(sys.argv) != 5:
    raise SystemExit("usage: capture-private-build-defaults.py Config-images.in config_generate x86-Makefile output.json")
config_path, lan_path, x86_makefile, output_path = map(Path, sys.argv[1:])
lines = config_path.read_text(encoding="utf-8").splitlines()

def upstream_default(symbol):
    starts = [
        index for index, line in enumerate(lines)
        if re.fullmatch(r"\s*config\s+" + re.escape(symbol) + r"\s*", line)
    ]
    if len(starts) != 1:
        raise SystemExit(f"{symbol}: expected exactly one Kconfig definition, found {len(starts)}")
    start = starts[0] + 1
    end = next(
        (index for index in range(start, len(lines))
         if re.match(r"\s*(?:config|menuconfig)\s+", lines[index])),
        len(lines),
    )
    values = []
    for line in lines[start:end]:
        match = re.fullmatch(
            r"default\s+([0-9]+)(?:\s+if\s+(.*))?",
            line.split("#", 1)[0].strip(),
        )
        if match:
            values.append((int(match.group(1)), match.group(2)))
    selected = next(
        (value for value, condition in values
         if condition and "TARGET_x86" in condition.split()),
        None,
    )
    if selected is None:
        selected = next((value for value, condition in values if condition is None), None)
    if selected is None or selected <= 0:
        raise SystemExit(f"Cannot resolve upstream default for {symbol}")
    return selected

lan_prefix = 'lan) ipad=' + chr(36) + '{ipaddr:-"'
lan_lines = [
    line.strip() for line in lan_path.read_text(encoding="utf-8").splitlines()
    if line.strip().startswith(lan_prefix)
]
if len(lan_lines) != 1:
    raise SystemExit(f"Expected exactly one upstream LAN default, found {len(lan_lines)}")
match = re.fullmatch(r'lan\) ipad=\$\{ipaddr:-"([^"]+)"\} ;;', lan_lines[0])
if not match:
    raise SystemExit(f"Cannot parse upstream LAN default: {lan_lines[0]!r}")

x86_text = x86_makefile.read_text(encoding="utf-8")
kernel_matches = re.findall(r"(?m)^\\s*KERNEL_PATCHVER\\s*:?=\\s*([0-9]+(?:\\.[0-9]+)+)\\s*(?:#.*)?$", x86_text)
if len(kernel_matches) != 1:
    raise SystemExit(f"Expected exactly one KERNEL_PATCHVER in {x86_makefile}, found {len(kernel_matches)}")

data = {
    "kernel_version": kernel_matches[0],
    "kernel_partsize_mib": upstream_default("TARGET_KERNEL_PARTSIZE"),
    "rootfs_partsize_mib": upstream_default("TARGET_ROOTFS_PARTSIZE"),
    "lan_ip": match.group(1),
}
output = Path(output_path)
output.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print("Captured original LEDE defaults:", json.dumps(data, ensure_ascii=False))
