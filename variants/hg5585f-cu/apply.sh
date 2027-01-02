#!/usr/bin/env bash
# ==============================================================================
# PonWrt HG5585F-CU (联通版) Clean Variant - build workspace preparation
#
# Run this from anywhere inside a fresh ponwrt-AN7581 checkout BEFORE compiling:
#   bash variants/hg5585f-cu/apply.sh
#
# What it does (only inside the current build workspace, never commits):
#   1. Removes Honk eBPF / Lucky / AWAvenue / Tailscale packages & overlay files,
#      the unused SideStore reflection rule, the Vantage dashboard files and the
#      Argon/Footstrap themes (Bootstrap + LxinWrt are kept).
#   2. Drops the firewall4 honk-ppe-offload-gate patch (other patches stay).
#   3. Cleans uci-defaults / sysupgrade.conf / tuning scripts of references to
#      those removed stacks, sets the default LAN IP to 192.168.0.1 and the
#      default LuCI theme to Bootstrap (LxinWrt stays selectable).
#   4. Removes Honk-only kernel modules and eBPF/BTF options from the configs,
#      plus redundant/legacy packages, and applies hardening overrides.
#   5. Adds dnsproxy + luci-app-wechatpush (tty228, pinned commit) + cpufreq to the config.
#   6. Patches include/image.mk so the image manifest is generated from the
#      per-device rootfs (includes device-only packages missing upstream).
#   7. Patches base-files default_postinst so ttyd / packet_steering /
#      airoha-irq-affinity / ponwrt-net-tune are not enabled in the image.
# ==============================================================================
set -euo pipefail

POSIX_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$POSIX_ROOT"
PY_ROOT="$POSIX_ROOT"
if command -v cygpath >/dev/null 2>&1; then
    PY_ROOT="$(cygpath -w "$POSIX_ROOT")"
fi

echo "=== [HG5585F-CU clean] Removing packages and overlay files ==="

# 1. Local packages (Honk eBPF transparent proxy / Lucky / shared daeuniverse lib)
rm -rf package/honk \
       package/luci-app-honk \
       package/luci-lib-daeuniverse \
       package/lucky \
       package/luci-app-lucky \
       package/luci-theme-footstrap

# 1b. lxinwrt theme: keep the theme selectable, but drop its standalone Dashboard
#     (menu entry admin/dashboard has order 1, so it becomes the default home
#     page; the view is styled for lxinwrt only and unreadable under Bootstrap).
#     Without it the home page is the standard Status -> Overview page.
rm -f package/luci-theme-lxinwrt/root/usr/share/luci/menu.d/luci-theme-lxinwrt.json \
      package/luci-theme-lxinwrt/root/usr/share/rpcd/acl.d/luci-theme-lxinwrt.json \
      package/luci-theme-lxinwrt/htdocs/luci-static/resources/view/lxinwrt/dashboard.js

# 2. Overlay files: Honk / Sing-Box helper scripts, AWAvenue rules, Tailscale init,
#    SideStore reflection rule, Vantage dashboard/theme files
rm -f files/usr/bin/sb \
      files/usr/bin/sb-bonk \
      files/usr/bin/sb-honk \
      files/usr/libexec/honk-ppe-gate.sh \
      files/usr/libexec/awavenue-ads.sh \
      files/etc/awavenue-whitelist.txt \
      files/etc/init.d/tailscale \
      files/etc/nftables.d/30-sidestore.nft \
      files/etc/config/vantage \
      files/etc/config/vantage_theme \
      files/usr/lib/lua/luci/i18n/vantage.zh-cn.lmo \
      files/usr/lib/lua/luci/i18n/vantage-theme.zh-cn.lmo \
      files/usr/share/luci/menu.d/luci-app-vantage.json \
      files/usr/share/rpcd/acl.d/luci-app-vantage.json \
      files/usr/share/rpcd/acl.d/luci-theme-vantage.json \
      files/usr/share/rpcd/ucode/luci.vantage \
      files/www/luci-static/resources/menu-vantage.js
rm -rf files/usr/share/awavenue \
       files/usr/share/ucode/luci/template/themes/vantage \
       files/www/luci-static/resources/vantage \
       files/www/luci-static/resources/vantage-theme \
       files/www/luci-static/resources/view/vantage \
       files/www/luci-static/vantage

# 3. firewall4: drop the honk PPE offload gate patch (004/007 still apply cleanly)
rm -f package/network/config/firewall4/patches/002-firewall4-add-honk-ppe-offload-gate.patch

# 4. WeChatPush: pinned tty228 commit (3.6.13+) instead of the older copy
#    bundled in the luci feed (3.6.12). Cloned into package/ so it wins over the
#    feed; customize.sh drops the feed copy right after `feeds install -a`.
#    Bump WP_COMMIT deliberately when upgrading; never track master implicitly.
WP_REPO="https://github.com/tty228/luci-app-wechatpush.git"
WP_COMMIT="e7d4d49b14f3755039cc236130afa7cfc65b1e09"
if [ "${HG5585F_CU_SKIP_WECHATPUSH:-0}" != "1" ]; then
    echo "=== [HG5585F-CU clean] Fetching luci-app-wechatpush (pinned ${WP_COMMIT}) ==="
    wp_ok=0
    for attempt in 1 2 3; do
        rm -rf package/luci-app-wechatpush
        mkdir -p package/luci-app-wechatpush
        if git -C package/luci-app-wechatpush init -q && \
           git -C package/luci-app-wechatpush fetch --depth 1 "$WP_REPO" "$WP_COMMIT" && \
           git -C package/luci-app-wechatpush checkout -q FETCH_HEAD; then
            wp_ok=1
            break
        fi
        sleep 3
    done
    if [ "$wp_ok" != "1" ] || [ ! -f package/luci-app-wechatpush/Makefile ]; then
        echo "::error title=apply.sh::failed to fetch tty228/luci-app-wechatpush@${WP_COMMIT}"
        exit 1
    fi
    rm -rf package/luci-app-wechatpush/.github
    echo "--> luci-app-wechatpush $(grep -m1 '^PKG_VERSION:=' package/luci-app-wechatpush/Makefile || true) @ ${WP_COMMIT}"
fi

echo "=== [HG5585F-CU clean] Patching shared config/scripts in workspace ==="

PY_LOG="$(mktemp)"
if ! python3 - "$PY_ROOT" >"$PY_LOG" 2>&1 <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])

def read_text(p):
    """Read text keeping line endings untouched (Path.read_text newline= needs py3.13)."""
    with open(p, "r", encoding="utf-8", newline="") as fh:
        return fh.read()

def read(rel):
    return read_text(root / rel)

def write(rel, txt):
    (root / rel).write_text(txt, encoding="utf-8", newline="")

def sub(rel, old, new):
    """Replace exactly one occurrence; idempotent on re-run; fail otherwise."""
    p = root / rel
    t = read_text(p)
    n = t.count(old)
    if n == 1:
        p.write_text(t.replace(old, new, 1), encoding="utf-8", newline="")
    elif n == 0:
        if new == "" or new in t:
            return
        raise SystemExit(f"[ERROR] anchor missing in {rel}: {old[:90]!r}")
    else:
        raise SystemExit(f"[ERROR] anchor count={n} in {rel}: {old[:90]!r}")

def resub(rel, pattern, new, flags=re.S):
    p = root / rel
    t = read_text(p)
    t2, n = re.subn(pattern, new, t, count=1, flags=flags)
    if n == 1:
        p.write_text(t2, encoding="utf-8", newline="")
    elif not re.search(pattern, t, flags=flags):
        # already removed -> ok only if a marker of the replacement exists (caller ensures)
        pass
    else:
        raise SystemExit(f"[ERROR] regex failed in {rel}: {pattern[:80]!r}")

# ---------------------------------------------------------------------------
# files/etc/uci-defaults/99-custom-settings
# ---------------------------------------------------------------------------
f = "files/etc/uci-defaults/99-custom-settings"

# 0. Default LAN IP -> 192.168.0.1 (only when still stock 192.168.1.1)
if "# 0. 默认 LAN 地址设为 192.168.0.1" not in read_text(root / f):
    sub(f,
        "#!/bin/sh\n\n# 1. 基础网络调优",
        "#!/bin/sh\n\n"
        "# 0. 默认 LAN 地址设为 192.168.0.1（仅当仍为出厂默认 192.168.1.1 时生效，保留升级用户自定义）\n"
        "CUR_LAN_IP=\"$(uci -q get network.lan.ipaddr | cut -d/ -f1)\"\n"
        "if [ -z \"$CUR_LAN_IP\" ] || [ \"$CUR_LAN_IP\" = \"192.168.1.1\" ]; then\n"
        "    uci -q set network.lan.ipaddr='192.168.0.1/24'\n"
        "    uci -q delete network.lan.netmask 2>/dev/null || true\n"
        "    uci -q commit network\n"
        "fi\n\n"
        "# 1. 基础网络调优")

# 1.1 firewall defaults: keep FullCone NAT enabled (matches the reference device),
#     drop the honk_ppe_gate include.
sub(f,
    "# 1.1 默认全开启 Firewall4 硬件流卸载、关闭 FullCone 与原生 mtu_fix，并接入 Honk/PPE 精确门控",
    "# 1.1 默认开启 Firewall4 硬件流卸载与 FullCone NAT（关闭原生 mtu_fix）")

sub(f,
    "set firewall.@defaults[0].fullcone='0'\n"
    "set firewall.honk_ppe_gate=include\n"
    "set firewall.honk_ppe_gate.type='script'\n"
    "set firewall.honk_ppe_gate.path='/usr/libexec/honk-ppe-gate.sh'\n"
    "set firewall.honk_ppe_gate.fw4_compatible='1'\n"
    "set firewall.honk_ppe_gate.enabled='1'\n"
    "commit firewall",
    "set firewall.@defaults[0].fullcone='1'\n"
    "commit firewall")

if "delete firewall.honk_ppe_gate" not in read_text(root / f):
    sub(f,
        "uci -q delete firewall.proxy_wan 2>/dev/null || true\n",
        "uci -q delete firewall.proxy_wan 2>/dev/null || true\n"
        "uci -q delete firewall.honk_ppe_gate 2>/dev/null || true\n")

# 1.2 Themes: upstream (06477a6+) defaults to LxinWrt and registers Vantage.
#     Variant keeps LxinWrt selectable, drops Vantage/Argon, defaults to Bootstrap.
sub(f,
    "# 1.2 预置 LuCI 默认主题为 LxinWrt（零后台进程；平滑迁移旧 MaoFan 配置并保留 Vantage 可选）、提升 uhttpd 并发，并按需启用 HTTPS 监听（保持非强制跳转以兼容自定义 HTTP 端口）\n",
    "# 1.2 预置 LuCI 默认主题为 Bootstrap（保留 LxinWrt 可选，移除 Vantage/Argon）、提升 uhttpd 并发，并按需启用 HTTPS 监听（保持非强制跳转以兼容自定义 HTTP 端口）\n")
sub(f,
    "set luci.themes.Vantage='/luci-static/vantage'\n"
    "set luci.themes.LxinWrt='/luci-static/lxinwrt'\n"
    "delete luci.themes.Maofan\n"
    "UCIEOF\n"
    "if [ -z \"$cur_theme\" ] || [ \"$cur_theme\" = \"/luci-static/maofan\" ] || [ \"$cur_theme\" = \"/luci-static/bootstrap\" ]; then\n"
    "    uci -q set luci.main.mediaurlbase='/luci-static/lxinwrt'\n"
    "fi\n",
    "set luci.themes.LxinWrt='/luci-static/lxinwrt'\n"
    "delete luci.themes.Maofan\n"
    "delete luci.themes.Vantage\n"
    "delete luci.themes.Argon\n"
    "UCIEOF\n"
    "case \"$cur_theme\" in\n"
    "    \"\"|/luci-static/maofan|/luci-static/argon|/luci-static/vantage)\n"
    "        uci -q set luci.main.mediaurlbase='/luci-static/bootstrap'\n"
    "        ;;\n"
    "esac\n")

# 1.3 Legacy IPTV preset (pon0.45 / pon0.50 bridge + 169.254.50.2 interface and
#     the matching firewall zone/rules) does not match the real OLT VLANs
#     (41/43/46) and clashes with the PonWrt LuCI IPTV page (VLAN 43 ->
#     ct-iptv-svc + br-iptv, managed by iptv-apply). Replace the preset with a
#     cleanup of the legacy sections so upgraded devices drop them too.
p = root / f
t = read_text(p)
if "# 1.3 清理旧版 IPTV 预设" not in t:
    m = re.search(
        r"# 1\.3 预置单线复用异 VLAN IPTV 桥接与端口隔离.*?"
        r"set firewall\.allow_iptv_mcast\.target='ACCEPT'\ncommit firewall\nUCIEOF\nfi\n\n",
        t,
        flags=re.S,
    )
    if not m:
        raise SystemExit("[ERROR] 1.3 IPTV preset block not found in 99-custom-settings")
    cleanup = (
        "# 1.3 清理旧版 IPTV 预设（pon0.45/pon0.50 网桥与 iptv 防火墙 zone），IPTV 现由 PonWrt LuCI IPTV 页面按需生成\n"
        "_iptv_legacy=0\n"
        "if [ \"$(uci -q get network.pon0_45.device)\" = \"pon0.45\" ]; then\n"
        "    uci -q delete network.pon0_45 && _iptv_legacy=1\n"
        "fi\n"
        "if [ \"$(uci -q get network.pon0_50.device)\" = \"pon0.50\" ]; then\n"
        "    uci -q delete network.pon0_50 && _iptv_legacy=1\n"
        "fi\n"
        "if [ \"$(uci -q get network.br_iptv.name)\" = \"br-iptv\" ]; then\n"
        "    uci -q delete network.br_iptv && _iptv_legacy=1\n"
        "fi\n"
        "if [ \"$(uci -q get network.iptv.device)\" = \"br-iptv\" ] && [ \"$(uci -q get network.iptv.ipaddr)\" = \"169.254.50.2\" ]; then\n"
        "    uci -q delete network.iptv && _iptv_legacy=1\n"
        "fi\n"
        "if [ \"$_iptv_legacy\" = \"1\" ]; then uci -q commit network; fi\n"
        "_fw_legacy=0\n"
        "if [ \"$(uci -q get firewall.iptv.name)\" = \"iptv\" ] && [ \"$(uci -q get firewall.iptv.network)\" = \"iptv\" ]; then\n"
        "    uci -q delete firewall.iptv && _fw_legacy=1\n"
        "fi\n"
        "if [ \"$(uci -q get firewall.allow_iptv_igmp.src)\" = \"iptv\" ]; then\n"
        "    uci -q delete firewall.allow_iptv_igmp && _fw_legacy=1\n"
        "fi\n"
        "if [ \"$(uci -q get firewall.allow_iptv_mcast.src)\" = \"iptv\" ]; then\n"
        "    uci -q delete firewall.allow_iptv_mcast && _fw_legacy=1\n"
        "fi\n"
        "if [ \"$_fw_legacy\" = \"1\" ]; then uci -q commit firewall; fi\n\n"
    )
    t = t[:m.start()] + cleanup + t[m.end():]
    p.write_text(t, encoding="utf-8", newline="")

# 2. rtp2httpd preset: seed only the stock config (anonymous instance), keep it
#    disabled by default and never overwrite an existing rtp2httpd.main section
#    (preserves user settings such as enabled/upstream_interface_multicast).
sub(f,
    "# 2. 预置 rtp2httpd 高性能组播/RTSP/FCC 代理参数\n"
    "if [ -f /etc/config/rtp2httpd ]; then\n"
    "    uci -q delete rtp2httpd.@rtp2httpd[0]\n"
    "    uci -q delete rtp2httpd.@instance[0]\n"
    "    uci -q batch <<'UCIEOF'\n"
    "set rtp2httpd.main=instance\n"
    "set rtp2httpd.main.enabled='1'\n",
    "# 2. 预置 rtp2httpd 高性能组播/RTSP/FCC 代理参数（仅首次生成；默认停用，已有 main 段则保留用户设置）\n"
    "if [ -f /etc/config/rtp2httpd ] && [ -z \"$(uci -q get rtp2httpd.main)\" ]; then\n"
    "    uci -q delete rtp2httpd.@rtp2httpd[0]\n"
    "    uci -q delete rtp2httpd.@instance[0]\n"
    "    uci -q batch <<'UCIEOF'\n"
    "set rtp2httpd.main=instance\n"
    "set rtp2httpd.main.enabled='0'\n")

# 3. Tailscale default-off block -> removed entirely
sub(f,
    "# 3. Tailscale 默认关闭且不开机自启（保留完整核心与 LuCI 入口，已登录配置的升级设备保持原状；抑制 stderr 刷屏）\n"
    "if [ -f /etc/config/tailscale ]; then\n"
    "    uci -q set tailscale.settings.log_stderr='0'\n"
    "    if [ ! -s /etc/tailscale/tailscaled.state ]; then\n"
    "        uci -q set tailscale.settings.service_enabled='0'\n"
    "    fi\n"
    "    uci -q commit tailscale\n"
    "fi\n"
    "if [ -x /etc/init.d/tailscale ] && [ ! -s /etc/tailscale/tailscaled.state ]; then\n"
    "    /etc/init.d/tailscale disable 2>/dev/null || true\n"
    "    /etc/init.d/tailscale stop 2>/dev/null || true\n"
    "fi\n\n",
    "")

# 4. honk config dir / chmod targets
sub(f,
    "# 4. 代理与网络配置目录预置、赋予统一调优与门控脚本权限并清理旧冲突脚本残留\n"
    "mkdir -p /etc/honk\n",
    "# 4. 网络配置目录预置、赋予统一调优脚本权限并清理旧冲突脚本残留\n")

sub(f,
    "/usr/libexec/ponwrt-net-tuning.sh /usr/libexec/honk-ppe-gate.sh /usr/libexec/awavenue-ads.sh /etc/hotplug.d/net/98-ponwrt-net",
    "/usr/libexec/ponwrt-net-tuning.sh /etc/hotplug.d/net/98-ponwrt-net")

# 9. sysupgrade keep list: drop honk / tailscale / awavenue entries
sub(f,
    "# 9. 烽火 (FiberHome) PON 认证与代理配置跨版本升级自动保护机制",
    "# 9. 烽火 (FiberHome) PON 认证配置跨版本升级自动保护机制")

sub(f,
    'for path in "/usr/bin/honk" "/usr/bin/honk-core" "/etc/honk" "/etc/config/honk" "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt" "/etc/tailscale" "/etc/nftables.d/30-sidestore.nft" "/etc/awavenue-whitelist.txt" "/etc/awavenue-ads.disabled" "/etc/dnsmasq.d/90-awavenue-ads.conf"; do',
    'for path in "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt"; do')

# 9b. Clean stale entries that older firmware wrote into /etc/sysupgrade.conf
#     (self-preserved PON scripts, removed honk/tailscale/awavenue/sidestore
#     paths), delete the stale sidestore nft rule restored from an old backup,
#     and re-sync the PON scripts with the freshly flashed /rom copies (the old
#     backup tar overwrites them once during sysupgrade).
if "# 9b. 清理 sysupgrade.conf 中旧版残留条目" not in read_text(root / f):
    sub(f,
        'for path in "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt"; do\n',
        "# 9b. 清理 sysupgrade.conf 中旧版残留条目（脚本自保留、已移除组件），并修正被旧备份还原的文件\n"
        "sed -i -e '/^\\/usr\\/sbin\\/backup-fiberhome-pon\\.sh$/d' \\\n"
        "       -e '/^\\/usr\\/sbin\\/restore-fiberhome-pon\\.sh$/d' \\\n"
        "       -e '/^\\/etc\\/nftables\\.d\\/30-sidestore\\.nft$/d' \\\n"
        "       -e '/^\\/usr\\/bin\\/honk$/d' -e '/^\\/usr\\/bin\\/honk-core$/d' \\\n"
        "       -e '/^\\/etc\\/honk$/d' -e '/^\\/etc\\/config\\/honk$/d' \\\n"
        "       -e '/^\\/etc\\/tailscale$/d' \\\n"
        "       -e '/^\\/etc\\/awavenue-whitelist\\.txt$/d' \\\n"
        "       -e '/^\\/etc\\/awavenue-ads\\.disabled$/d' \\\n"
        "       -e '/^\\/etc\\/dnsmasq\\.d\\/90-awavenue-ads\\.conf$/d' \\\n"
        "       \"$SYSUPGRADE_CONF\" 2>/dev/null || true\n"
        "rm -f /etc/nftables.d/30-sidestore.nft 2>/dev/null || true\n"
        "for _pon_script in backup-fiberhome-pon.sh restore-fiberhome-pon.sh; do\n"
        "    if [ -f \"/rom/usr/sbin/$_pon_script\" ] && ! cmp -s \"/rom/usr/sbin/$_pon_script\" \"/usr/sbin/$_pon_script\" 2>/dev/null; then\n"
        "        cp -f \"/rom/usr/sbin/$_pon_script\" \"/usr/sbin/$_pon_script\" 2>/dev/null || true\n"
        "        chmod 755 \"/usr/sbin/$_pon_script\" 2>/dev/null || true\n"
        "    fi\n"
        "done\n"
        'for path in "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt"; do\n')

# 9c. Keep /etc/iptv.nft across sysupgrade and regenerate it when missing.
#     The PonWrt IPTV page (iptv-apply) generates /etc/iptv.nft at runtime, so
#     it is not in the image; with preserve_config=1 it also skips rebuilding
#     it, so after an upgrade the firewall.luci_iptv include pointed to a
#     missing file ("specifies unreachable path '/etc/iptv.nft'"). Add it to
#     sysupgrade.conf and, if it is still missing while an IPTV bridge is
#     configured, rebuild the bridge filter from the current config (including
#     the output chain that keeps the router's own IGMP off the OLT).
if "# 9c. 保护 IPTV 桥接过滤规则" not in read_text(root / f):
    sub(f,
        'for path in "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt"; do\n',
        "# 9c. 保护 IPTV 桥接过滤规则 /etc/iptv.nft：纳入 sysupgrade 保留，丢失时按当前配置补回（preserve_config=1 时 iptv-apply 不会重建）\n"
        "if ! grep -q \"^/etc/iptv\\\\.nft$\" \"$SYSUPGRADE_CONF\" 2>/dev/null; then\n"
        "    echo \"/etc/iptv.nft\" >> \"$SYSUPGRADE_CONF\"\n"
        "fi\n"
        "if [ ! -s /etc/iptv.nft ] && [ -n \"$(uci -q get network.luci_iptv_bridge)\" ]; then\n"
        "    _iptv_lan=\"$(uci -q get iptv.config.lan_port)\"\n"
        "    [ -n \"$_iptv_lan\" ] || _iptv_lan=\"lan4\"\n"
        "    _iptv_ip=\"$(uci -q get network.luci_iptv.ipaddr)\"\n"
        "    _iptv_ip=\"${_iptv_ip%%/*}\"\n"
        "    {\n"
        "        echo \"# Flush the table so repeated firewall reloads use the current rules.\"\n"
        "        echo \"table bridge iptv\"\n"
        "        echo \"flush table bridge iptv\"\n"
        "        echo \"\"\n"
        "        echo \"table bridge iptv {\"\n"
        "        echo \"    chain iptv_forward {\"\n"
        "        echo \"        iifname \\\"$_iptv_lan\\\" oifname \\\"ct-iptv-svc\\\" counter accept\"\n"
        "        echo \"        iifname \\\"ct-iptv-svc\\\" oifname \\\"$_iptv_lan\\\" counter accept\"\n"
        "        echo \"        counter drop comment \\\"drop-other-iptv-bridge-traffic\\\"\"\n"
        "        echo \"    }\"\n"
        "        if [ -n \"$_iptv_ip\" ]; then\n"
        "            echo \"\"\n"
        "            echo \"    chain output {\"\n"
        "            echo \"        type filter hook output priority filter; policy accept;\"\n"
        "            echo \"        ip protocol igmp ip saddr $_iptv_ip counter drop comment \\\"keep-router-igmp-local\\\"\"\n"
        "            echo \"    }\"\n"
        "        fi\n"
        "        echo \"\"\n"
        "        echo \"    chain forward {\"\n"
        "        echo \"        type filter hook forward priority filter; policy accept;\"\n"
        "        echo \"        meta ibrname \\\"br-iptv\\\" jump iptv_forward\"\n"
        "        echo \"    }\"\n"
        "        echo \"}\"\n"
        "    } > /etc/iptv.nft\n"
        "    chmod 0644 /etc/iptv.nft\n"
        "    nft -c -f /etc/iptv.nft >/dev/null 2>&1 || rm -f /etc/iptv.nft\n"
        "fi\n"
        'for path in "/etc/config/pon" "/etc/fiberhome_pon_backup.uci" "/etc/fiberhome_pon_info.txt"; do\n')

# 8. dnsmasq default syslog logging + no /root/.wgetrc hsts override (variant:
#    dnsmasq logs stay useful for troubleshooting; wget-ssl is not installed)
sub(f,
    "# 8. QWRT 经典性能调优：iperf3 测速绑定 Core 3、wget 证书防抖、dnsmasq 降噪\n",
    "# 8. QWRT 经典性能调优：iperf3 测速绑定 Core 3（保留 dnsmasq 默认 syslog 日志）\n")
sub(f,
    "echo 'hsts=0' > /root/.wgetrc\n"
    "sed -i '/log-facility/d' /etc/dnsmasq.conf 2>/dev/null\n"
    "echo \"log-facility=/dev/null\" >> /etc/dnsmasq.conf\n",
    "")

# 8b. Clean the stale log-facility=/dev/null line that older builds wrote into
#     /etc/dnsmasq.conf (a conffile, so sysupgrade keeps it on upgraded devices).
if "# 8b." not in read_text(root / f):
    sub(f,
        "# 8. QWRT 经典性能调优：iperf3 测速绑定 Core 3（保留 dnsmasq 默认 syslog 日志）\n",
        "# 8. QWRT 经典性能调优：iperf3 测速绑定 Core 3（保留 dnsmasq 默认 syslog 日志）\n"
        "# 8b. 清理旧固件写入 /etc/dnsmasq.conf 的 log-facility=/dev/null（conffile 升级会保留）\n"
        "sed -i '/^log-facility=\\/dev\\/null$/d' /etc/dnsmasq.conf 2>/dev/null || true\n")

# 15. Dropbear DirectInterface override (was only for Tailscale SSH) -> remove block
sub(f,
    "# 15. 移除 Dropbear 物理网口硬绑定 (-l br-lan)，允许经 Tailscale (tailscale0) 等受信任 VPN 接口直连 SSH（wan 与 iptv 仍由 fw4 默认拒绝）\n"
    "if uci -q get dropbear.main.DirectInterface >/dev/null 2>&1; then\n"
    "    uci -q delete dropbear.main.DirectInterface\n"
    "    uci -q delete dropbear.main._direct\n"
    "    uci -q commit dropbear\n"
    "fi\n\n",
    "")

# 17. AWAvenue ad-rules block -> remove (from marker up to exit 0)
p = root / f
t = read_text(p)
if "# 17. 轻量 DNS 去广告" in t:
    t2, n = re.subn(
        r"\n# 17\. 轻量 DNS 去广告.*?\nfi\n(?=\nexit 0\n)",
        "",
        t,
        count=1,
        flags=re.S,
    )
    if n != 1:
        raise SystemExit("[ERROR] failed to remove AWAvenue block")
    p.write_text(t2, encoding="utf-8", newline="")

# 15b. Keep Dropbear bound to lan (default config already ships
#      _direct='1' + DirectInterface='lan'; restore them on devices where an
#      old build removed both, so LuCI's "Bind to Interface" switch matches)
t = read_text(p)
if "# 15b. 绑定 Dropbear 到 lan" not in t:
    idx = t.rfind("\nexit 0")
    if idx == -1:
        raise SystemExit("[ERROR] exit 0 anchor missing in 99-custom-settings")
    t = t[:idx] + (
        "\n# 15b. 绑定 Dropbear 到 lan（默认配置已含 _direct='1' 与 DirectInterface='lan'，升级设备若被删则补回）\n"
        "if uci -q get dropbear.main >/dev/null 2>&1; then\n"
        "    if [ -z \"$(uci -q get dropbear.main.DirectInterface)\" ] || [ \"$(uci -q get dropbear.main._direct)\" != \"1\" ] || [ -n \"$(uci -q get dropbear.main.Interface)\" ]; then\n"
        "        uci -q set dropbear.main.DirectInterface='lan'\n"
        "        uci -q set dropbear.main._direct='1'\n"
        "        uci -q delete dropbear.main.Interface 2>/dev/null || true\n"
        "        uci -q commit dropbear\n"
        "    fi\n"
        "fi\n"
    ) + t[idx:]
    p.write_text(t, encoding="utf-8", newline="")

# 12/13. NTP: keep ntpd as a client only (the device has no RTC and must keep
#        syncing its own clock), stop serving LAN clients (enable_server=0
#        drops the -l flag in sysntpd) and replace the Redirect-NTP rule with
#        a cleanup.  Upgraded devices keep /etc/config/firewall, and a leftover
#        redirect would DNAT LAN NTP queries to a closed port 123.
sub(f,
    "# 12. 预置中国标准时间 (Asia/Shanghai)、512KB 日志缓冲与启用本地 NTP Server (配合 ntp_redirect 消除黑洞)\n",
    "# 12. 预置中国标准时间 (Asia/Shanghai)、512KB 日志缓冲（仅作 NTP 客户端，不提供 NTP 服务）\n")
sub(f,
    "set system.ntp.enable_server='1'\n",
    "set system.ntp.enable_server='0'\n")
resub(f,
    r"# 13\. 强制重定向局域网 NTP \(UDP 123\) 请求至路由器本地已开启监听的 NTP 服务\n"
    r"if \[ -z \"\$\(uci -q get firewall\.ntp_redirect\)\" \]; then\n"
    r".*?\nfi\n",
    "# 13. 清理旧版 NTP 重定向规则（路由器不再提供 NTP 服务；升级设备保留旧 firewall 配置，不删会让 LAN 客户端 NTP 被 DNAT 到未监听的 123 端口）\n"
    "if uci -q get firewall.ntp_redirect >/dev/null 2>&1; then\n"
    "    uci -q delete firewall.ntp_redirect\n"
    "    uci -q commit firewall\n"
    "fi\n")

# ---------------------------------------------------------------------------
# files/etc/sysupgrade.conf
# ---------------------------------------------------------------------------
p = root / "files/etc/sysupgrade.conf"
lines = read_text(p).splitlines(keepends=True)
drop = {
    "/usr/bin/honk", "/usr/bin/honk-core", "/etc/honk", "/etc/config/honk",
    "/etc/tailscale", "/etc/nftables.d/30-sidestore.nft",
    "/etc/awavenue-whitelist.txt", "/etc/awavenue-ads.disabled",
    "/etc/dnsmasq.d/90-awavenue-ads.conf",
}
new_lines = [ln for ln in lines if ln.strip() not in drop]
if "/etc/iptv.nft" not in [ln.strip() for ln in new_lines]:
    if new_lines and not new_lines[-1].endswith("\n"):
        new_lines[-1] += "\n"
    new_lines.append("/etc/iptv.nft\n")
if new_lines != lines:
    p.write_text("".join(new_lines), encoding="utf-8", newline="")

# ---------------------------------------------------------------------------
# files/usr/libexec/ponwrt-net-tuning.sh
# ---------------------------------------------------------------------------
f = "files/usr/libexec/ponwrt-net-tuning.sh"
sub(f,
    "# PonWrt (Airoha AN7581) 单一网络调优配置源（对齐 Telegram 原版 + Honk/IPTV 兼容）",
    "# PonWrt (Airoha AN7581) 单一网络调优配置源（对齐 Telegram 原版 + IPTV 兼容）")
sub(f,
    "        eth0|pon0|lan1|lan2|lan3|lan4|phy0-ap0|pppoe-wan|dae0|pon0.*|br-iptv|tailscale0|br-lan)",
    "        eth0|pon0|lan1|lan2|lan3|lan4|phy0-ap0|pppoe-wan|pon0.*|br-iptv|br-lan)")
sub(f,
    "        tailscale0)\n"
    "            ethtool -K tailscale0 rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true\n"
    "            ;;\n",
    "")
sub(f,
    "（256MB->2MB, 512MB->4MB 保 IPTV & 防 Honk ZRAM 抖动, 1GB+->8MB）",
    "（256MB->2MB, 512MB->4MB 保 IPTV & 防 ZRAM 抖动, 1GB+->8MB）")

p = root / f
t = read_text(p)
if "# 先确保 cgroup v2 memory 控制器" in t:
    t2, n = re.subn(
        r"\n# 先确保 cgroup v2 memory 控制器.*?(?=\nexit 0\b)",
        "",
        t,
        count=1,
        flags=re.S,
    )
    if n != 1:
        raise SystemExit("[ERROR] failed to remove cgroup/tailscale/honk block")
    p.write_text(t2, encoding="utf-8", newline="")

# ---------------------------------------------------------------------------
# hotplug / hwqos / rc.local cosmetic + tailscale references
# ---------------------------------------------------------------------------
sub("files/etc/hotplug.d/iface/98-ponwrt-tuning",
    "    lan|wan|tailscale)", "    lan|wan)")
sub("files/etc/rc.local",
    "# 统一委托给单一幂等调优脚本（避免与 sysctl.d / hotplug / honk-ppe-gate 互踩）",
    "# 统一委托给单一幂等调优脚本（避免与 sysctl.d / hotplug 互踩）")
sub("files/etc/config/airoha_hwqos",
    "\toption prio5_dport '22 3389 41641'",
    "\toption prio5_dport '22 3389'")
# hwqos script fallback default must match the UCI default above
sub("files/usr/libexec/airoha-hwqos.sh",
    'config_get p5_raw main prio5_dport "22 3389 41641"',
    'config_get p5_raw main prio5_dport "22 3389"')
sub("files/usr/libexec/airoha-hwqos.sh",
    'config_get p5_cfg main prio5_dport "22 3389 41641"',
    'config_get p5_cfg main prio5_dport "22 3389"')

# backup-fiberhome-pon.sh: keep the plaintext LOID/SN memo root-only (0600)
f_bak = "files/usr/sbin/backup-fiberhome-pon.sh"
if "umask 077" not in read_text(root / f_bak):
    sub(f_bak,
        'PON_CONF="/etc/config/pon"\n',
        'umask 077\n\nPON_CONF="/etc/config/pon"\n')
sub(f_bak,
    'INFO\n\n# 将烽火配置文件写入 sysupgrade.conf',
    'INFO\nchmod 600 "$INFO_FILE"\n\n# 将烽火配置文件写入 sysupgrade.conf')
# Only keep the data files across upgrades; the scripts themselves belong to
# the firmware and must be updated by the new image (keeping old copies in
# sysupgrade.conf would overwrite the new firmware's scripts after upgrade).
sub(f_bak,
    'for path in "$PON_CONF" "$BACKUP_FILE" "$INFO_FILE" "/usr/sbin/backup-fiberhome-pon.sh" "/usr/sbin/restore-fiberhome-pon.sh"; do',
    'for path in "$PON_CONF" "$BACKUP_FILE" "$INFO_FILE"; do')

# 50-fw4-bridge-reload: skip when firewall is disabled / flow offloading is off,
# and detach stdin/stdout/stderr like fw4-offload-check.sh does.
f_br = "files/etc/hotplug.d/net/50-fw4-bridge-reload"
if "flow_offloading" not in read_text(root / f_br):
    sub(f_br,
        'nft list flowtable bridge fw4 fb 2>/dev/null | grep -qw "\\"${DEVICENAME}\\"" && exit 0\n\n(\n',
        '/etc/init.d/firewall enabled 2>/dev/null || exit 0\n'
        '[ "$(uci -q get firewall.@defaults[0].flow_offloading)" = "1" ] || exit 0\n\n'
        'nft list flowtable bridge fw4 fb 2>/dev/null | grep -qw "\\"${DEVICENAME}\\"" && exit 0\n\n(\n')
sub(f_br,
    '\t/etc/init.d/firewall reload >/dev/null 2>&1\n) &\n',
    '\t/etc/init.d/firewall reload >/dev/null 2>&1\n) </dev/null >/dev/null 2>&1 &\n')

# ---------------------------------------------------------------------------
# Generate variant configs from upstream configs at build time.
# This keeps following upstream easier: upstream config changes are picked up
# automatically and only our explicit removals/overrides are applied here.
# ---------------------------------------------------------------------------
outdir = root / "variants/hg5585f-cu/.build"
outdir.mkdir(parents=True, exist_ok=True)

REMOVED_PKGS = {
    # Honk eBPF transparent proxy & its dedicated deps
    "honk", "luci-app-honk", "luci-i18n-honk-zh-cn",
    "luci-lib-daeuniverse", "luci-i18n-daeuniverse-zh-cn",
    "v2ray-geoip", "v2ray-geosite",
    "kmod-nft-tproxy", "kmod-nft-socket", "kmod-tun", "kmod-inet-diag",
    "kmod-veth", "kmod-dummy", "kmod-sched-bpf", "bpftool-minimal",
    "kmod-nfnetlink-queue", "kmod-nft-queue", "kmod-ipt-nfqueue",
    # Lucky
    "lucky", "luci-app-lucky", "luci-i18n-lucky-zh-cn",
    # Tailscale
    "tailscale", "luci-app-tailscale-community",
    "luci-i18n-tailscale-community-zh-cn",
    # Themes: keep luci-theme-bootstrap + luci-theme-lxinwrt only
    "luci-theme-argon", "luci-app-argon-config", "luci-i18n-argon-config-zh-cn",
    "luci-theme-footstrap", "luci-theme-maofan",
    "luci-app-maofan", "maofan-data", "maofan-stun",
    # Redundant / replaced / legacy packages
    "ethtool",                       # ethtool-full (VARIANT full) is kept; the tiny variant CONFLICTS with it
    "msd_lite", "luci-app-msd_lite", "luci-i18n-msd_lite-zh-cn",
    "yq",                            # only used by Nikki (not shipped)
    "wget-ssl",                      # curl covers ddns-scripts-cloudflare + wechatpush
    "luci-app-diskman", "luci-i18n-diskman-zh-cn",
    "kmod-crypto-des",               # weak cipher, no consumer left in this variant
    "kmod-crypto-user",
    "kmod-mtd-rw",                   # writing read-only MTD (bootloader/factory) is not needed
    "dnsmasq_full_tftp",             # dnsmasq-full sub-options (TFTP server / authoritative DNS)
    "dnsmasq_full_auth",
}
# Explicit symbol overrides (applied to the generated device config after filtering).
OVERRIDES = {
    # Dropbear hardening. DirectInterface='lan' is already the ImmortalWrt default
    # (99-custom-settings 15b restores it on upgraded devices).
    "CONFIG_DROPBEAR_LEGACY_COMPAT": "n",       # drops 3DES/SHA1/DSS/DH-group1 legacy algos
    "CONFIG_DROPBEAR_SVR_AGENTFWD": "n",
    "CONFIG_DROPBEAR_SVR_REMOTETCPFWD": "n",
    "CONFIG_DROPBEAR_AUTH_TIMEOUT": "60",
    "CONFIG_DROPBEAR_MAX_AUTH_TRIES": "3",
    # Toolchain hardening: strong stack protector (kernel + userland) and FORTIFY level 2.
    # NOTE: CONFIG_KERNEL_STACKPROTECTOR / KERNEL_STACKPROTECTOR_STRONG are derived
    # symbols; the real selectors are the KERNEL_CC_STACKPROTECTOR_* choice below.
    "CONFIG_PKG_CC_STACKPROTECTOR_REGULAR": "n",
    "CONFIG_PKG_CC_STACKPROTECTOR_STRONG": "y",
    "CONFIG_KERNEL_CC_STACKPROTECTOR_REGULAR": "n",
    "CONFIG_KERNEL_CC_STACKPROTECTOR_STRONG": "y",
    "CONFIG_PKG_FORTIFY_SOURCE_1": "n",
    "CONFIG_PKG_FORTIFY_SOURCE_2": "y",
    # Full ASLR PIE for every package (REGULAR only covers packages that opt in
    # via PKG_ASLR_PIE_REGULAR:=1; packages can still opt out with PKG_ASLR_PIE:=0)
    "CONFIG_PKG_ASLR_PIE_REGULAR": "n",
    "CONFIG_PKG_ASLR_PIE_ALL": "y",
}
REMOVED_KERNEL_OPTS = {
    "CONFIG_KERNEL_DEBUG_INFO", "CONFIG_KERNEL_DEBUG_INFO_BTF",
    "CONFIG_KERNEL_DEBUG_INFO_BTF_MODULES", "CONFIG_KERNEL_MODULE_ALLOW_BTF_MISMATCH",
    "CONFIG_KERNEL_KPROBES", "CONFIG_KERNEL_BPF_EVENTS",
}
pkg_re = re.compile(r"^CONFIG_PACKAGE_(" + "|".join(re.escape(p) for p in sorted(REMOVED_PKGS, key=len, reverse=True)) + r")=(y|m)\s*$")
kopt_re = re.compile(r"^(" + "|".join(re.escape(o) for o in sorted(REMOVED_KERNEL_OPTS)) + r")=y\s*$")

def filter_removed(t):
    out = []
    for ln in t.splitlines(keepends=True):
        s = ln.rstrip("\r\n")
        if pkg_re.match(s):
            out.append(f"# {s.split('=')[0]} is not set\n")
            continue
        m = kopt_re.match(s)
        if m:
            out.append(f"# {m.group(1)} is not set\n")
            continue
        out.append(ln)
    return "".join(out)

def apply_overrides(t):
    """Force explicit symbol values (y / n / string) on existing config lines."""
    out = []
    for ln in t.splitlines(keepends=True):
        s = ln.rstrip("\r\n")
        m = re.match(r"^(?:# )?(CONFIG_[A-Za-z0-9_]+)(?:=| is not set)", s)
        if m and m.group(1) in OVERRIDES:
            k = m.group(1)
            v = OVERRIDES[k]
            out.append(f"{k}={v}\n" if v != "n" else f"# {k} is not set\n")
            continue
        out.append(ln)
    return "".join(out)

def cut_block(t, start, end):
    i = t.find(start)
    if i == -1:
        return t
    j = t.find(end, i)
    if j == -1:
        return t
    j += len(end)
    if j < len(t) and t[j] == "\n":
        j += 1
    return t[:i] + t[j:]

# --- 1) device config from configs/an7581.config ---
dev_src = read_text(root / "configs/an7581.config")
out = []
inserted = False
for ln in dev_src.splitlines(keepends=True):
    s = ln.strip()
    if s.startswith("CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_") or \
       s.startswith("CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_"):
        continue
    if re.match(r"^# CONFIG_TARGET_DEVICE_(PACKAGES_)?airoha_an7581_DEVICE_.* is not set$", s):
        continue
    out.append(ln)
    if s == "CONFIG_TARGET_PER_DEVICE_ROOTFS=y":
        out.append("CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_fiberhome_hg5585f-cu=y\n")
        out.append('CONFIG_TARGET_DEVICE_PACKAGES_airoha_an7581_DEVICE_fiberhome_hg5585f-cu=""\n')
        inserted = True
if not inserted:
    raise SystemExit("[ERROR] CONFIG_TARGET_PER_DEVICE_ROOTFS=y not found in configs/an7581.config")
dev_cfg = apply_overrides(filter_removed("".join(out)))
(outdir / "hg5585f-cu.config").write_text(dev_cfg, encoding="utf-8", newline="")

# --- 2) release config from configs/release.config ---
rel_src = read_text(root / "configs/release.config")
rel = rel_src
rel = re.sub(
    r"\A# =+\n.*?\n# =+\n",
    "# ==============================================================================\n"
    "# PonWrt HG5585F-CU (联通版) Clean Release Configuration (generated at build time)\n"
    "# Derived from configs/release.config; Honk / Lucky / AWAvenue / Tailscale removed.\n"
    "# ==============================================================================\n",
    rel, count=1, flags=re.S)
rel = cut_block(rel,
    "# ---------------------------------------------------------\n# 1.1 Kernel eBPF CO-RE & BTF Type Information Support\n# ---------------------------------------------------------\n",
    "CONFIG_KERNEL_BPF_EVENTS=y\n")
rel = cut_block(rel,
    "# ---------------------------------------------------------\n# 5. Transparent Proxy Gateway (Honk eBPF)\n# ---------------------------------------------------------\n",
    "# CONFIG_PACKAGE_momo is not set\n")
rel = cut_block(rel,
    "# Tailscale Secure Mesh VPN (built-in, disabled on boot by default via 99-custom-settings)\n",
    "CONFIG_PACKAGE_luci-i18n-tailscale-community-zh-cn=y\n")
rel = cut_block(rel,
    "# NFQUEUE Transparent Redirection\n",
    "CONFIG_PACKAGE_kmod-ipt-nfqueue=y\n")

# --- 3) HG5585F-CU extra packages -----------------------------------------
# ddns-scripts + ddns-scripts-cloudflare + luci-app-ddns already come from the
# upstream release.config (section 6) and luci-theme-bootstrap is already =y in
# configs/an7581.config, so only dnsproxy + wechatpush need to be added here.
EXTRA = (
    "\n# ---------------------------------------------------------\n"
    "# 9. HG5585F-CU Extra Plugins (variant-specific)\n"
    "# ---------------------------------------------------------\n"
    "# AdGuard dnsproxy (DoH/DoT/DoQ/DNSCrypt DNS proxy, UCI /etc/config/dnsproxy)\n"
    "CONFIG_PACKAGE_dnsproxy=y\n"
    "# WeChat / Telegram / Mail push notifications (tty228/luci-app-wechatpush, pinned commit)\n"
    "CONFIG_PACKAGE_luci-app-wechatpush=y\n"
    "CONFIG_PACKAGE_luci-i18n-wechatpush-zh-cn=y\n"
    "# CPU frequency scaling tool (package/emortal/cpufreq): makes the ondemand\n"
    "# 500MHz-1.2GHz defaults in 99-custom-settings / 10-cpufreq take effect and\n"
    "# keeps /etc/config/cpufreq available to luci-app-airoha-npu.\n"
    "CONFIG_PACKAGE_cpufreq=y\n"
    "# USB port LED trigger (drivers/usb/core/ledtrig-usbport.ko,\n"
    "# CONFIG_USB_LEDS_TRIGGER_USBPORT): 01_leds sets trigger 'usbport' on the\n"
    "# USB 1 / USB 2 LEDs, but configs/an7581.config only builds it as =m (not\n"
    "# installed) -> 'Skipping trigger usbport ... missing kernel module'.\n"
    "CONFIG_PACKAGE_kmod-usb-ledtrig-usbport=y\n"
    "# Inherited from upstream configs, listed here for clarity:\n"
    "#   ddns-scripts + ddns-scripts-cloudflare + luci-app-ddns + luci-i18n-ddns-zh-cn (release.config)\n"
    "#   luci-theme-bootstrap (configs/an7581.config)\n"
)
rel = rel.rstrip("\n") + "\n" + EXTRA

rel = filter_removed(rel)
(outdir / "release.config").write_text(rel, encoding="utf-8", newline="")

# ---------------------------------------------------------------------------
# include/image.mk: with TARGET_PER_DEVICE_ROOTFS, device-only packages are
# installed into the per-device rootfs, not TARGET_DIR_ORIG.  Upstream
# Image/Manifest reads TARGET_DIR_ORIG and therefore misses them (on
# HG5585F-CU: airoha-en7581-mt7916-npu-firmware, block-mount, fitblk,
# fit-check-sign, kmod-airoha-paged-bosa -> 342 instead of 347).  When exactly
# one per-device rootfs exists, generate the manifest from it instead.
#
# Image/Manifest is expanded while BuildImage is evaluated at parse time, i.e.
# before any target-dir-* exists.  So the root is referenced as
# $$(HG5585F_CU_MANIFEST_ROOT): the `$$` survives the parse-time expansion and
# the recipe resolves the wildcard when the `install` target actually runs.
# The probe file is .../etc/openwrt_release, so strip that suffix to get the
# rootfs root (do not use $(dir ...): it yields <target-dir>/etc).
# (Do NOT defer the whole $(call Image/Manifest): the macro body contains
# ifneq/endif lines that only make can process during eval, not the shell.)
# ---------------------------------------------------------------------------
im = "include/image.mk"
t = read_text(root / im)
MARK = "# [HG5585F-CU] manifest root"
if MARK not in t:
    old = (
        "define Image/Manifest\n"
        "\t$(if $(CONFIG_USE_APK), \\\n"
        "\t\t$(call apk,$(TARGET_DIR_ORIG)) list --quiet --manifest --no-network \\\n"
    )
    new = (
        MARK + "\n"
        "HG5585F_CU_MANIFEST_ROOT = $(if $(filter 1,$(words $(wildcard $(KDIR)/target-dir-*/etc/openwrt_release))),"
        "$(patsubst %/etc/openwrt_release,%,$(wildcard $(KDIR)/target-dir-*/etc/openwrt_release)),$(TARGET_DIR_ORIG))\n"
        "define Image/Manifest\n"
        "\t$(if $(CONFIG_USE_APK), \\\n"
        "\t\t$(call apk,$$(HG5585F_CU_MANIFEST_ROOT)) list --quiet --manifest --no-network \\\n"
    )
    if old not in t:
        raise SystemExit("[ERROR] Image/Manifest anchor missing in include/image.mk")
    t = t.replace(old, new, 1)
    old2 = "\t\t$(call opkg,$(TARGET_DIR_ORIG)) list-installed > \\\n"
    if old2 not in t:
        raise SystemExit("[ERROR] Image/Manifest opkg anchor missing in include/image.mk")
    t = t.replace(old2, "\t\t$(call opkg,$$(HG5585F_CU_MANIFEST_ROOT)) list-installed > \\\n", 1)
    (root / im).write_text(t, encoding="utf-8", newline="")

# include/rootfs.mk:prepare_rootfs enables every /etc/init.d/* script whose
# third argument does not list it, so this is where the image's /etc/rc.d
# links really come from (not default_postinst).  Pass the services that
# 99-custom-settings disables on first boot so they are never enabled.
sub(im,
    "$(call prepare_rootfs,$(mkfs_cur_target_dir),$(TOPDIR)/files)\n",
    "$(call prepare_rootfs,$(mkfs_cur_target_dir),$(TOPDIR)/files,"
    "ttyd packet_steering airoha-irq-affinity ponwrt-net-tune)\n")

# ---------------------------------------------------------------------------
# package/base-files/files/lib/functions.sh: default_postinst enables every
# init script at package install time as well.  Skip the services that
# 99-custom-settings disables on first boot here too (belt and braces with the
# prepare_rootfs patch above), so no /etc/rc.d link is ever created for them.
# ---------------------------------------------------------------------------
fb = "package/base-files/files/lib/functions.sh"
t = read_text(root / fb)
MARK = "# [HG5585F-CU] keep services disabled in image"
if MARK not in t:
    old = (
        "\tfor i in $(grep -s \"^/etc/init.d/\" \"$filelist\"); do\n"
        "\t\tif [ -n \"$root\" ]; then\n"
        "\t\t\t${shell:-/bin/sh} \"$root/etc/rc.common\" \"$root$i\" enable\n"
    )
    new = (
        "\tfor i in $(grep -s \"^/etc/init.d/\" \"$filelist\"); do\n"
        "\t\tif [ -n \"$root\" ]; then\n"
        "\t\t\t" + MARK + "\n"
        "\t\t\tcase \"$i\" in\n"
        "\t\t\t\t/etc/init.d/ttyd|/etc/init.d/packet_steering|/etc/init.d/airoha-irq-affinity|/etc/init.d/ponwrt-net-tune)\n"
        "\t\t\t\t\tcontinue ;;\n"
        "\t\t\tesac\n"
        "\t\t\t${shell:-/bin/sh} \"$root/etc/rc.common\" \"$root$i\" enable\n"
    )
    if old not in t:
        raise SystemExit("[ERROR] default_postinst anchor missing in functions.sh")
    t = t.replace(old, new, 1)
    (root / fb).write_text(t, encoding="utf-8", newline="")

# ---------------------------------------------------------------------------
# scripts/customize.sh:
#   1) drop the footstrap clone (variant ships bootstrap + lxinwrt only)
#   2) drop the luci feed copy of luci-app-wechatpush after `feeds install -a`,
#      so only the pinned tty228 checkout in package/ is built.
# ---------------------------------------------------------------------------
csh = "scripts/customize.sh"
t = read_text(root / csh)
if "# 3. 集成 Kahen 精华：luci-theme-footstrap" in t:
    t2, n = re.subn(
        r"\n# 3\. 集成 Kahen 精华：luci-theme-footstrap.*?(?=\n# 3\.1 )",
        "\n",
        t,
        count=1,
        flags=re.S,
    )
    if n != 1:
        raise SystemExit("[ERROR] failed to cut footstrap clone from scripts/customize.sh")
    t = t2
    (root / csh).write_text(t, encoding="utf-8", newline="")
MARK = "# [HG5585F-CU] drop older luci feed copy of luci-app-wechatpush"
if MARK not in t:
    t = t.rstrip("\n") + "\n\n" + (
        MARK + " (we ship a pinned tty228 commit in package/)\n"
        "rm -rf ./package/feeds/luci/luci-app-wechatpush\n"
        "rm -f ./tmp/.packageinfo ./tmp/.config-package.in 2>/dev/null || true\n"
    )
    (root / csh).write_text(t, encoding="utf-8", newline="")

print("[OK] workspace patched for HG5585F-CU clean variant")
print(f"     generated {outdir.relative_to(root)}/hg5585f-cu.config ({len(dev_cfg.splitlines())} lines)")
print(f"     generated {outdir.relative_to(root)}/release.config ({len(rel.splitlines())} lines)")
PY
then
    echo "::error title=apply.sh python stage failed::$(tail -n 20 "$PY_LOG" | tr '\n' '|' | tr -d '\r' | cut -c1-1200)"
    cat "$PY_LOG"
    rm -f "$PY_LOG"
    exit 1
fi
cat "$PY_LOG"
rm -f "$PY_LOG"

echo "=== [HG5585F-CU clean] Done ==="
