#!/usr/bin/env python3
"""Verify OpenWrt-cached Git source archives against their locked upstream commits.

The custom package recipes are copied into the workspace, so they are not
independent Git worktrees. OpenWrt downloads their upstream Git revisions as
tar archives; verify those cached archives by comparing their file trees with
GitHub's archive for the exact commit in source-revisions.tsv.
"""
from __future__ import annotations

import hashlib
import json
import re
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path, PurePosixPath
from urllib.parse import urlparse


PLUGIN_SPECS = {
    "plugin:smartdns": ("smartdns-", 7),
    "plugin:smartdns_webui": ("smartdns-webui-", 7),
    "plugin:luci_app_smartdns": ("luci-app-smartdns-", 7),
}
ARCHIVE_SUFFIXES = (".tar.gz", ".tgz", ".tar.xz", ".tar.bz2", ".tar")


def parse_lock(path: Path) -> dict[str, tuple[str, str]]:
    locked = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        fields = line.split("\t")
        if len(fields) != 4:
            raise ValueError("invalid source lock row")
        name, url, _ref, commit = fields
        if name in PLUGIN_SPECS:
            if not re.fullmatch(r"[0-9a-f]{40}", commit):
                raise ValueError("invalid plugin commit in source lock")
            locked[name] = (url, commit)
    if set(locked) != set(PLUGIN_SPECS):
        raise ValueError("source lock does not contain all three plugin entries")
    return locked


def find_cached_archive(download_dir: Path, prefix: str, commit: str) -> Path | None:
    if not download_dir.is_dir():
        return None
    candidates = [
        item for item in download_dir.iterdir()
        if item.is_file()
        and item.name.startswith(prefix)
        and commit[:7] in item.name
        and item.name.endswith(ARCHIVE_SUFFIXES)
    ]
    return candidates[0] if len(candidates) == 1 else None


def archive_tree(path: Path) -> dict[str, tuple]:
    """Return a path/content/mode map, ignoring the archive's single root folder."""
    entries = []
    with tarfile.open(path, mode="r:*") as archive:
        for member in archive.getmembers():
            name = member.name.rstrip("/")
            if not name or member.isdir():
                continue
            pure = PurePosixPath(name)
            if pure.is_absolute() or ".." in pure.parts:
                raise ValueError("unsafe path in source archive")
            if member.isfile():
                stream = archive.extractfile(member)
                if stream is None:
                    raise ValueError("unreadable file in source archive")
                digest = hashlib.sha256(stream.read()).hexdigest()
                entries.append((pure.as_posix(), ("file", digest, bool(member.mode & 0o111))))
            elif member.issym():
                entries.append((pure.as_posix(), ("symlink", member.linkname)))
            else:
                raise ValueError("unsupported entry in source archive")

    if not entries:
        raise ValueError("empty source archive")

    first_parts = {PurePosixPath(name).parts[0] for name, _ in entries}
    has_single_root = (
        len(first_parts) == 1
        and all(len(PurePosixPath(name).parts) > 1 for name, _ in entries)
    )
    result = {}
    root = next(iter(first_parts)) if has_single_root else None
    for name, value in entries:
        pure = PurePosixPath(name)
        normalized = PurePosixPath(*pure.parts[1:]).as_posix() if root else pure.as_posix()
        if normalized in result:
            raise ValueError("duplicate path in source archive")
        result[normalized] = value
    return result


def github_archive_url(repository_url: str, commit: str) -> str:
    parsed = urlparse(repository_url)
    if parsed.scheme != "https" or parsed.netloc.lower() != "github.com":
        raise ValueError("plugin source is not a supported GitHub repository")
    repository = parsed.path.strip("/").removesuffix(".git")
    if not re.fullmatch(r"[^/]+/[^/]+", repository):
        raise ValueError("invalid GitHub repository path")
    return f"https://github.com/{repository}/archive/{commit}.tar.gz"


def verify_one(name: str, url: str, commit: str, download_dir: Path) -> dict:
    prefix, _short_length = PLUGIN_SPECS[name]
    cached = find_cached_archive(download_dir, prefix, commit)
    if cached is None:
        return {"verified": False, "method": "none", "reason": "locked source archive not found or ambiguous"}

    try:
        with tempfile.TemporaryDirectory(prefix="mylede-plugin-source-") as temp:
            upstream_archive = Path(temp) / "upstream.tar.gz"
            request = urllib.request.Request(
                github_archive_url(url, commit),
                headers={"User-Agent": "MyLEDE-source-verifier/1.0"},
            )
            with urllib.request.urlopen(request, timeout=90) as response, upstream_archive.open("wb") as output:
                while True:
                    chunk = response.read(1024 * 1024)
                    if not chunk:
                        break
                    output.write(chunk)
            if upstream_archive.stat().st_size == 0:
                raise ValueError("empty upstream archive")
            cached_tree = archive_tree(cached)
            upstream_tree = archive_tree(upstream_archive)
            if cached_tree != upstream_tree:
                return {"verified": False, "method": "archive-content", "reason": "cached source differs from locked upstream commit"}
        return {"verified": True, "method": "archive-content", "reason": "cached source matches locked upstream commit"}
    except Exception:
        # Do not expose runner paths, archive names, or downloaded source details.
        return {"verified": False, "method": "archive-content", "reason": "archive comparison could not be completed"}


def main() -> int:
    if len(sys.argv) != 4:
        raise SystemExit("usage: verify-plugin-source-archives.py SOURCE_LOCK DL_DIR OUTPUT_JSON")
    lock_path, download_dir, output_path = map(Path, sys.argv[1:])
    locked = parse_lock(lock_path)
    results = {
        name: verify_one(name, url, commit, download_dir)
        for name, (url, commit) in locked.items()
    }
    output_path.write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    verified = sum(result["verified"] for result in results.values())
    print(f"Plugin source archive verification: {verified}/{len(results)} verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
