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

    def update_dispatch_default(text: str, input_name: str, value: str) -> str:
        # Locate exactly one workflow_dispatch input block and replace only its
        # default line. GitHub renders these static YAML defaults in the Run form;
        # runtime resolution remains the fallback for scheduled/blank inputs.
        header = re.compile(
            rf"^([ \t]*){re.escape(input_name)}:[ \t]*(?:#.*)?(?:\r?\n)?$",
            re.MULTILINE,
        )
        matches = list(header.finditer(text))
        if len(matches) != 1:
            raise SystemExit(
                f"Could not uniquely locate workflow_dispatch input: {input_name}"
            )
        match = matches[0]
        indent = len(match.group(1))
        next_sibling = re.compile(
            rf"^[ \t]{{{indent}}}[A-Za-z0-9_-]+:[ \t]*(?:#.*)?(?:\r?\n)?$",
            re.MULTILINE,
        )
        following = next_sibling.search(text, match.end())
        block_end = following.start() if following else len(text)
        block = text[match.start():block_end]
        defaults = list(re.finditer(
            r"^([ \t]*default:[ \t]*)(.*?)(\r?\n)?$",
            block,
            re.MULTILINE,
        ))
        if len(defaults) != 1:
            raise SystemExit(
                f"Expected exactly one default in workflow_dispatch input: {input_name}"
            )
        default = defaults[0]
        newline = default.group(3) or ""
        replacement = default.group(1) + "'" + value + "'" + newline
        block = block[:default.start()] + replacement + block[default.end():]
        return text[:match.start()] + block + text[block_end:]

    dispatch_defaults = {
        "kernel_partsize": str(fields["kernel_partsize_mib"]),
        "rootfs_partsize": str(fields["rootfs_partsize_mib"]),
        "lan_ip": str(parsed_lan),
    }
    for input_name, value in dispatch_defaults.items():
        workflow = update_dispatch_default(workflow, input_name, value)

    def update_dispatch_description(text: str, input_name: str, value: str, unit: str = "") -> str:
        # Keep the fallback explanation visible, but also show the latest
        # successful value directly in the Run workflow form's help text.
        header = re.compile(
            rf"^([ \t]*){re.escape(input_name)}:[ \t]*(?:#.*)?(?:\r?\n)?$",
            re.MULTILINE,
        )
        matches = list(header.finditer(text))
        if len(matches) != 1:
            raise SystemExit(
                f"Could not uniquely locate workflow_dispatch input: {input_name}"
            )
        match = matches[0]
        indent = len(match.group(1))
        next_sibling = re.compile(
            rf"^[ \t]{{{indent}}}[A-Za-z0-9_-]+:[ \t]*(?:#.*)?(?:\r?\n)?$",
            re.MULTILINE,
        )
        following = next_sibling.search(text, match.end())
        block_end = following.start() if following else len(text)
        block = text[match.start():block_end]
        descriptions = list(re.finditer(
            r"^([ \t]*description:[ \t]*)(.*?)(\r?\n)?$",
            block,
            re.MULTILINE,
        ))
        if len(descriptions) != 1:
            raise SystemExit(
                f"Expected exactly one description in workflow_dispatch input: {input_name}"
            )
        description = descriptions[0]
        body = re.sub(r"；上次成功构建值：[^；]*", "", description.group(2))
        label = f"上次成功构建值：{value}{unit}"
        body = body.replace("；留空时", f"；{label}；留空时", 1)
        if body == description.group(2):
            raise SystemExit(
                f"Could not insert successful value into workflow_dispatch description: {input_name}"
            )
        newline = description.group(3) or ""
        replacement = description.group(1) + body + newline
        block = block[:description.start()] + replacement + block[description.end():]
        return text[:match.start()] + block + text[block_end:]

    for input_name, value, unit in (
        ("kernel_partsize", dispatch_defaults["kernel_partsize"], " MiB"),
        ("rootfs_partsize", dispatch_defaults["rootfs_partsize"], " MiB"),
        ("lan_ip", dispatch_defaults["lan_ip"], ""),
    ):
        workflow = update_dispatch_description(workflow, input_name, value, unit)
    workflow_path.write_text(workflow, encoding="utf-8")

    print(
        "Persisted next build defaults: kernel={} MiB, rootfs={} MiB".format(
            fields["kernel_partsize_mib"], fields["rootfs_partsize_mib"]
        )
    )
    print(
        "Updated workflow_dispatch form defaults: kernel={} MiB, rootfs={} MiB, LAN={}".format(
            fields["kernel_partsize_mib"], fields["rootfs_partsize_mib"], parsed_lan
        )
    )
    print(
        "Persisted upstream fallback metadata: kernel={} MiB, rootfs={} MiB".format(
            fields["upstream_kernel"], fields["upstream_rootfs"]
        )
    )


if __name__ == "__main__":
    main()
