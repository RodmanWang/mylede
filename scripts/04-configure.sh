#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：配置及编译阶段在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"
JOBS="${JOBS:-$(nproc)}"
KERNEL_VERSION="${KERNEL_VERSION:-}"
CHANGE_LAN_IP="${CHANGE_LAN_IP:-false}"
LAN_IP="${LAN_IP:-192.168.1.1}"
KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"
MYLEDE_SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"
MYUPDATE_PACKAGE_VERSION="${MYUPDATE_PACKAGE_VERSION:-$(date -u +'%y%m%d%H%M%S')}"

[[ "$MYUPDATE_PACKAGE_VERSION" =~ ^[0-9]{12}$ ]] || { echo "错误：MYUPDATE_PACKAGE_VERSION 必须是 12 位 UTC 时间戳。" >&2; exit 1; }
for entry in "KERNEL_PARTSIZE=$KERNEL_PARTSIZE" "ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE" "JOBS=$JOBS"; do
    key="${entry%%=*}"
    value="${entry#*=}"
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || { echo "错误：$key 必须是正整数，当前值：$value" >&2; exit 1; }
done

export TOPDIR SCRIPT_DIR JOBS KERNEL_VERSION CHANGE_LAN_IP LAN_IP
export KERNEL_PARTSIZE ROOTFS_PARTSIZE MYUPDATE_PACKAGE_VERSION MYLEDE_SOURCE_LOCK

cd "$TOPDIR"
[[ -x "$TOPDIR/scripts/feeds" ]] || { echo "错误：找不到可执行的 scripts/feeds。" >&2; exit 1; }
[[ -s "$MYLEDE_SOURCE_LOCK" ]] || { echo "错误：缺少第三阶段生成的源码锁定文件：$MYLEDE_SOURCE_LOCK" >&2; exit 1; }

echo "========== 4. 初始化配置及固件编译 =========="
echo "MyUpdate UTC 版本：$MYUPDATE_PACKAGE_VERSION"

rm -rf -- "$TOPDIR/tmp"
rm -f -- "$TOPDIR/.config"

cat > "$TOPDIR/.config" <<EOF
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_DEVICE_generic=y
CONFIG_GRUB_IMAGES=y
CONFIG_GRUB_EFI_IMAGES=y
CONFIG_TARGET_IMAGES_GZIP=y
CONFIG_TARGET_ROOTFS_SQUASHFS=y
CONFIG_TARGET_KERNEL_PARTSIZE=$KERNEL_PARTSIZE
CONFIG_TARGET_ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE
EOF

echo "已写入 x86_64 generic 初始配置：Kernel=$KERNEL_PARTSIZE MiB，Rootfs=$ROOTFS_PARTSIZE MiB。"

python3 - <<'PYCODE'
from pathlib import Path
import ipaddress, os, re

root = Path(os.environ.get("TOPDIR", "/home/ubuntu/lede"))
kernel_version = os.environ.get("KERNEL_VERSION", "").strip()
change_lan_ip = os.environ.get("CHANGE_LAN_IP", "false").lower() == "true"
lan_ip = os.environ.get("LAN_IP", "192.168.1.1").strip()

RFC1918 = tuple(ipaddress.ip_network(x) for x in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"
))
if change_lan_ip:
    try:
        parsed = ipaddress.IPv4Address(lan_ip)
    except ipaddress.AddressValueError as exc:
        raise SystemExit(f"LAN 地址不是合法 IPv4 地址：{lan_ip}") from exc
    if not any(parsed in network for network in RFC1918):
        raise SystemExit(f"LAN 地址必须属于 RFC1918 私有地址范围：{lan_ip}")
    if parsed.packed[-1] in (0, 255):
        raise SystemExit("LAN 地址不能使用 .0 或 .255 主机地址")

staged = {}
def read(rel):
    path = root / rel
    if not path.is_file():
        raise RuntimeError(f"找不到 LEDE 上游文件：{rel}")
    data = path.read_bytes()
    staged[path] = [data, data]
    return path, data

# 1. 保留 include/target.mk 中原有的路由器默认 LuCI 插件。
path, original = read("include/target.mk")
lines = original.splitlines(keepends=True)
starts = [i for i, line in enumerate(lines)
          if re.match(rb"^[ \t]*DEFAULT_PACKAGES\.router[ \t]*:?=", line)]
if len(starts) != 1:
    raise RuntimeError("include/target.mk 的 DEFAULT_PACKAGES.router 定义不唯一")
start = starts[0]
end = start + 1
while end < len(lines) and lines[end - 1].rstrip(b"\r\n").endswith(b"\\"):
    end += 1
keep = [b"luci-app-ddns", b"luci-app-upnp", b"luci-app-nlbwmon",
        b"luci-theme-design", b"luci-app-design-config", b"luci-app-turboacc"]
for i in range(start, end):
    body, marker, comment = lines[i].partition(b"#")
    tokens = list(re.finditer(rb"(?<![A-Za-z0-9_.+-])(?:luci-app-[A-Za-z0-9_.+-]+|coremark)(?![A-Za-z0-9_.+-])", body))
    for match in reversed(tokens):
        if match.group() in keep:
            continue
        a, b = match.span()
        if b < len(body) and body[b:b+1] in (b" ", b"\t"):
            b += 1
        elif a and body[a-1:a] in (b" ", b"\t"):
            a -= 1
        body = body[:a] + body[b:]
    lines[i] = body + marker + comment
for i in range(end - 1, start, -1):
    if re.fullmatch(rb"[ \t]*\\[ \t]*(?:\r?\n)?", lines[i]):
        del lines[i]
        end -= 1
section = b"\n".join(line.partition(b"#")[0] for line in lines[start:end])
missing = [p for p in keep if not re.search(rb"(?<![A-Za-z0-9_.+-])" + re.escape(p) + rb"(?![A-Za-z0-9_.+-])", section)]
if missing:
    idx = end - 1
    line = lines[idx]
    ending = b"\r\n" if line.endswith(b"\r\n") else (b"\n" if line.endswith(b"\n") else b"")
    body = line[:-len(ending)] if ending else line
    body = body.rstrip()
    if not ending:
        ending = b"\n"
    if not body:
        if idx > start:
            previous = lines[idx - 1]
            previous_ending = b"\r\n" if previous.endswith(b"\r\n") else (b"\n" if previous.endswith(b"\n") else b"")
            previous_body = previous[:-len(previous_ending)] if previous_ending else previous
            if not previous_body.rstrip().endswith(b"\\"):
                previous_body = previous_body.rstrip() + b" \\"
            lines[idx - 1] = previous_body + (previous_ending or ending)
        lines[idx] = b"\t" + b" ".join(missing) + ending
    else:
        if not body.endswith(b"\\"):
            body += b" \\"
        lines[idx] = body + ending
        lines.insert(end, b"\t" + b" ".join(missing) + ending)
staged[path][1] = b"".join(lines)

# 2. 按 Actions 已解析的优先级选择内核版本，并验证上游配置文件存在。
x86_dir = root / "target/linux/x86"
if not (x86_dir / "Makefile").is_file():
    raise RuntimeError("缺少 target/linux/x86/Makefile；当前工作流只接通 x86_64")
versions = []
for item in x86_dir.glob("config-*"):
    match = re.fullmatch(r"config-(\d+(?:\.\d+)+)", item.name)
    if match and item.is_file():
        versions.append((tuple(int(x) for x in match.group(1).split(".")), match.group(1)))
if not versions:
    raise RuntimeError("target/linux/x86 下找不到 config-内核版本文件")
selected = kernel_version
if not selected:
    raise RuntimeError("未解析出内核版本；必须由 Actions 按 Manifest/KERNEL_PATCHVER 优先级提供")
if not re.fullmatch(r"\d+(?:\.\d+)+", selected):
    raise RuntimeError(f"内核版本格式错误：{selected}")
if not (x86_dir / f"config-{selected}").is_file():
    supported = ", ".join(v for _, v in sorted(versions))
    raise RuntimeError(f"x86 不支持内核版本 {selected}；当前可选：{supported}")
path, original = read("target/linux/x86/Makefile")
lines = original.splitlines(keepends=True)
for variable in (b"KERNEL_PATCHVER", b"KERNEL_TESTING_PATCHVER"):
    pattern = re.compile(rb"^([ \t]*" + variable + rb"[ \t]*:?=[ \t]*)[0-9]+(?:\.[0-9]+)+(.*?)(\r?\n)?$")
    matches = [i for i, line in enumerate(lines) if pattern.match(line)]
    if len(matches) != 1:
        raise RuntimeError(f"{variable.decode()} 定义数量不是 1，拒绝修改")
    i = matches[0]
    match = pattern.match(lines[i])
    lines[i] = match.group(1) + selected.encode() + match.group(2) + (match.group(3) or b"")
staged[path][1] = b"".join(lines)
print(f"x86 内核版本：{selected}（由 Actions 按手动输入/历史 Manifest/KERNEL_PATCHVER 解析）")

# 3. 只有显式开启时才修改基础系统实际使用的 config_generate。
if change_lan_ip:
    rel = "package/base-files/files/bin/config_generate"
    path, original = read(rel)
    lines = original.splitlines(keepends=True)
    # Match the LAN default generically so rerunning this step is safe.
    lan_pattern = re.compile(
        rb'^[ \t]*lan\) ipad=\$\{ipaddr:-"'
        rb'[0-9]{1,3}(?:\.[0-9]{1,3}){3}'
        rb'"\} ;;[ \t]*(?:\r?\n)?$'
    )
    # Accept any existing two-octet prefix; rewrite it to this run's LAN prefix.
    other_pattern = re.compile(
        rb'^[ \t]*\*\) ipad=\$\{ipaddr:-"'
        rb'[0-9]{1,3}\.[0-9]{1,3}'
        rb'\.\$\(\(addr_offset\+\+\)\)\.1'
        rb'"\} ;;[ \t]*(?:\r?\n)?$'
    )
    lan_hits = [i for i, line in enumerate(lines) if lan_pattern.match(line)]
    other_hits = [i for i, line in enumerate(lines) if other_pattern.match(line)]
    if len(lan_hits) != 1 or len(other_hits) != 1:
        raise RuntimeError(
            f"{rel} 中预期的两条 LAN 地址模板匹配数量异常："
            f"lan 模板 {len(lan_hits)} 处，其他接口模板 {len(other_hits)} 处；拒绝修改。"
        )
    a, b = lan_hits[0], other_hits[0]
    if b <= a:
        raise RuntimeError(f"{rel} 中两条 LAN 地址模板顺序异常，拒绝修改")
    prefix = ".".join(lan_ip.split(".")[:2])
    nl1 = b"\r\n" if lines[a].endswith(b"\r\n") else b"\n"
    nl2 = b"\r\n" if lines[b].endswith(b"\r\n") else b"\n"
    indent1 = re.match(rb"^([ \t]*)", lines[a]).group(1)
    indent2 = re.match(rb"^([ \t]*)", lines[b]).group(1)
    lines[a] = indent1 + f'lan) ipad=${{ipaddr:-"{lan_ip}"}} ;;'.encode() + nl1
    lines[b] = indent2 + f'*) ipad=${{ipaddr:-"{prefix}.$((addr_offset++)).1"}} ;;'.encode() + nl2
    staged[path] = [original, b"".join(lines)]
    print(f"LAN 地址已设置为 {lan_ip}；其他静态接口将使用 {prefix}.<offset>.1")
else:
    print(f"LAN 地址保持 LEDE 上游默认值：{lan_ip}")


# 4. x86 专用软件包统一写入 target/linux/x86/Makefile 的 DEFAULT_PACKAGES。
packages = [
    "luci-app-smartdns", "luci-app-myupdate", "luci-app-openclash",
    "luci-proto-wireguard", "luci-app-uugamebooster", "luci-app-samba4",
    "open-vm-tools", "ddns-scripts-cloudflare", "iptables-mod-conntrack-extra",
    "iptables-mod-hashlimit", "iptables-mod-iprange", "iptables-mod-filter",
    "iptables-mod-ipopt", "iptables-mod-nflog", "iptables-mod-nfqueue",
    "iptables-mod-trace", "kmod-nft-queue", "kmod-nft-tproxy", "kmod-nft-fib",
    "kmod-nft-socket", "kmod-nft-netdev", "kmod-nft-compat", "conntrack",
    "tcpdump", "nmap", "ncat", "nping", "socat", "mtr-nojson", "iperf3",
    "tc-full", "ss", "nstat", "ipv6helper"
]

if len(packages) != len(set(packages)):
    raise RuntimeError("x86 软件包列表存在重复项")

makefile = x86_dir / "Makefile"
if makefile not in staged:
    raise RuntimeError("x86 Makefile 未进入待修改队列")

make_lines = staged[makefile][1].splitlines(keepends=True)

assignment = re.compile(rb"^[ \t]*DEFAULT_PACKAGES[ \t]*\+=")
starts = [
    i for i, line in enumerate(make_lines)
    if assignment.match(line)
]

if len(starts) != 1:
    raise RuntimeError(
        f"target/linux/x86/Makefile 中 DEFAULT_PACKAGES += "
        f"定义数量为 {len(starts)}，拒绝修改"
    )

start = starts[0]
end = start + 1

while (
    end < len(make_lines)
    and make_lines[end - 1].rstrip(b"\r\n").rstrip().endswith(b"\\")
):
    end += 1

# 先统一修正整个 DEFAULT_PACKAGES 区块的续行格式。
# 所有续行顶格，不允许行首 Tab 或多余空格。
for i in range(start + 1, end):
    line = make_lines[i]

    if line.endswith(b"\r\n"):
        ending = b"\r\n"
        body = line[:-2]
    elif line.endswith(b"\n"):
        ending = b"\n"
        body = line[:-1]
    else:
        ending = b""
        body = line

    make_lines[i] = body.lstrip(b" \t") + ending

# 提取当前 DEFAULT_PACKAGES 区块中的全部软件包。
block_lines = make_lines[start:end]
existing = set()

for i, line in enumerate(block_lines):
    body = line.partition(b"#")[0].strip()

    if i == 0:
        if b"+=" not in body:
            raise RuntimeError("DEFAULT_PACKAGES += 格式异常")
        body = body.split(b"+=", 1)[1].strip()

    body = body.rstrip(b"\\").strip()

    for token in re.findall(rb"[A-Za-z0-9_.+-]+", body):
        existing.add(token)

# 只追加尚未存在的软件包。
missing = [
    package for package in packages
    if package.encode("ascii") not in existing
]

# 统计整个 DEFAULT_PACKAGES 区块的原始软件包行宽。
# 第一行去掉 DEFAULT_PACKAGES += 前缀后再参与计算。
valid_lines = []

for i in range(start, end):
    body = make_lines[i].partition(b"#")[0].strip()

    if i == start:
        if b"+=" not in body:
            raise RuntimeError("DEFAULT_PACKAGES += 格式异常")
        body = body.split(b"+=", 1)[1].strip()

    body = body.rstrip(b"\\").rstrip()

    if body:
        valid_lines.append(len(body))

max_width = max(valid_lines, default=120)

print(f"x86 软件包原有最大行宽：{max_width} 字符")

# 无论是否有缺失包，都保留格式修正结果。
added_line_count = 0

if missing:
    last = make_lines[end - 1]

    if last.endswith(b"\r\n"):
        ending = b"\r\n"
        body = last[:-2]
    elif last.endswith(b"\n"):
        ending = b"\n"
        body = last[:-1]
    else:
        ending = b"\n"
        body = last

    body = body.rstrip()

    if body.endswith(b"\\"):
        body = body[:-1].rstrip()

    make_lines[end - 1] = body + b" \\" + ending

    # 新增包全部顶格，按照原有行宽排列。
    new_lines = []
    current = b""

    for package in missing:
        token = package.encode("ascii")
        candidate = token if not current else current + b" " + token

        if current and len(candidate) > max_width:
            new_lines.append(current + b" \\" + ending)
            current = token
        else:
            current = candidate

    if current:
        new_lines.append(current + ending)

    # 这里记录实际新增的 Makefile 行数，而不是软件包数量。
    added_line_count = len(new_lines)

    make_lines[end:end] = new_lines

    print(
        f"新增 x86 软件包：{len(missing)} 个，"
        f"新增 Makefile 行数：{added_line_count} 行"
    )
else:
    print(f"{len(packages)} 个指定软件包已经全部存在，不重复添加")

# 正确计算最终 DEFAULT_PACKAGES 区块的结束位置。
final_end = end + added_line_count

# 只检查 DEFAULT_PACKAGES 区块内的续行。
for i in range(start + 1, final_end):
    line = make_lines[i]

    if not line.strip() or line.lstrip().startswith(b"#"):
        continue

    if line.startswith((b" ", b"\t")):
        raise RuntimeError(
            f"x86 Makefile 第 {i + 1} 行仍存在行首空格或 Tab"
        )

# 检查指定软件包是否全部存在。
final_block = b"".join(make_lines[start:final_end])

final_tokens = set(
    re.findall(rb"[A-Za-z0-9_.+-]+", final_block)
)

not_found = [
    package for package in packages
    if package.encode("ascii") not in final_tokens
]

if not_found:
    raise RuntimeError(
        "以下软件包写入后仍未找到：" + ", ".join(not_found)
    )

staged[makefile][1] = b"".join(make_lines)

print("x86 Makefile 软件包检查通过：")
print(f"  指定软件包总数：{len(packages)}")
print(f"  本次新增数量：{len(missing)}")
print(f"  实际新增行数：{added_line_count}")
print("  续行格式：全部顶格")
print("  重复追加：已避免")



# 5. Match the VM's source-level defaults and package feature selections.
path, original = read("config/Config-images.in")
lines = original.splitlines(keepends=True)

# Capture the genuine pinned-upstream defaults BEFORE applying this run's Actions inputs.
# The workflow consumes these outputs later; it must never infer upstream defaults
# from Config-images.in after this script has rewritten its TARGET_x86 defaults.
upstream_defaults = {}
for symbol in (b"TARGET_KERNEL_PARTSIZE", b"TARGET_ROOTFS_PARTSIZE"):
    starts = [i for i, line in enumerate(lines)
              if re.match(rb"^[ \t]*config[ \t]+" + symbol + rb"[ \t]*(?:\r?\n)?$", line)]
    if len(starts) != 1:
        raise RuntimeError(symbol.decode() + " original Kconfig definition count is not one")
    start = starts[0]
    end = next((i for i in range(start + 1, len(lines))
                if re.match(rb"^[ \t]*(?:config|menuconfig)[ \t]+", lines[i])), len(lines))
    defaults = []
    for i in range(start + 1, end):
        active = lines[i].partition(b"#")[0].strip()
        match = re.match(rb"^default[ \t]+([0-9]+)(?:[ \t]+if[ \t]+(.*))?$", active)
        if match:
            condition = match.group(2)
            defaults.append((int(match.group(1)), condition))
    selected = next((item for item in defaults
                     if item[1] and b"TARGET_x86" in item[1].split()), None)
    if selected is None:
        selected = next((item for item in defaults if item[1] is None), None)
    if selected is None:
        raise RuntimeError("Cannot determine original upstream default for " + symbol.decode())
    upstream_defaults[symbol.decode()] = selected[0]

output_path = os.environ.get("GITHUB_OUTPUT")
if output_path:
    with open(output_path, "a", encoding="utf-8") as output:
        output.write(f"upstream_kernel_partsize={upstream_defaults['TARGET_KERNEL_PARTSIZE']}\n")
        output.write(f"upstream_rootfs_partsize={upstream_defaults['TARGET_ROOTFS_PARTSIZE']}\n")
print("修改前的锁定 LEDE 上游 Kconfig 默认值：Kernel={} MiB，Rootfs={} MiB".format(
    upstream_defaults["TARGET_KERNEL_PARTSIZE"], upstream_defaults["TARGET_ROOTFS_PARTSIZE"]))

for symbol, value in ((b"TARGET_KERNEL_PARTSIZE", int(os.environ["KERNEL_PARTSIZE"])), (b"TARGET_ROOTFS_PARTSIZE", int(os.environ["ROOTFS_PARTSIZE"]))):
    starts = [i for i, line in enumerate(lines)
              if re.match(rb"^[ \t]*config[ \t]+" + symbol + rb"[ \t]*(?:\r?\n)?$", line)]
    if len(starts) != 1:
        raise RuntimeError(symbol.decode() + " Kconfig definition count is not one")
    start = starts[0]
    end = next((i for i in range(start + 1, len(lines))
                if re.match(rb"^[ \t]*(?:config|menuconfig)[ \t]+", lines[i])), len(lines))
    candidates = [i for i in range(start + 1, end)
                  if re.match(rb"^[ \t]*default[ \t]+", lines[i].partition(b"#")[0])
                  and re.search(rb"\bTARGET_x86\b", lines[i].partition(b"#")[0])]
    if len(candidates) != 1:
        raise RuntimeError(symbol.decode() + " TARGET_x86 default count is not one")
    i = candidates[0]
    lines[i], count = re.subn(rb"^([ \t]*default[ \t]+)[0-9]+",
                              lambda m: m.group(1) + str(value).encode(),
                              lines[i], count=1)
    if count != 1:
        raise RuntimeError("Cannot update " + symbol.decode() + " x86 default")
staged[path][1] = b"".join(lines)

def disable_named_config_defaults(rel, names):
    path, original = read(rel)
    lines = original.splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines)
              if re.match(rb"^[ \t]*(?:config|menuconfig)[ \t]+", line)]
    if not starts:
        raise RuntimeError(rel + " has no config/menuconfig sections")
    section_map = {name: [] for name in names}
    boundaries = starts + [len(lines)]
    for pos, start in enumerate(starts):
        header = lines[start].lower()
        for name in names:
            if name.lower() in header:
                section_map[name].append((start, boundaries[pos + 1]))
    for name, matches in section_map.items():
        if len(matches) != 1:
            raise RuntimeError(rel + " section count for " + name.decode() + " is not one")
        start, end = matches[0]
        for i in range(start, end):
            lines[i], _ = re.subn(rb"^([ \t]*default[ \t]+)y(?=([ \t]|$))",
                                  rb"\1n", lines[i], count=1, flags=re.IGNORECASE)
    staged[path][1] = b"".join(lines)

disable_named_config_defaults(
    "feeds/luci/applications/luci-app-rclone/Makefile",
    [b"rclone-webui", b"rclone-ng"],
)

path, original = read("feeds/helloworld/luci-app-ssr-plus/Makefile")
lines = original.splitlines(keepends=True)
for i, line in enumerate(lines):
    active = line.partition(b"#")[0]
    if (re.match(rb"^[ \t]*default[ \t]+y\b", active, re.IGNORECASE)
            and re.search(rb"(?<![A-Za-z0-9_])x86_64(?![A-Za-z0-9_])", active, re.IGNORECASE)):
        lines[i], _ = re.subn(rb"^(\s*default\s+)y\b", rb"\1n", line,
                              count=1, flags=re.IGNORECASE)
staged[path][1] = b"".join(lines)

# 5. 所有上游源码修改均在检查完成后统一写入。
for path, (old, new) in staged.items():
    if old != new:
        path.write_bytes(new)
        print(f"已修改：{path.relative_to(root)}")
    else:
        print(f"无需修改：{path.relative_to(root)}")
PYCODE


echo "========== 04 源码配置修改完成 =========="

# 1. 安装全部 feeds；失败时回到主源码更新阶段重试一次。
FEEDS_INSTALL_LOG="$TOPDIR/tmp/feeds-install.log"
mkdir -p "$TOPDIR/tmp"
run_feeds_install() {
    local status
    if ./scripts/feeds install -a > "$FEEDS_INSTALL_LOG" 2>&1; then
        cat "$FEEDS_INSTALL_LOG"
        return 0
    else
        status=$?
        cat "$FEEDS_INSTALL_LOG" >&2
        return "$status"
    fi
}

echo "========== 1. 安装全部 feeds 软件包 =========="
if ! run_feeds_install; then
    echo "警告：feeds install -a 首次失败，重新执行第二阶段主源码更新后再试一次。" >&2
    bash "$SCRIPT_DIR/02-update-source.sh"
    # 第二阶段可能推进了 LEDE commit；同步刷新锁文件，确保发布元数据与本次实际源码一致。
    bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$MYLEDE_SOURCE_LOCK"
    if ! run_feeds_install; then
        echo "错误：feeds install -a 重试后仍然失败。匹配到的错误/软件包信息：" >&2
        grep -Ein 'error|failed|not found|cannot|unable|conflict|package' "$FEEDS_INSTALL_LOG" | tail -n 80 >&2 || true
        echo "feeds install 完整日志末尾：" >&2
        tail -n 80 "$FEEDS_INSTALL_LOG" >&2
        exit 1
    fi
fi

# 2. 第一次 make defconfig。
echo "========== 2. 第一次 make defconfig =========="
make defconfig
[[ -s "$TOPDIR/.config" ]] || { echo "错误：第一次 make defconfig 未生成有效 .config。" >&2; exit 1; }

# 3. 修改 libsodium 配置，关闭 minimal 模式。
echo "========== 3. 修改 libsodium 配置 =========="
python3 - "$TOPDIR/.config" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
symbol = "CONFIG_LIBSODIUM_MINIMAL"
matches = [i for i, line in enumerate(lines)
           if line.startswith(symbol + "=") or line == "# " + symbol + " is not set"]
if not matches:
    print("警告：第一次 defconfig 未输出 libsodium minimal 符号，写入关闭状态并交由第二次 defconfig 校验。")
lines = [line for line in lines if not (
    line.startswith(symbol + "=") or line == "# " + symbol + " is not set")]
lines.append("# CONFIG_LIBSODIUM_MINIMAL is not set")
path.write_text("\n".join(lines) + "\n", encoding="utf-8")
print("已设置 CONFIG_LIBSODIUM_MINIMAL=n")
PY

# 4. 第二次 make defconfig。
echo "========== 4. 第二次 make defconfig =========="
make defconfig

# 5. 最终配置检查。
echo "========== 5. 检查最终 x86_64 配置 =========="
required_config=(
    "CONFIG_TARGET_x86=y"
    "CONFIG_TARGET_x86_64=y"
    "CONFIG_TARGET_x86_64_DEVICE_generic=y"
    "CONFIG_GRUB_IMAGES=y"
    "CONFIG_GRUB_EFI_IMAGES=y"
    "CONFIG_TARGET_IMAGES_GZIP=y"
    "CONFIG_TARGET_ROOTFS_SQUASHFS=y"
    "CONFIG_TARGET_KERNEL_PARTSIZE=$KERNEL_PARTSIZE"
    "CONFIG_TARGET_ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE"
    "# CONFIG_LIBSODIUM_MINIMAL is not set"
)
for entry in "${required_config[@]}"; do
    grep -Fxq "$entry" "$TOPDIR/.config" || { echo "错误：最终 .config 未保留预期配置：$entry" >&2; exit 1; }
done

for package in luci-app-smartdns luci-app-myupdate luci-app-openclash minisign libsodium; do
    grep -Eq "^CONFIG_PACKAGE_${package}=y$" "$TOPDIR/.config" || {
        echo "错误：关键软件包未启用：CONFIG_PACKAGE_${package}=y" >&2
        exit 1
    }
done
echo "最终配置检查通过：架构、镜像格式、分区大小、libsodium 和关键软件包均符合要求。"

# Re-read source-level values after the second defconfig to catch silent resets.
python3 - "$TOPDIR" "$KERNEL_VERSION" "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" "$CHANGE_LAN_IP" "$LAN_IP" <<'PY'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
kernel, kernel_size, rootfs_size = sys.argv[2:5]
change_lan, lan_ip = sys.argv[5:7]
makefile = (root / "target/linux/x86/Makefile").read_text(encoding="utf-8")
matches = re.findall(r"(?m)^\\s*KERNEL_PATCHVER\\s*:?=\\s*([^\\s#]+)", makefile)
if matches != [kernel]:
    raise SystemExit(f"最终 KERNEL_PATCHVER 与本次选择不一致：{matches!r} != {[kernel]!r}")
images = (root / "config/Config-images.in").read_text(encoding="utf-8")
for symbol, expected in (("TARGET_KERNEL_PARTSIZE", kernel_size), ("TARGET_ROOTFS_PARTSIZE", rootfs_size)):
    sections = re.findall(r"(?ms)^config " + symbol + r"\\s*$(.*?)(?=^config |^menuconfig |\\Z)", images)
    defaults = re.findall(r"(?m)^\\s*default\\s+(\\d+)\\s+if\\s+TARGET_x86\\b", sections[0]) if len(sections) == 1 else []
    if defaults != [expected]:
        raise SystemExit(f"最终 {symbol} x86 默认值异常：{defaults!r} != {[expected]!r}")
if change_lan.lower() == "true":
    config = (root / "package/base-files/files/bin/config_generate").read_text(encoding="utf-8")
    pattern = r'(?m)^\\s*lan\\) ipad=\\$\\{ipaddr:-"' + re.escape(lan_ip) + r'"\\} ;;\\s*
# 6. 可选的工具链缓存恢复及核心组件重建。
if [[ "${TOOLCHAIN_CACHE_HIT:-false}" != "true" && -n "${TOOLCHAIN_CACHE_TOOLCHAIN:-}" && -n "${TOOLCHAIN_CACHE_ASSET:-}" && -n "${RUNNER_TEMP:-}" && -n "${GITHUB_WORKSPACE:-}" ]]; then
    python3 "$GITHUB_WORKSPACE/.github/ci/lede-toolchain-cache.py" stage "$TOOLCHAIN_CACHE_TOOLCHAIN" "$TOOLCHAIN_CACHE_ASSET"
fi
if [[ "${MYLEDE_FORCE_CORE_REBUILD:-0}" == "1" ]]; then
    echo "========== 强制重建启动核心组件（libubox / ubus / procd） =========="
    make V=s package/libs/libubox/clean package/system/ubus/clean package/system/procd/clean
    make V=s package/libs/libubox/compile package/system/ubus/compile package/system/procd/compile
fi

# 7. 完整并行编译；失败后单线程重试一次。
echo "========== 6. 开始完整固件并行编译 =========="
echo "首次编译参数：make V=s -j$JOBS -l6"
if make V=s -j"$JOBS" -l6; then
    echo "并行编译（-j$JOBS -l6）成功。"
else
    FIRST_STATUS=$?
    echo "警告：并行编译失败，退出码：$FIRST_STATUS；保留现有构建目录，自动切换单线程重试。" >&2
    echo "重试参数：make V=s -j1 -l6"
    if make V=s -j1 -l6; then
        echo "单线程编译成功。"
    else
        RETRY_STATUS=$?
        echo "错误：单线程重试仍然失败，退出码：$RETRY_STATUS。" >&2
        exit "$RETRY_STATUS"
    fi
fi

echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
echo "源码版本锁定文件：$MYLEDE_SOURCE_LOCK"
echo "========== 配置及完整固件编译全部完成 =========="

    if not re.search(pattern, config):
        raise SystemExit(f"最终 config_generate 未保留本次 LAN 地址：{lan_ip}")
print(f"源码回读校验通过：KERNEL_PATCHVER={kernel}，Kernel={kernel_size} MiB，Rootfs={rootfs_size} MiB")
PY

# 6. 可选的工具链缓存恢复及核心组件重建。
if [[ "${TOOLCHAIN_CACHE_HIT:-false}" != "true" && -n "${TOOLCHAIN_CACHE_TOOLCHAIN:-}" && -n "${TOOLCHAIN_CACHE_ASSET:-}" && -n "${RUNNER_TEMP:-}" && -n "${GITHUB_WORKSPACE:-}" ]]; then
    python3 "$GITHUB_WORKSPACE/.github/ci/lede-toolchain-cache.py" stage "$TOOLCHAIN_CACHE_TOOLCHAIN" "$TOOLCHAIN_CACHE_ASSET"
fi
if [[ "${MYLEDE_FORCE_CORE_REBUILD:-0}" == "1" ]]; then
    echo "========== 强制重建启动核心组件（libubox / ubus / procd） =========="
    make V=s package/libs/libubox/clean package/system/ubus/clean package/system/procd/clean
    make V=s package/libs/libubox/compile package/system/ubus/compile package/system/procd/compile
fi

# 7. 完整并行编译；失败后单线程重试一次。
echo "========== 6. 开始完整固件并行编译 =========="
echo "首次编译参数：make V=s -j$JOBS -l6"
if make V=s -j"$JOBS" -l6; then
    echo "并行编译（-j$JOBS -l6）成功。"
else
    FIRST_STATUS=$?
    echo "警告：并行编译失败，退出码：$FIRST_STATUS；保留现有构建目录，自动切换单线程重试。" >&2
    echo "重试参数：make V=s -j1 -l6"
    if make V=s -j1 -l6; then
        echo "单线程编译成功。"
    else
        RETRY_STATUS=$?
        echo "错误：单线程重试仍然失败，退出码：$RETRY_STATUS。" >&2
        exit "$RETRY_STATUS"
    fi
fi

echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
echo "源码版本锁定文件：$MYLEDE_SOURCE_LOCK"
echo "========== 配置及完整固件编译全部完成 =========="
