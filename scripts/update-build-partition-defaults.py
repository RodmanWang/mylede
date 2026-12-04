#!/usr/bin/env python3
"""Persist the last successfully published firmware partition layout."""
import json
import re
import sys
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit(
            "usage: update-build-partition-defaults.py MANIFEST STATE_JSON WORKFLOW_YML"
        )

    manifest_path, state_path, workflow_path = map(Path, sys.argv[1:])
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    layout = manifest.get("partition_layout") or {}
    upstream = layout.get("upstream_defaults_mib") or {}
    fields = {
        "kernel_partsize_mib": layout.get("kernel_partsize_mib"),
        "rootfs_partsize_mib": layout.get("rootfs_partsize_mib"),
        "upstream_kernel": upstream.get("kernel_partsize"),
        "upstream_rootfs": upstream.get("rootfs_partsize"),
    }
    for name, value in fields.items():
        if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
            raise SystemExit(
                f"Manifest partition field is invalid; refusing to update defaults: "
                f"{name}={value!r}"
            )
    if manifest.get("schema_version") != 2:
        raise SystemExit("Only signed Manifest schema v2 can update persistent defaults")
    if layout.get("uses_boot_part") is not True:
        raise SystemExit("Manifest does not declare x86 boot-part; refusing to update defaults")

    lan = manifest.get("lan_address")
    if lan is None:
        # Keep previously published schema-v2 manifests usable. New builds
        # always include lan_address from the pinned upstream source.
        lan_ip = upstream_lan_ip = "192.168.1.1"
    elif isinstance(lan, dict):
        lan_ip = lan.get("address")
        upstream_lan_ip = lan.get("upstream_default")
    else:
        raise SystemExit("Manifest LAN address metadata is malformed")
    try:
        import ipaddress
        parsed_lan = ipaddress.IPv4Address(lan_ip)
        parsed_upstream = ipaddress.IPv4Address(upstream_lan_ip)
    except (ipaddress.AddressValueError, TypeError) as exc:
        raise SystemExit(f"Manifest LAN address is invalid: {exc}") from exc
    private = tuple(ipaddress.ip_network(item) for item in (
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"
    ))
    if not any(parsed_lan in network for network in private):
        raise SystemExit("Manifest LAN address is not RFC1918 private IPv4")
    if not any(parsed_upstream in network for network in private):
        raise SystemExit("Manifest upstream LAN default is not RFC1918 private IPv4")
    if parsed_lan.packed[-1] in (0, 255):
        raise SystemExit("Manifest LAN address cannot use .0 or .255 host address")

    state = {
        "schema_version": 1,
        "kernel_partsize_mib": fields["kernel_partsize_mib"],
        "rootfs_partsize_mib": fields["rootfs_partsize_mib"],
        "upstream_defaults_mib": {
            "kernel_partsize": fields["upstream_kernel"],
            "rootfs_partsize": fields["upstream_rootfs"],
        },
        "manifest_tag": manifest.get("tag"),
        "manifest_version": manifest.get("version"),
        "manifest_schema_version": manifest.get("schema_version"),
    }
    state_path.write_text(
        json.dumps(state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    lan_state_path = state_path.with_name("last-successful-lan-address.json")
    lan_state = {
        "schema_version": 1,
        "lan_ip": str(parsed_lan),
        "upstream_default": str(parsed_upstream),
        "manifest_tag": manifest.get("tag"),
        "manifest_version": manifest.get("version"),
        "manifest_schema_version": manifest.get("schema_version"),
    }
    lan_state_path.write_text(
        json.dumps(lan_state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    workflow = workflow_path.read_text(encoding="utf-8")
    field_updates = [
        (
            re.compile(
                r"(^      kernel_partsize:\n"
                r"        description: )[^\n]*"
                r"(\n        type: string\n"
                r"        required: false\n"
                r"        default: ')[^']+(')",
                re.MULTILINE,
            ),
            (
                f"内核分区大小（MiB）；上游源码默认为 "
                f"{fields['upstream_kernel']} MiB（上次成功 Manifest 记录）",
                str(fields["kernel_partsize_mib"]),
            ),
        ),
        (
            re.compile(
                r"(^      rootfs_partsize:\n"
                r"        description: )[^\n]*"
                r"(\n        type: string\n"
                r"        required: false\n"
                r"        default: ')[^']+(')",
                re.MULTILINE,
            ),
            (
                f"根文件系统分区大小（MiB）；上游源码默认为 "
                f"{fields['upstream_rootfs']} MiB（上次成功 Manifest 记录）",
                str(fields["rootfs_partsize_mib"]),
            ),
        ),
    ]
    lan_field_pattern = re.compile(
        r"(^      lan_ip:\n"
        r"        description: )[^\n]*"
        r"(\n        type: string\n"
        r"        required: false\n"
        r"        default: ')[^']+(')",
        re.MULTILINE,
    )
    if lan_field_pattern.search(workflow):
        field_updates.append((
            lan_field_pattern,
            (
                "自定义 LAN 地址（仅 RFC1918 私有 IPv4 有效；上游源码默认为 "
                + str(parsed_upstream)
                + "；上次成功 Manifest 记录）",
                str(parsed_lan),
            ),
        ))
    for pattern, (description, default_value) in field_updates:
        def replace_field(match: re.Match[str]) -> str:
            return (
                match.group(1)
                + description
                + match.group(2)
                + default_value
                + match.group(3)
            )

        workflow, count = pattern.subn(replace_field, workflow, count=1)
        if count != 1:
            raise SystemExit(
                f"Could not uniquely update workflow_dispatch field: {pattern.pattern}"
            )
    workflow_path.write_text(workflow, encoding="utf-8")

    print(
        "Persisted next build defaults: kernel={} MiB, rootfs={} MiB".format(
            fields["kernel_partsize_mib"], fields["rootfs_partsize_mib"]
        )
    )
    print(
        "Updated Actions form upstream hints: kernel={} MiB, rootfs={} MiB".format(
            fields["upstream_kernel"], fields["upstream_rootfs"]
        )
    )


if __name__ == "__main__":
    main()
