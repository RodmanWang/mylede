#!/usr/bin/env bash
set -Eeuo pipefail

TOPDIR="${1:-/home/ubuntu/lede}"
OUTPUT="${2:-/home/ubuntu/source-revisions.tsv}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

command -v git >/dev/null 2>&1 || { echo "错误：缺少 git。" >&2; exit 127; }
command -v python3 >/dev/null 2>&1 || { echo "错误：缺少 python3。" >&2; exit 127; }
command -v curl >/dev/null 2>&1 || { echo "错误：缺少 curl。" >&2; exit 127; }
command -v sha256sum >/dev/null 2>&1 || { echo "错误：缺少 sha256sum。" >&2; exit 127; }
[[ -d "$TOPDIR/.git" ]] || { echo "错误：LEDE 源码目录不是 Git 工作树：$TOPDIR" >&2; exit 1; }

python3 - "$TOPDIR" "$REPO_ROOT" "$OUTPUT" <<'PY'
import re
import subprocess
import sys
import tempfile
from pathlib import Path

topdir, repo_root, output = map(Path, sys.argv[1:])
def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()

def make_value(path, variable):
    text = path.read_text(encoding="utf-8")
    pattern = re.compile(
        rf"^[ \t]*{re.escape(variable)}[ \t]*(?:\+|:|\?)?=[ \t]*([^ \t\r\n#]+)",
        re.MULTILINE,
    )
    values = pattern.findall(text)
    if len(values) != 1:
        raise SystemExit(f"{path}: expected exactly one {variable} assignment, found {len(values)}")
    return values[0]

def github_repo_url(url, label):
    match = re.fullmatch(r"https://github\.com/([^/]+/[^/]+?)(?:\.git)?(?:/(?:archive/.*|releases/download/[^/]+))?/?", url)
    if not match:
        raise SystemExit(f"{label}: unsupported GitHub repository URL: {url}")
    return f"https://github.com/{match.group(1)}.git"

def resolve(url, ref, label):
    result = subprocess.check_output(["git", "ls-remote", url, ref], text=True)
    for line in result.splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[1] == ref and re.fullmatch(r"[0-9a-f]{40}", fields[0]):
            return fields[0]
    raise SystemExit(f"无法解析 {label}：{url} {ref}")

rows = []

# Capture every configured feed at its actual remote branch HEAD.
feeds_file = topdir / "feeds.conf.default"
if feeds_file.is_file():
    feed_lines = feeds_file.read_text(encoding="utf-8").splitlines()
else:
    # Lightweight local fixtures and legacy callers may not have run feeds update.
    # Resolve the managed OpenClash feed declaration from the MyLEDE script.
    feeds_script = repo_root / "scripts/03-update-feeds.sh"
    script_text = feeds_script.read_text(encoding="utf-8") if feeds_script.is_file() else ""
    match = re.search(r"^OPENCLASH_FEED=['\\\"]([^'\\\"]+)['\\\"]", script_text, re.MULTILINE)
    feed_lines = [match.group(1)] if match else []

for raw_line in feed_lines:
    line = raw_line.strip()
    if not line or line.startswith("#"):
        continue
    fields = line.split()
    if len(fields) < 3 or not fields[0].startswith("src-git"):
        continue
    feed_name, source = fields[1], fields[2]
    if ";" in source:
        feed_url, feed_branch = source.rsplit(";", 1)
        feed_ref = f"refs/heads/{feed_branch}"
    else:
        feed_url, feed_ref = source, "HEAD"
    feed_dir = topdir / "feeds" / feed_name
    if (feed_dir / ".git").exists():
        actual_url = git("-C", str(feed_dir), "remote", "get-url", "origin")
        actual_commit = git("-C", str(feed_dir), "rev-parse", "HEAD")
        if not re.fullmatch(r"[0-9a-f]{40}", actual_commit):
            raise SystemExit(f"feed 工作树提交 SHA 无效：{feed_name} {actual_commit!r}")
    else:
        # Before feeds are checked out, resolve the configured ref without
        # pretending a local feed checkout exists.
        actual_url = feed_url
        actual_commit = resolve(feed_url, feed_ref, f"feed:{feed_name}")
    rows.append((f"feed:{feed_name}", actual_url, feed_ref, actual_commit))

for name, path, variable in (
    ("plugin:smartdns", repo_root / "smartdns/Makefile", "PKG_SOURCE_URL"),
    ("plugin:smartdns_webui", repo_root / "smartdns/Makefile", "SMARTDNS_WEBUI_SOURCE_URL"),
    ("plugin:luci_app_smartdns", repo_root / "luci-app-smartdns/Makefile", "PKG_SOURCE_URL"),
):
    url = github_repo_url(make_value(path, variable), name)
    commit = resolve(url, "HEAD", name)
    rows.append((name, url, "HEAD", commit))

lede_url = git("remote", "get-url", "origin", cwd=topdir)
lede_commit = git("rev-parse", "HEAD", cwd=topdir)
branch = git("branch", "--show-current", cwd=topdir)
lede_ref = f"refs/heads/{branch}" if branch else "HEAD"
rows.append(("LEDE", lede_url, lede_ref, lede_commit))

# Match the online preflight: choose the highest plain numeric stable Git tag,
# then hash the exact Git tag source archive consumed by minisign/Makefile.
minisign_source = make_value(repo_root / "minisign/Makefile", "PKG_SOURCE_URL")
minisign_repo = github_repo_url(minisign_source, "minisign")
tag_output = subprocess.check_output(
    ["git", "ls-remote", "--tags", "--refs", minisign_repo], text=True
)
candidates = []
for line in tag_output.splitlines():
    fields = line.split()
    if len(fields) != 2 or not fields[1].startswith("refs/tags/"):
        continue
    tag = fields[1][len("refs/tags/"):]
    if re.fullmatch(r"v?(0|[1-9][0-9]*)(?:\.(0|[1-9][0-9]*))+(?:\.(0|[1-9][0-9]*))*", tag):
        candidates.append((tuple(int(part) for part in tag.removeprefix("v").split(".")), tag))
if not candidates:
    raise SystemExit("No stable numeric Minisign version tags were found via Git.")
highest = max(numbers for numbers, _ in candidates)
latest_tags = sorted(tag for numbers, tag in candidates if numbers == highest)
if len(latest_tags) != 1:
    raise SystemExit(f"Ambiguous Minisign tags for latest version {highest}: {latest_tags!r}")
minisign_version = latest_tags[0]
archive_base_url = minisign_source.rstrip("/")
archive_url = f"{archive_base_url}/{minisign_version}.tar.gz"
with tempfile.TemporaryDirectory(prefix="mylede-minisign-") as temp_dir:
    archive_path = Path(temp_dir) / f"minisign-{minisign_version}.tar.gz"
    subprocess.check_call(["curl", "-fL", "--retry", "2", "--connect-timeout", "10", "--max-time", "180", "-o", str(archive_path), archive_url])
    minisign_sha256 = subprocess.check_output(["sha256sum", str(archive_path)], text=True).split()[0]
rows.append(("MINISIGN_RELEASE", minisign_repo.removesuffix(".git"), minisign_version, minisign_sha256))

output.parent.mkdir(parents=True, exist_ok=True)
temporary = output.with_suffix(output.suffix + ".tmp")
temporary.write_text("".join("\t".join(row) + "\n" for row in sorted(rows)), encoding="utf-8")
temporary.replace(output)
print(f"已生成本地源码锁定文件：{output}")
for name, url, ref, commit in rows:
    print(f"{name}: {commit} ({url}, {ref})")
PY
