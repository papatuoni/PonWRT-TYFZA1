#!/usr/bin/env bash
#
# ============================================================================
#  PonWRT-TYFZA1 · diy-part.sh  （基于上游 0.9.0-beta / 80c5abe 重新编写）
#  天翼 TYFZA1 / Realtek RTL9617CVW —— 自定义编译步骤
#
#  执行时机（见 .github/workflows/build-release.yml）：
#      Update Feeds (DIY)  →  cd sources/openwrt && ../../diy-part.sh
#      →  build.sh → sync-overlay.sh → prepare_luci_feeds.sh → make defconfig
#  所以本脚本运行时：
#      当前目录 = sources/openwrt（OpenWrt 源码树根）
#      仓库根   = ../..
#
#  ⚠ 必须排在 "feeds update" 之后：第 3 步改 feeds/packages/net/smartdns/Makefile，
#    第 7 步要 feeds install ddns-scripts，feeds 没装就找不到。
#
#  ---- 相对 0.8.2 旧 DIY 脚本的重写点（不是贴旧文件）----------------------
#  1. LED 符号：0.8.2 补 n；0.9.0 的 image/Makefile DEVICE_PACKAGES 显式带了
#     kmod-tyfza1-usb-led，modules.mk 里 KCONFIG:=CONFIG_LEDS_TRIGGER_TYFZA1_USB，
#     填 n 会让 FILES 指向不存在的 .ko。这里改补 =m。
#  2. 99-tyfza1-platform-packages 被 0.9.0 完全重写成 awk split()/required[]/
#     seen 校验，旧版那 4 个精确字符串一个都匹配不到。DIY_WIRELESS=0 时按
#     新结构从 required 列表摘掉无线项，并把 exit 1 降级为警告。
#  3. TurboACC 补丁保护（0.9.0 新增）：sync-overlay.sh 现在会把 4 个
#     firewall4/netifd 的 host-patch cp 进源码树。TurboACC 替换 firewall4 后
#     这些补丁上下文可能对不上。这里给 sync-overlay.sh 注入一个幂等 guard，
#     由 $TREE/.diy-turboacc-active 标记跳过那 4 条 cp。
#  4. 新增 DIY_MEM_SAVE 内存预算开关（512M / 无 swap，见第 0 节）。
#  5. 去掉「对齐镜像命名」相关动作：0.9.0 的 package_release.sh 用
#     val.IMG_PREFIX 动态取名，不再写死 openwrt--...。
#
#  开关（workflow 的 job env 或本地 export）：
#    DIY_TURBOACC=1   装载 chenmozhijin/turboacc（替换 firewall4/nftables/libnftnl）
#    DIY_OPENCLASH=1  装载 vernesong/OpenClash
#    DIY_SMARTDNS=1   把 smartdns 源码换成 papatuoni/smartdns 分支
#    DIY_DDNS=1       装载 ddns-scripts + luci-app-ddns（官方 feeds）
#    DIY_WIRELESS=1   保留无线（默认开；=0 会从 overlay 源摘掉，不可事后装回）
#    DIY_SMARTDNS_UI  0 / m / 1，默认 0
#    DIY_MEM_SAVE=1   去掉按需调试工具，默认 0
#    DIY_LAN_IP=192.168.2.1
# ============================================================================
set -eu

DIY_LAN_IP="${DIY_LAN_IP:-192.168.2.1}"
DIY_TURBOACC="${DIY_TURBOACC:-1}"
DIY_OPENCLASH="${DIY_OPENCLASH:-1}"
DIY_SMARTDNS="${DIY_SMARTDNS:-1}"
DIY_DDNS="${DIY_DDNS:-1}"
DIY_WIRELESS="${DIY_WIRELESS:-1}"
DIY_SMARTDNS_UI="${DIY_SMARTDNS_UI:-0}"
DIY_MEM_SAVE="${DIY_MEM_SAVE:-0}"

SMARTDNS_REPO="${SMARTDNS_REPO:-papatuoni/smartdns}"
SMARTDNS_REF="${SMARTDNS_REF:-custom-48.4-dulwandiy}"
IMM_PKGS_REPO="${IMM_PKGS_REPO:-immortalwrt/packages}"
IMM_PKGS_REF="${IMM_PKGS_REF:-master}"
IMM_LUCI_REF="${IMM_LUCI_REF:-17f97c0bec190e18d4884ab8204f63c64981edd7}"
DIY_CONFIG="${DIY_CONFIG:-configs/tyfza1-diy.config}"

TREE="$(pwd)"
REPO_ROOT="$(cd "$TREE/../.." && pwd)"

info() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m警告:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 0. 环境自检
[ -f include/version.mk ] && [ -d package ] ||
    die "当前目录不是 OpenWrt 源码树（$(pwd)）。本脚本要由 workflow 在 sources/openwrt 下执行"
info "源码树 $TREE"
info "仓库根 $REPO_ROOT"
info "DIY 开关: wireless=$DIY_WIRELESS smartdns=$DIY_SMARTDNS ui=$DIY_SMARTDNS_UI ddns=$DIY_DDNS turboacc=$DIY_TURBOACC mem_save=$DIY_MEM_SAVE"

# 运行内存预算（实测值，写进日志便于云编译回查）
info "内存预算: 512M 颗粒 / 可见约 442 MiB / Swap=0（flash 设备常态，不建 swap、不装 zram）"
info "          常驻 clash ~105 MiB + smartdns ~19 MiB，MemAvailable ~181 MiB，未发生过 OOM"
info "          无 swap 的唯一风险是 clash 涨上去被 OOM 先杀；本层只压增量、不堆大件"

# ---------------------------------------------------------- 1. 改默认 LAN IP
# 该机型 board.d/02_network 只 ucidef_set_interfaces_lan_wan，不写 IP，
# 192.168.1.1 来自 config_generate，改这一个文件就够。
CFG_GEN=package/base-files/files/bin/config_generate
if [ -f "$CFG_GEN" ]; then
    before="$(grep -c '192\.168\.1\.1' "$CFG_GEN" || true)"
    sed -i "s/192\.168\.1\.1/${DIY_LAN_IP}/g" "$CFG_GEN"
    info "默认 LAN IP：192.168.1.1 -> ${DIY_LAN_IP}（config_generate 命中 ${before} 处）"
else
    warn "没找到 $CFG_GEN，跳过改 IP（OpenWrt 目录结构变了？）"
fi

# ------------------------------------------------------------- 2. 写入 .config
# sync-overlay.sh：TYFZA1_CONFIG 非空 → 覆盖 .config；为空且 .config 非空 → 保留。
# 所以这里写好 .config 后，workflow 的 config_file 必须留空（已加硬检查）。
if [ -n "$DIY_CONFIG" ]; then
    [ -f "$REPO_ROOT/$DIY_CONFIG" ] || die "找不到配置 $REPO_ROOT/$DIY_CONFIG"
    cp "$REPO_ROOT/$DIY_CONFIG" "$TREE/.config"
    info "已写入配置 $DIY_CONFIG（0.9.0 口径）"
fi
[ -s "$TREE/.config" ] || die ".config 为空，无法继续"

# ---- 2-0. 强制锁定 target 与设备 ----------------------------------------
# 丢一条就选不到设备，target/linux install 静默不干活，走到打包才报
# "cp: cannot stat ...-kernel.itb"。先删后写，确保唯一。
sed -i -e '/^CONFIG_TARGET_rtl9617c=/d' \
       -e '/^CONFIG_TARGET_rtl9617c_generic=/d' \
       -e '/^#\? *CONFIG_TARGET_rtl9617c_generic_DEVICE_/d' "$TREE/.config"
printf '%s\n' \
    'CONFIG_TARGET_rtl9617c=y' \
    'CONFIG_TARGET_rtl9617c_generic=y' \
    'CONFIG_TARGET_rtl9617c_generic_DEVICE_tianyi_tyfza1=y' >> "$TREE/.config"
# 0.9.0 的 sync-overlay.sh 会强制 CONFIG_VERSIONOPT=y + VERSION_NUMBER。
# package_release.sh 虽已改成 val.IMG_PREFIX 动态取名，仍显式关这两项保持干净。
for sym in CONFIG_VERSION_FILENAMES CONFIG_VERSION_CODE_FILENAMES; do
    sed -i -e "/^${sym}=/d" -e "/^# ${sym} is not set$/d" "$TREE/.config"
    printf '# %s is not set\n' "$sym" >> "$TREE/.config"
done
info "已锁定 target/设备，并关闭版本号进文件名"

# ---- 2-0b. ip-tiny / ip-full 互斥（0.9.0 新增校验撞 DIY 的 OpenClash）------
# 现象（云编译日志）：
#   Required plugin dependency missing after defconfig: CONFIG_PACKAGE_ip-tiny=y
#   Error: Process completed with exit code 1.
#
# 链路：
#   0.9.0 的 port/configs/tyfza1-compat.config 第 18 行强制
#     CONFIG_PACKAGE_ip-tiny=y
#   sync-overlay.sh 把它写进 .config；build.sh 在 make defconfig 之后
#   逐行读同一份 compat、用 grep -qxF 校验「必须还在」。
#   而 OpenClash 的 Makefile 硬依赖 +ip-full，本脚本第 4 步也 force_pkg ip-full。
#   ip-full 与 ip-tiny 互斥（同 PROVIDES:=ip），defconfig 会静默删掉 ip-tiny
#   → build.sh 校验失败 → exit 1。defconfig 本身是成功的，日志里那句
#   "# configuration written to .config #" 就是证据。
#
# ⚠ 只改 .config 没用：sync-overlay.sh 在 build.sh 里会重新从 compat
#    「先删后写」把 ip-tiny 写回来。必须改 compat 源，让写入与校验
#    两边同时变成 ip-full。ip-full 是 ip-tiny 的超集，代理/TUN 策略路由
#    本来就需要它。
COMPAT="$REPO_ROOT/port/configs/tyfza1-compat.config"
if [ -f "$COMPAT" ]; then
    if grep -qx 'CONFIG_PACKAGE_ip-tiny=y' "$COMPAT"; then
        sed -i 's/^CONFIG_PACKAGE_ip-tiny=y$/CONFIG_PACKAGE_ip-full=y/' "$COMPAT"
        info "compat 强制项 ip-tiny -> ip-full（对齐 OpenClash 的 +ip-full，避开 defconfig 互斥删除）"
    elif grep -qx 'CONFIG_PACKAGE_ip-full=y' "$COMPAT"; then
        info "compat 已是 ip-full，无需改动"
    else
        warn "compat 里既无 ip-tiny 也无 ip-full，结构可能变了；若仍报 ip-tiny missing 请贴日志"
    fi
    # 顺带保证 .config 里不留 ip-tiny（sync-overlay 稍后只会写 ip-full）
    sed -i -e '/^CONFIG_PACKAGE_ip-tiny=/d' \
           -e '/^# CONFIG_PACKAGE_ip-tiny is not set$/d' "$TREE/.config"
else
    warn "找不到 $COMPAT，跳过 ip 强制项修正"
fi

# ---- 2-1. 补齐上游漏掉的内核符号（0.9.0 必须补 =m，不是 n）----------------
# 209-native-leds.patch 引入 tristate LEDS_TRIGGER_TYFZA1_USB，
# 但 config-6.18 里没写 → CI 非交互 syncconfig 会撞
#   (LEDS_TRIGGER_TYFZA1_USB) [N/m/?] (NEW) → make[7]: syncconfig Error 1。
#
# 0.9.0 与 0.8.2 的关键差别：
#   image/Makefile 的 DEVICE_PACKAGES 现在显式含 kmod-tyfza1-usb-led，
#   modules.mk 里该包 KCONFIG:=CONFIG_LEDS_TRIGGER_TYFZA1_USB、
#   FILES:=$(LINUX_DIR)/drivers/leds/ledtrig-tyfza1-usb.ko。
#   填 n 会让 obj-$(...) 不生成 .ko，包却被选中 → 打包失败。
#   所以这里补 =m，让 ledtrig-tyfza1-usb.ko 真的编出来。
#
# ⚠ 必须改【仓库根的 overlay 源】：build.sh 里 sync-overlay.sh 是
#    rsync -a --delete port/overlay/target/linux/rtl9617c/ $TREE/target/linux/rtl9617c/
#    只改源码树副本会被 --delete 冲掉。
add_kconfig_m() {  # $1=文件
    [ -f "$1" ] || return 1
    grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$1" && return 0
    printf 'CONFIG_LEDS_TRIGGER_TYFZA1_USB=m\n' >> "$1"
    info "  已补齐 $1"
}
KC_REL=target/linux/rtl9617c/config-6.18
KC_OVERLAY="$REPO_ROOT/port/overlay/$KC_REL"     # 决定性的一处
KC_TREE="$TREE/$KC_REL"                          # 顺带也写，便于本地直接编
add_kconfig_m "$KC_OVERLAY" || warn "没找到 $KC_OVERLAY，overlay 结构可能变了"
add_kconfig_m "$KC_TREE" || true
if grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$KC_OVERLAY" 2>/dev/null; then
    info "补齐内核符号：CONFIG_LEDS_TRIGGER_TYFZA1_USB=m（0.9.0 的 kmod-tyfza1-usb-led 需要）"
else
    warn "内核符号补齐未生效——sync-overlay 后仍会撞 NEW 符号"
fi

# 写 .config 的三个小工具（先删后写，避免自相矛盾的两条记录）
force_pkg() {
    local sym
    for sym in "$@"; do
        sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
               -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
        printf 'CONFIG_PACKAGE_%s=y\n' "$sym" >> "$TREE/.config"
    done
}
disable_pkg() {
    local sym
    for sym in "$@"; do
        sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
               -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
        printf '# CONFIG_PACKAGE_%s is not set\n' "$sym" >> "$TREE/.config"
    done
}
force_pkg_m() {
    local sym
    for sym in "$@"; do
        sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
               -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
        printf 'CONFIG_PACKAGE_%s=m\n' "$sym" >> "$TREE/.config"
    done
}

# ---- 2a. dnsmasq-full（OpenClash 硬依赖）---------------------------------
# 0.9.0 的 boot.config 里是 CONFIG_PACKAGE_dnsmasq=y；dnsmasq 与 full 互斥。
disable_pkg dnsmasq
force_pkg dnsmasq-full dnsmasq_full_nftset dnsmasq_full_dnssec
info "DNS：dnsmasq -> dnsmasq-full（nftset + dnssec 打开）"

# ---- 2b. 代理相关内核模块 ------------------------------------------------
# 0.9.0 的 tyfza1-compat.config 已经强制了 kmod-nft-socket / kmod-nft-tproxy /
# kmod-nft-compat / kmod-nft-queue / kmod-inet-diag / iptables 全套，
# 这里只补 compat 没覆盖的三条，避免重复写同一符号。
force_pkg kmod-nft-offload kmod-netlink-diag kmod-br-netfilter
info "已补代理相关内核模块（offload 依赖链 + netlink-diag + br-netfilter）"

# ---- 2-2. 无线（0.9.0 新接口）--------------------------------------------
# 无线包有两处来源，只改 .config 不够：
#   port/overlay/target/linux/rtl9617c/image/Makefile 的 DEVICE_PACKAGES
#     0.9.0 版：kmod-rtl-ax-ap tyfza1-pon-control tyfza1-storage
#               luci-app-tyfza1-pon ubi-utils nand-utils uboot-envtools
#               iw wpad-mbedtls wifi-scripts wireless-regdb ...
#   设备默认就带，光在 .config 里不写照样被拉进来。
# 必须改 overlay 源，否则被 sync-overlay 的 rsync --delete 冲掉。
if [ "$DIY_WIRELESS" != 1 ]; then
    DEV_MK="$REPO_ROOT/port/overlay/target/linux/rtl9617c/image/Makefile"
    if [ -f "$DEV_MK" ]; then
        python3 - "$DEV_MK" <<'PYEOF'
import re, sys
path = sys.argv[1]
drop = {'kmod-rtl-ax-ap', 'iw', 'wpad-mbedtls', 'wifi-scripts', 'wireless-regdb'}
lines = open(path, encoding='utf-8').read().splitlines()
start = next((i for i, l in enumerate(lines)
              if re.match(r'^\s*DEVICE_PACKAGES\s*:=\s*', l)), None)
if start is None:
    print('NODEVICE'); sys.exit(0)
end = start
while lines[end].rstrip().endswith('\\'):
    end += 1
indent = re.match(r'^(\s*)', lines[start]).group(1)
tokens = []
for l in lines[start:end + 1]:
    body = re.sub(r'^\s*DEVICE_PACKAGES\s*:=\s*', '', l)
    body = body.rstrip().rstrip('\\')
    tokens += body.split()
kept = [t for t in tokens if t not in drop]
lines[start:end + 1] = [indent + 'DEVICE_PACKAGES := ' + ' '.join(kept)]
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('REMOVED' if len(kept) != len(tokens) else 'NOCHANGE')
PYEOF
        if grep -qE 'kmod-rtl-ax-ap|wpad-mbedtls|wifi-scripts|wireless-regdb' "$DEV_MK"; then
            warn "无线包仍在 DEVICE_PACKAGES 里，摘除未生效（结构变了？）"
        else
            info "已关闭无线：从 overlay 的 DEVICE_PACKAGES 摘掉 5 个无线包（tyfza1-storage 等保留）"
        fi
    else
        warn "没找到 $DEV_MK，跳过关无线"
    fi

    # 0.9.0 的 99-tyfza1-platform-packages 已重写成 awk split()/required[]/seen：
    #   旧的 ' || name == "wifi-scripts"' / '$#" -eq 4' 一个都匹配不到。
    # 按新结构放宽：从 required 列表去掉无线项，并把缺包 exit 1 降级为警告。
    PIN_SH="$REPO_ROOT/port/overlay/target/linux/rtl9617c/base-files/etc/uci-defaults/99-tyfza1-platform-packages"
    if [ -f "$PIN_SH" ]; then
        python3 - "$PIN_SH" <<'PYEOF'
import re, sys
path = sys.argv[1]
s = open(path, encoding='utf-8').read()
if 'DIY-WIRELESS0-GUARD' in s:
    print('ALREADY'); sys.exit(0)
before = s
m = re.search(r'split\("([^"]*)",\s*names,\s*"\s*"\)', s)
if m:
    names = m.group(1).split()
    drop = {'wifi-scripts', 'libiwinfo20230701', 'rpcd-mod-iwinfo'}
    kept = [n for n in names if n not in drop]
    s = s[:m.start()] + 'split("' + ' '.join(kept) + '", names, " ")' + s[m.end():]
# 缺包不再是致命错误：关无线后这些包本来就不该在 /rom/lib/apk/db/installed 里
s = s.replace('if (hash == "") exit 1',
              'if (hash == "") { print "DIY: no hash for " name > "/dev/stderr"; next }')
s = s.replace('if (!seen[name]) exit 1',
              'if (!seen[name]) print "DIY: optional package absent: " name > "/dev/stderr"')
s = s.replace('|| { echo "Missing TYFZA1 platform package identities" >&2; exit 1; }',
              '|| { echo "DIY: platform identity check skipped (wireless disabled)" >&2; }')
# 留个标记，便于自检与幂等
s = s.replace('# Pin patched packages',
              '# DIY-WIRELESS0-GUARD: wireless disabled, required list relaxed\n# Pin patched packages', 1)
if s == before:
    print('NOCHANGE')
else:
    open(path, 'w', encoding='utf-8').write(s)
    print('PATCHED')
PYEOF
        if grep -q 'DIY-WIRELESS0-GUARD' "$PIN_SH"; then
            info "已按 0.9.0 的 split()/required 结构放宽 99-tyfza1-platform-packages"
        else
            warn "99 脚本放宽未生效，开机可能刷 'Missing TYFZA1 platform package identities'"
        fi
    fi
else
    # 无线保留：校验驱动来源是否齐全，不再盲目 force_pkg。
    # 驱动是 overlay 内的内核树驱动，源码/包定义/pe-tx-code.h 三者缺一
    # 都会导致编译成功但刷完没 Wi-Fi。
    OV="$REPO_ROOT/port/overlay/target/linux/rtl9617c"
    DRV="$OV/files-6.18/drivers/net/wireless/realtek/rtl_ax_ap"
    WL_MISSING=""
    if [ ! -d "$OV" ]; then
        WL_MISSING="$WL_MISSING overlay目录($OV)"
    else
        n_src=$(ls "$DRV"/*.c 2>/dev/null | wc -l)
        if [ "$n_src" -eq 0 ]; then
            WL_MISSING="$WL_MISSING 驱动源码($DRV)"
        else
            info "无线驱动源码就位：rtl_ax_ap/ 下 $n_src 个 .c"
        fi
        if grep -rq "KernelPackage/rtl-ax-ap" "$OV" 2>/dev/null; then
            info "无线包定义就位：KernelPackage/rtl-ax-ap"
        else
            WL_MISSING="$WL_MISSING 包定义(KernelPackage/rtl-ax-ap)"
        fi
        if grep -qE '^[[:space:]]*#?[[:space:]]*CONFIG_RTL_AX_AP' "$OV/config-6.18" 2>/dev/null; then
            info "内核配置含 CONFIG_RTL_AX_AP"
        else
            warn "config-6.18 里没看到 CONFIG_RTL_AX_AP（可能靠 Kconfig 默认，需编后复查）"
        fi
    fi
    [ -z "$WL_MISSING" ] || die "无线驱动来源缺失:$WL_MISSING
      只能随 overlay 一起编，事后装不回。要么补齐 overlay，要么 DIY_WIRELESS=0 明确关掉。"
    force_pkg kmod-rtl-ax-ap wpad-mbedtls wifi-scripts wireless-regdb iw iwinfo \
              tyfza1-storage kmod-tyfza1-usb-led
    info "无线默认保留：来源已校验，已写 .config（含 0.9.0 新增 tyfza1-storage / kmod-tyfza1-usb-led）"
fi

# ---- 2c. 内存精简（可选）-------------------------------------------------
# 这些是按需工具，不常驻，但占 rootfs；去掉可给 clash 留更多余量。
# 注意：绝不建 swap、绝不装 zram（见第 0 节）。
if [ "$DIY_MEM_SAVE" = 1 ]; then
    disable_pkg iperf3 tcpdump-mini ethtool-full luci-app-ttyd zram-swap
    info "DIY_MEM_SAVE=1：去掉 iperf3 / tcpdump-mini / ethtool-full / luci-app-ttyd；不建 swap、不装 zram"
else
    info "DIY_MEM_SAVE=0：保留按需调试工具（不常驻，对运行内存无影响）"
fi

# ------------------------------------------------- 3. smartdns 换成你的源码
if [ "$DIY_SMARTDNS" = 1 ]; then
    SD_MK=feeds/packages/net/smartdns/Makefile
    [ -f "$SD_MK" ] || die "找不到 $SD_MK —— 请把本脚本放到 feeds update 之后执行"

    # 用 ImmortalWrt 的 net/smartdns/Makefile 作基础：它把 Web 仪表盘做成
    # 独立子包 smartdns-ui，且 Rust 后端走标准 rust-package.mk。
    rm -rf /tmp/imm-sd && mkdir -p /tmp/imm-sd
    curl -fsSL --retry 2 --max-time 180 \
        "https://codeload.github.com/${IMM_PKGS_REPO}/tar.gz/${IMM_PKGS_REF}" \
        | tar -xz -C /tmp/imm-sd --strip-components=1 \
              --wildcards "*/net/smartdns/*" 2>/dev/null
    [ -f /tmp/imm-sd/net/smartdns/Makefile ] || die "从 ImmortalWrt 取 net/smartdns 失败"
    cp /tmp/imm-sd/net/smartdns/Makefile "$SD_MK"
    rm -rf /tmp/imm-sd

    # 改 git 协议：去掉 tarball 的 SOURCE/URL/HASH/BUILD_DIR
    sed -i -e '/^PKG_SOURCE:=/d' -e '/^PKG_SOURCE_URL:=/d' \
           -e '/^PKG_HASH:=/d' -e '/^PKG_BUILD_DIR:=/d' "$SD_MK"
    # 放 feeds/packages 下时相对 include 够不着
    sed -i 's|include ../../lang/rust/rust-package.mk|include $(TOPDIR)/feeds/packages/lang/rust/rust-package.mk|' "$SD_MK"
    sed -i 's|include ../../lang/rust/rust-host-build.mk|include $(TOPDIR)/feeds/packages/lang/rust/rust-host-build.mk|' "$SD_MK"

    # 防缓存：把分支解析成 40 位 SHA。dl/ 缓存了 git mirror，
    # 分支名不会自动 fetch，会静默编出旧源码（旧版踩过）。
    is_valid_sha() {
        case "$1" in
            "") return 1 ;;
            *[!0-9a-f]*) return 1 ;;
        esac
        [ ${#1} -ge 7 ] && [ ${#1} -le 40 ] || return 1
        return 0
    }
    SD_SHA=""
    if command -v git >/dev/null 2>&1; then
        SD_SHA=$(git ls-remote "https://github.com/${SMARTDNS_REPO}.git" \
                 "refs/heads/${SMARTDNS_REF}" 2>/dev/null | awk '{print $1}')
    fi
    if ! is_valid_sha "$SD_SHA" && command -v curl >/dev/null 2>&1; then
        SD_SHA=$(curl -fsSL --max-time 60 \
                 "https://api.github.com/repos/${SMARTDNS_REPO}/commits/${SMARTDNS_REF}" \
                 2>/dev/null | tr ',' '\n' | grep -m1 '"sha"' \
                 | sed 's/.*"sha" *: *"\([0-9a-f]*\)".*/\1/')
    fi
    is_valid_sha "$SD_SHA" || die "拿不到 ${SMARTDNS_REPO}@${SMARTDNS_REF} 的 commit SHA。
      不能退回分支名：dl/ 里的旧 git mirror 不会自动 fetch，会编出旧源码且不报错。
      请检查 runner 网络，或把 SMARTDNS_REF 直接写成 40 位 SHA。"
    rm -rf ./dl/smartdns*.git ./dl/smartdns-*.tar* 2>/dev/null || true

    awk -v repo="$SMARTDNS_REPO" -v sha="$SD_SHA" '
      { print }
      /^PKG_LICENSE_FILES:=/ && !done {
        print ""
        print "# git 协议：SHA 由 diy-part.sh 每次解析，避免 dl/ 缓存导致源码不更新"
        print "PKG_SOURCE_PROTO:=git"
        print "PKG_SOURCE_URL:=https://github.com/" repo ".git"
        print "PKG_SOURCE_VERSION:=" sha
        print "PKG_MIRROR_HASH:=skip"
        done=1
      }' "$SD_MK" > "$SD_MK.new" && mv "$SD_MK.new" "$SD_MK"
    sed -i 's|^  DEPENDS:=+i386:libatomic +libopenssl|  DEPENDS:=+libopenssl|' "$SD_MK"
    info "smartdns 源码 -> ${SMARTDNS_REPO}@${SMARTDNS_REF} = ${SD_SHA}（git 协议）"
    force_pkg smartdns luci-app-smartdns

    # ---- 可选 Web 仪表盘（独立包 smartdns-ui）----
    if [ "$DIY_SMARTDNS_UI" = 1 ] || [ "$DIY_SMARTDNS_UI" = m ]; then
        rm -rf /tmp/imm-bg && mkdir -p /tmp/imm-bg
        curl -fsSL --retry 2 --max-time 180 \
            "https://codeload.github.com/${IMM_PKGS_REPO}/tar.gz/${IMM_PKGS_REF}" \
            | tar -xz -C /tmp/imm-bg --strip-components=1 \
                  --wildcards "*/devel/rust-bindgen/*" 2>/dev/null
        if [ -f /tmp/imm-bg/devel/rust-bindgen/Makefile ]; then
            mkdir -p package/tyfza1-extra/devel
            rm -rf package/tyfza1-extra/devel/rust-bindgen
            cp -r /tmp/imm-bg/devel/rust-bindgen package/tyfza1-extra/devel/
            sed -i 's|include ../../lang/rust/rust-host-build.mk|include $(TOPDIR)/feeds/packages/lang/rust/rust-host-build.mk|' \
                package/tyfza1-extra/devel/rust-bindgen/Makefile
            info "已补 rust-bindgen（feeds 里没有）"
        else
            warn "取 rust-bindgen 失败，smartdns-ui 可能因缺 bindgen 编不过"
        fi
        rm -rf /tmp/imm-bg
        ./scripts/feeds install node rust 2>/dev/null || true
        if [ "$DIY_SMARTDNS_UI" = m ]; then
            force_pkg_m smartdns-ui
            info "smartdns-ui：=m（编出 apk，不打进固件，运行时零占用）"
        else
            force_pkg smartdns-ui
            info "smartdns-ui：=1（进固件）"
        fi
        warn "这一步很慢：node/host + rust/host + bindgen + npm build + cargo build"
    else
        disable_pkg smartdns-ui
        info "smartdns-ui：不构建（0）。省掉全部 Rust/Node 编译，运行时也不占内存"
    fi

    # ---- LuCI 界面同步 ImmortalWrt（含「备用服务器」开关）----
    # 0.9.0 的 feeds.conf 锁的是 luci@86d1549，路径仍是
    # feeds/luci/applications/luci-app-smartdns/...；若上游改目录，只警告不致命。
    LUCI_JS=feeds/luci/applications/luci-app-smartdns/htdocs/luci-static/resources/view/smartdns/smartdns.js
    if [ ! -f "$LUCI_JS" ]; then
        warn "找不到 $LUCI_JS，跳过界面同步（0.9.0 feeds 结构变了？）"
    else
        IMM_BASE="https://raw.githubusercontent.com/immortalwrt/luci/${IMM_LUCI_REF}/applications/luci-app-smartdns"
        rm -rf /tmp/imm-smartdns-luci && mkdir -p /tmp/imm-smartdns-luci
        if curl -fsSL --retry 2 --max-time 120 -o /tmp/imm-smartdns-luci/smartdns.js \
              "${IMM_BASE}/htdocs/luci-static/resources/view/smartdns/smartdns.js" \
           && [ -s /tmp/imm-smartdns-luci/smartdns.js ]; then
            cp /tmp/imm-smartdns-luci/smartdns.js "$LUCI_JS"
            info "LuCI 界面已同步为 ImmortalWrt（含 fallback 开关）"
        else
            warn "下载 ImmortalWrt 界面失败，沿用 feeds 界面（会缺「备用服务器」）"
        fi
        if curl -fsSL --retry 2 --max-time 120 -o /tmp/imm-smartdns-luci/smartdns.po \
              "${IMM_BASE}/po/zh_Hans/smartdns.po" \
           && [ -s /tmp/imm-smartdns-luci/smartdns.po ] \
           && [ -d feeds/luci/applications/luci-app-smartdns/po/zh_Hans ]; then
            cp /tmp/imm-smartdns-luci/smartdns.po \
               feeds/luci/applications/luci-app-smartdns/po/zh_Hans/smartdns.po
            info "已同步中文翻译（含「备用服务器」）"
        fi
        rm -rf /tmp/imm-smartdns-luci
    fi
fi

# ------------------------------------------------------------ 4. OpenClash
if [ "$DIY_OPENCLASH" = 1 ]; then
    rm -rf package/OpenClash
    git clone --depth 1 https://github.com/vernesong/OpenClash.git package/OpenClash
    test -f package/OpenClash/luci-app-openclash/Makefile ||
        die "OpenClash 目录结构变了，找不到 luci-app-openclash/Makefile"
    # DEPENDS: +dnsmasq-full +bash +curl +ca-bundle +ip-full +ruby +ruby-yaml
    #          +kmod-tun +unzip +luci-compat
    force_pkg luci-app-openclash ruby ruby-yaml bash curl unzip ip-full luci-compat
    info "OpenClash 已就位（ruby 是 rootfs 体积大头，超 33648640 先砍它）"
fi

# ------------------------------------------------------------ 5. TurboACC
# --no-sfe：0.9.0 已有原生 flowtable 硬件加速，再叠 SFE 是抢同一条路径。
if [ "$DIY_TURBOACC" = 1 ]; then
    rm -rf package/turboacc
    curl -fsSL https://raw.githubusercontent.com/chenmozhijin/turboacc/luci/add_turboacc.sh \
        -o /tmp/add_turboacc.sh
    bash /tmp/add_turboacc.sh --no-sfe
    rm -f /tmp/add_turboacc.sh
    test -d package/turboacc || die "turboacc 装载失败（package/turboacc 不存在）"
    force_pkg luci-app-turboacc
    printf '%s\n' \
        'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_BBR_CCA=y' \
        'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_OFFLOADING=y' \
        'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_NFT_FULLCONE=y' \
        '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE is not set' \
        '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE_CM is not set' \
        '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE_DRV is not set' \
        >> "$TREE/.config"
    info "turboacc 已装载（BBR + flow offload + fullcone，不带 SFE）"

    # ---- 0.9.0 新增：firewall4 / netifd 补丁保护 -------------------------
    # sync-overlay.sh 现在会 mkdir -p + cp 4 个 host-patch 到 firewall4/netifd。
    # TurboACC 已经把 package/network/config/firewall4 换成 chenmozhijin 版，
    # 这些补丁的上下文可能对不上，编译 firewall4 时才报 patch 失败，很难定位。
    # 做法：给 sync-overlay.sh 注入幂等 guard，用 .diy-turboacc-active 标记跳过块。
    touch "$TREE/.diy-turboacc-active"
    python3 - "$REPO_ROOT/port/scripts/sync-overlay.sh" <<'PYEOF'
import sys
path = sys.argv[1]
s = open(path, encoding='utf-8').read()
if 'DIY-TURBOACC-GUARD' in s:
    print('ALREADY'); sys.exit(0)
lines = s.splitlines()
start = next((i for i, l in enumerate(lines)
              if 'mkdir -p "$TREE/package/network/config/firewall4/patches"' in l), None)
if start is None:
    print('NOBLOCK'); sys.exit(0)
# 块结束：120-netifd-interface-topology.patch 的 cp 目标行（cp 语句占两行）
end = next((i for i, l in enumerate(lines[start:], start)
            if '120-netifd-interface-topology.patch' in l and 'cp ' not in l), None)
if end is None:
    print('NOEND'); sys.exit(0)
lines.insert(start, 'if [ ! -e "$TREE/.diy-turboacc-active" ]; then  # DIY-TURBOACC-GUARD')
lines.insert(end + 2, 'fi  # DIY-TURBOACC-GUARD')
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('GUARDED')
PYEOF
    info "已给 sync-overlay.sh 加 TurboACC 补丁保护（跳过 4 条 firewall4/netifd patch cp）"
fi

# ------------------------------------------ 6. argon 主题：不要自己装
# 0.9.0 仍由 scripts/prepare_luci_feeds.sh 统一处理：
#   port/sources.lock.json 锁定的 jerrykuku commit → feeds/luci-theme-argon
#   → package/luci-theme-argon 软链接；再强制追加
#     luci-theme-argon / luci-i18n-argon-config-zh-cn / CONFIG_LUCI_LANG_zh_Hans
# build.sh 会校验这三个（+ luci-app-tyfza1-pon）在 defconfig 后仍为 y。
# 自己 git clone 出真实目录会让 prepare_luci_feeds.sh 直接 exit 1。
# 结论：argon 归上游，本脚本什么都不做。

# ------------------------------------------ 7. 可选：动态域名（ddns-scripts）
if [ "$DIY_DDNS" = 1 ]; then
    # 0.9.0 的 prepare_luci_feeds.sh 会按 .config 里的 =[ym] 自动 feeds install，
    # 但 DDNS 开关是之后才写入的，这里手动 install 一次（幂等）更稳。
    ./scripts/feeds install ddns-scripts ddns-scripts-cloudflare \
        luci-app-ddns ucode-mod-math 2>/dev/null || true
    force_pkg ddns-scripts ddns-scripts-cloudflare luci-app-ddns \
              luci-i18n-ddns-zh-cn curl resolveip ucode-mod-math
    info "DDNS（ddns-scripts + luci-app-ddns + cloudflare）已就位，不引入 Go 二进制"
fi

# ------------------------------------------------------------------ 8. 收尾
info "diy-part.sh 完成。接下来 build.sh → sync-overlay → prepare_luci_feeds → make defconfig"
cat <<'EOF'

提醒（0.9.0-beta 口径）：
  1) 源码树里不存在的包，make defconfig 会静默丢行、不报错。
     workflow 的 "Verify DIY packages actually built" 会在编译后核对
     smartdns / luci-app-smartdns / smartdns-ui / 无线包与 apk 产物。
  2) rootfs.squashfs 硬上限仍是 33648640 字节（image/Makefile 的
     tyfza1-rootfs-size）。0.9.0 内置包更多（BTF / SFTP / kmod-veth /
     kmod-sched-bpf / tcpdump 全量），比 0.8.2 更容易顶到上限。
     超了先砍 OpenClash 的 ruby，再砍 fullcone，或 DIY_MEM_SAVE=1。
  3) port/configs/tyfza1-compat.config 的 47 项 CONFIG_PACKAGE_*=y 是强制项：
     sync-overlay.sh 先删后写，build.sh 逐条校验。别在 .config 里挣扎。
  4) 0.9.0 的 package_release.sh 用 val.IMG_PREFIX 动态取名，
     旧版「对齐镜像命名」硬链接步骤已删除，不需要再做。
  5) 无线默认保留（DIY_WIRELESS=1）。=0 改的是 overlay 源的 image/Makefile
     和 99-tyfza1-platform-packages，且无法事后装回。
  6) 运行内存：512M / 可见约 442 MiB / Swap=0，clash ~105 MiB +
     smartdns ~19 MiB，MemAvailable ~181 MiB。不建 swap、不装 zram；
     无 swap 的唯一风险是 clash 涨上去被 OOM 先杀。
EOF
