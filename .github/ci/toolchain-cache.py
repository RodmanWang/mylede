#!/usr/bin/env python3
"""Create and validate a conservative LEDE host/toolchain cache fingerprint."""
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys

ROOT = Path(os.environ.get("TOPDIR", "/home/ubuntu/lede"))
STAGING = ROOT / "staging_dir"

def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()

def settings():
    values = output("make", "-s", "val.BOARD", "val.SUBTARGET",
                    "val.TOOLCHAIN_DIR_NAME", "val.TARGET_CROSS",
                    "val.tools_enabled", "val.TARGET_CFLAGS").splitlines()
    if len(values) != 6 or any(not value for value in values[:5]):
        raise RuntimeError(f"Unexpected LEDE toolchain settings: {values!r}")
    return values

def cache_key():
    board, subtarget, toolchain, cross, enabled, target_cflags = settings()
    paths = ["Makefile", "rules.mk", "config", "include", "scripts",
             "tools", "toolchain", "target/linux/generic",
             f"target/linux/{board}", f"target/linux/{board}/{subtarget}"]
    trees = output("git", "ls-tree", "HEAD", "--", *paths).splitlines()
    config = (ROOT / ".config").read_text(encoding="utf-8")
    host = [platform.system(), platform.machine(), os.getcwd(),
            Path("/etc/os-release").read_text(encoding="utf-8"),
            output("gcc", "-dumpfullversion"),
            output("getconf", "GNU_LIBC_VERSION")]
    source_lock = Path(os.environ.get("MYLEDE_SOURCE_LOCK", "/home/ubuntu/source-revisions.tsv"))
    if not source_lock.is_file():
        raise RuntimeError(f"MyLEDE source lock is missing: {source_lock}")
    mylede = [os.environ.get("GITHUB_SHA", "unknown"),
              hashlib.sha256(source_lock.read_bytes()).hexdigest()]
    payload = [3, host, settings(), trees, config, mylede]
    digest = hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
    key = f"mylede-toolchain-{board}-{subtarget}-{digest}"
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as stream:
        stream.write(f"key={key}\n")
        stream.write(f"toolchain={toolchain}\n")
        stream.write(f"cross={cross}\n")
        stream.write("enabled=" + re.sub(r"\s+", "", enabled) + "\n")
    print(f"工具链缓存指纹：{key}")
    print(f"缓存目录：staging_dir/host、staging_dir/{toolchain}")

def validate():
    board, subtarget, toolchain, cross, enabled, target_cflags = settings()
    enabled_key = re.sub(r"\s+", "", enabled)
    host = STAGING / "host"
    tool = STAGING / toolchain
    required = [host / "stamp" / (".tools_compile_" + enabled_key),
                tool / "stamp" / ".toolchain_compile",
                tool / "stamp" / ".gcc_final_installed",
                host / "bin" / "flock", host / "bin" / "cmake",
                tool / "bin" / (cross + "gcc")]
    missing = [str(path) for path in required if not path.is_file()]
    if missing:
        raise RuntimeError("cache is missing required build stamps/tools: " + ", ".join(missing))
    subprocess.run([str(host / "bin/cmake"), "--version"], check=True, timeout=15)
    source = b"#include <stdio.h>\nint main(void){return puts(\"cache-ok\") < 0;}\n"
    subprocess.run([str(tool / "bin" / (cross + "gcc")), "-x", "c", "-",
                    "-o", "/tmp/mylede-toolchain-cache-smoke"],
                   input=source, check=True, timeout=45,
                   env=dict(os.environ, STAGING_DIR=str(tool.resolve())))
    Path("/tmp/mylede-toolchain-cache-smoke").unlink(missing_ok=True)
    print(f"已验证 host tools 与 {toolchain} 交叉工具链可执行。")

if __name__ == "__main__":
    try:
        if len(sys.argv) != 2 or sys.argv[1] not in ("key", "validate"):
            raise RuntimeError("usage: toolchain-cache.py key|validate")
        cache_key() if sys.argv[1] == "key" else validate()
    except Exception as exc:
        print(f"工具链缓存校验失败：{exc}", file=sys.stderr)
        raise
