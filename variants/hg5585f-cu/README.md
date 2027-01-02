# PonWrt HG5585F-CU（联通版）精简编译变体

本目录配合 `.github/workflows/build-hg5585f-cu.yml` 使用，位于独立分支
`hg5585f-cu`；`master` 保持与上游一致，不做任何自定义提交。

构建时由 `apply.sh` 在当前工作区内完成清理、配置生成与少量构建脚本补丁，
所有修改都只发生在 CI 的临时工作区，不会提交回仓库。

## 分支与跟随上游

- `master`：纯上游镜像。
- `hg5585f-cu`：只包含本目录与 `.github/workflows/build-hg5585f-cu.yml`。

上游更新后：

```bash
git fetch upstream
git checkout master
git merge --ff-only upstream/master
git checkout hg5585f-cu
git merge --no-ff master
git push origin hg5585f-cu
```

采用 merge 而不是 rebase，避免重写已推送的提交历史（无需 force push）；
本方案只新增文件，且配置在构建时由上游 `configs/an7581.config` 与
`configs/release.config` 实时生成，合并冲突极少，上游配置更新也会自动生效。

> 注意：`build-hg5585f-cu.yml` 的 `push` 触发只看 `variants/hg5585f-cu/**`
> 与该 workflow 文件本身。纯同步上游的合并提交不会触发编译；如需为新的上游
> 代码出固件，请在本目录留一处说明改动（或手动 workflow_dispatch）。

当前已同步上游 `master` 至 `38c3f5b`（conntrack 长连接/UDP 超时恢复 OpenWrt 基线
7440/60/180；QDMA CMA 动态缓冲池 80 MiB reusable + `airoha,qdma-hfwd-desc=<4096>`，
含 `-EPROBE_DEFER` 释放时序修复；硬件 QoS v2 与 LuCI「网络 → 硬件 QoS」页面保留；
`luci-app-airoha-npu` 适配 CMA 档位；EPON MPCP/OMCI VID_ANY 补丁）。
上一基线 `06477a6`（LxinWrt 主题替代 MaoFan、CPU 核心温度口径对齐），
`667fbe7` 含 `999-06` GDM3/4 MBI TX 死锁与 XFI 复位修复。

## 构建时做了什么

1. 删除 `package/honk`、`package/luci-app-honk`、`package/luci-lib-daeuniverse`、
   `package/lucky`、`package/luci-app-lucky`、`package/luci-theme-footstrap`。
2. 删除 overlay 中 Honk / Sing-Box 脚本（`sb`、`sb-bonk`、`sb-honk`、
   `honk-ppe-gate.sh`）、AWAvenue 规则与脚本（`awavenue-*`、`/usr/share/awavenue`）、
   Tailscale 自定义 init 脚本、未使用的 SideStore 回环反射规则
   （`/etc/nftables.d/30-sidestore.nft`），以及 Vantage 主题/仪表盘全部文件
   （`files/` 下约 950 KB、80 个文件）。同时从保留的 `luci-theme-lxinwrt`
   包里删掉其独立 Dashboard 页（`root/usr/share/luci/menu.d/luci-theme-lxinwrt.json`、
   `root/usr/share/rpcd/acl.d/luci-theme-lxinwrt.json`、
   `htdocs/luci-static/resources/view/lxinwrt/dashboard.js`）：该页只适配 lxinwrt
   主题、在 Bootstrap 下排版错乱，且菜单项 `admin/dashboard` 的 `order=1` 会抢占
   首页；删除后菜单不再出现 Dashboard，首页回到标准 Status → Overview，
   lxinwrt 主题本身仍保留可选。上游硬件 QoS v2 把「网络 → 硬件 QoS」页面随
   `files/` 提供（`files/usr/share/luci/menu.d/luci-app-airoha-hwqos.json`、
   `files/usr/share/rpcd/acl.d/luci-app-airoha-hwqos.json`、
   `files/www/luci-static/resources/view/airoha_hwqos/config.js`，不依赖 LuCI 包），
   本变体保留该菜单（功能默认 `enabled='0'`）；脚本里 `dae0`/`honk` 相关逻辑因本变体
   无 Honk 而自然不生效。
3. 删除 firewall4 的 `002-firewall4-add-honk-ppe-offload-gate.patch`
   （其余 001/003/004/005/006/007 补丁已实测可正常依次应用）。
4. 清理 `99-custom-settings`、`sysupgrade.conf`、`ponwrt-net-tuning.sh` 等
   脚本中的 Honk / Lucky / AWAvenue / Tailscale / SideStore 配置与引用；
   主题默认改为 Bootstrap（保留 LxinWrt 可选，删除 Vantage/Argon 主题项）；
   移除 `log-facility=/dev/null` 与 `/root/.wgetrc`（恢复 dnsmasq 默认 syslog 日志，
   并在 `99-custom-settings` 清理旧固件残留在 conffile `/etc/dnsmasq.conf` 里的
   `log-facility=/dev/null`）；移除 Dropbear 的 `DirectInterface` 删除段并兜底恢复
   `DirectInterface='lan'` 与 `_direct='1'`（同时删掉旧配置里被忽略的
   `Interface` 选项，避免启动告警）；`backup-fiberhome-pon.sh`
   不再把脚本自身写入 `sysupgrade.conf`（仅保留三个数据文件），并在
   `99-custom-settings` 中清理升级设备 `sysupgrade.conf` 里的旧版残留条目
   （脚本自保留的 `backup/restore-fiberhome-pon.sh`、`/etc/nftables.d/30-sidestore.nft`
   以及已移除的 honk / tailscale / awavenue 路径），同时删除被旧备份还原回来的
   `30-sidestore.nft`（否则 fw4 仍会加载），并用 `/rom` 中的新固件版本覆盖被旧备份
   tar 还原覆盖的 PON 脚本；把运行时生成的 `/etc/iptv.nft` 纳入 `sysupgrade.conf`
   保留列表（`files/etc/sysupgrade.conf` 与开机 9c 段），若升级后该文件缺失
   （`preserve_config=1` 时 `iptv-apply` 不会重建，fw4 报 `unreachable path`），
   开机时按当前 IPTV 配置补回 bridge 过滤规则（含丢弃本机 IGMP 的 `output` 链）；
   删除旧版固件预置的 IPTV
   段（`pon0.45`/`pon0.50` 桥端口、`br_iptv`、`169.254.50.2` 的 `iptv` 接口及
   `firewall.iptv`/`allow_iptv_igmp`/`allow_iptv_mcast`）——它们与 OLT 实际
   VLAN（41/43/46）及 PonWrt LuCI IPTV 页面（VLAN 43 → `ct-iptv-svc` +
   `br-iptv`，`luci_iptv_*`）冲突，改为启动时按旧预设签名清理升级设备上的残留段
   （不触碰 `luci_iptv_*`、`firewall.luci_iptv` 与用户自建 zone）；
   `rtp2httpd` 预置改为仅首次生成默认段且默认 `enabled='0'`，已有 `main` 段
   则完全保留用户配置（跨升级不再被覆盖）。
5. 默认 LAN 地址设为 `192.168.0.1/24`（与 `config_generate` 生成的
   `192.168.1.1/24` 格式一致；仅当仍为出厂默认 `192.168.1.1` 时生效）。
   同时 `99-custom-settings` 第 1.1 段把 `firewall.@defaults[0].fullcone` 由上游
   默认的 `'0'` 改为 `'1'`，即默认开启 FullCone NAT（与 `flow_offloading_hw='1'`
   同时生效，与实机配置一致）。
6. 由上游配置生成 `.build/hg5585f-cu.config` 与 `.build/release.config`：
   - 设备只保留 `fiberhome_hg5585f-cu`；
   - 关闭 Honk 专用内核 BTF/eBPF/KPROBES 选项与代理专用 kmod；
   - 移除 Honk / Lucky / AWAvenue / Tailscale 相关软件包；
   - 主题只保留 `luci-theme-bootstrap` 与 `luci-theme-lxinwrt`（移除
     `luci-theme-argon`、`luci-theme-footstrap` 等）；
   - 移除冗余/遗留包：`ethtool`（保留 `ethtool-full`，二者为互斥 variant）、
     `msd_lite`/`luci-app-msd_lite`、`yq`、`wget-ssl`（`curl` 已覆盖 ddns 与
     wechatpush）、`luci-app-diskman` 及其自动依赖、`kmod-crypto-des`、
     `kmod-crypto-user`、`kmod-mtd-rw`、`dnsmasq_full_tftp`、`dnsmasq_full_auth`；
   - 加固覆盖：内核/用户态强栈保护（`KERNEL_CC_STACKPROTECTOR_STRONG` /
     `PKG_CC_STACKPROTECTOR_STRONG`）、`FORTIFY_SOURCE=2`、全量 PIE
     （`PKG_ASLR_PIE_ALL`，由 `PKG_ASLR_PIE_REGULAR` 切换）、Dropbear 关闭
     `LEGACY_COMPAT`/`SVR_AGENTFWD`/`SVR_REMOTETCPFWD`、`AUTH_TIMEOUT=60`、
     `MAX_AUTH_TRIES=3`；
   - 保留 Rust 预编译工具链（`RUST_TOOLCHAINOPTS`/`RUST_TOOLCHAIN_PREBUILT`）：
     `airoha-pond`、`airoha-ponctl` 依赖 `libstd-rust`，目标 libstd 由
     `package/libs/libstd-rust` 用预编译 rustc 构建，关闭会导致 PON 守护进程无法安装；
   - 启用 `kmod-usb-ledtrig-usbport=y`（内核 `CONFIG_USB_LEDS_TRIGGER_USBPORT`，
     `drivers/usb/core/ledtrig-usbport.ko`；本树内核仍是旧位置/旧符号名，包名不是
     `kmod-ledtrig-usbport`）：`01_leds` 给 USB 1/USB 2 LED 设了 `usbport` 触发器，
     而上游 `configs/an7581.config` 只有 `=m`（只编译不装入镜像），导致启动日志
     `Skipping trigger 'usbport' for led 'USB 1'/'USB 2' due to missing kernel module`。
7. 追加本变体额外插件（见下节）。
8. 拉取 `tty228/luci-app-wechatpush` 固定提交
   `e7d4d49b14f3755039cc236130afa7cfc65b1e09`（3.6.13）到 `package/`，并在
   `customize.sh` 中删除 `feeds install -a` 产生的旧版 feed 副本、切掉 footstrap
   克隆段（luci feed 里是 3.6.12，缺少 2026-10 的 fw4/黑名单转发修复）。
9. 补丁 `include/image.mk`：`TARGET_PER_DEVICE_ROOTFS=y` 时设备专属包只装在
   per-device rootfs（`$(KDIR)/target-dir-*`）里，而上游 `Image/Manifest` 从
   `TARGET_DIR_ORIG` 取清单，会漏掉 `airoha-en7581-mt7916-npu-firmware`、
   `block-mount`、`fitblk`、`fit-check-sign`、`kmod-airoha-paged-bosa`
   5 个包（342 vs 347）。现改为存在唯一 per-device rootfs 时直接从它生成
   manifest：新增递归变量 `HG5585F_CU_MANIFEST_ROOT`，探测
   `$(wildcard $(KDIR)/target-dir-*/etc/openwrt_release)`，用
   `$(patsubst %/etc/openwrt_release,%,...)` 得到 rootfs 根目录（不能用
   `$(dir ...)`，那样会得到 `<target-dir>/etc`，apk 找不到包库、manifest 变 0 字节，
   Run #9 已踩过此坑），找不到或不唯一则回退 `TARGET_DIR_ORIG`；
   并在 `Image/Manifest` 里以 `$$(HG5585F_CU_MANIFEST_ROOT)` 引用。
   `BuildImage` 在解析期就会展开 `$(call Image/Manifest)`，那时
   target-dir 还不存在；`$$` 让这个引用保留到 `install` 目标真正执行时才求值。
   （注意不能把整个 `$(call Image/Manifest)` 改成 `$$(call Image/Manifest)`：
   宏体里含 `ifneq/endif` 条件块，延迟到执行期会原样落进 shell 命令导致编译失败，
   Run #8 已踩过此坑。）
10. 补丁 `include/image.mk` 的 `prepare_rootfs` 调用：镜像里 `/etc/rc.d/S*`
    链接真正的来源是 `include/rootfs.mk` 的 `prepare_rootfs`，它会为所有
    `#!/bin/sh /etc/rc.common` 脚本执行 `enable`（只有第 3 个参数列出的名字才
    `disable`）。现把 `ttyd`、`packet_steering`、`airoha-irq-affinity`、
    `ponwrt-net-tune` 作为第 3 个参数传入，镜像内不再有这四个服务的启动链接
    （脚本仍保留，可按需手动 `/etc/init.d/<name> start` / `enable`）。
    另外在 `package/base-files/files/lib/functions.sh` 的 `default_postinst`
    里也跳过这四个服务的构建期 `enable`（双保险，安装阶段就不会生成链接）。
    `99-custom-settings` 里的对应 `disable` 语句保留，作为升级场景的兜底。
11. 安全/健壮性小修：`backup-fiberhome-pon.sh` 开头 `umask 077` 并对
    `/etc/fiberhome_pon_info.txt`（含明文 LOID/SN）补 `chmod 600`；
    `airoha-hwqos.sh` 的 `prio5_dport` fallback 默认值（v2 起为 `p5_raw`/`p5_cfg`
    两处）与 `/etc/config/airoha_hwqos` 默认值都去掉 Tailscale 端口 41641；
    `50-fw4-bridge-reload` 增加 `firewall enabled` 与 `flow_offloading=1` 检查，
    并把后台子 shell 的 stdin/stdout/stderr 重定向到 `/dev/null`。
12. CI：所有 Action 固定到 commit SHA；缓存拆分为 ccache（按 run 轮转、始终恢复
    最新）与宿主工具链（key 由 `tools/**`、`include/**`、`Makefile`、`rules.mk`、
    `Config.in` 内容哈希决定），不再使用会永远失配的 `github.sha` 精确 key；
    `make defconfig` 后自动校验最终 `.config`（被移除包不得被依赖重新拉起、
    加固覆盖项仍生效），编译后校验 manifest（`luci-app-wechatpush` 与 5 个设备
    专属包齐全、已移除包不在）及 per-device rootfs 中 `ttyd`、`packet_steering`、
    `airoha-irq-affinity`、`ponwrt-net-tune` 无 `/etc/rc.d/S*` 链接，失败即阻断
    产物上传/发布。

## 额外插件

| 插件 | 配置项 | 来源 |
| --- | --- | --- |
| AdGuard dnsproxy | `CONFIG_PACKAGE_dnsproxy=y` | immortalwrt/packages `net/dnsproxy`（仅命令行 + procd init + `/etc/config/dnsproxy`，默认未启用；feeds 内无官方 LuCI 页面） |
| wechatpush | `CONFIG_PACKAGE_luci-app-wechatpush=y` + `luci-i18n-wechatpush-zh-cn` | 拉取 `https://github.com/tty228/luci-app-wechatpush` 固定提交 `e7d4d49b14f3`（3.6.13，升级时显式改 `WP_COMMIT`），自动带上 `iputils-arping`、`curl`、`jq`、`bash`、`luci-lua-runtime` 依赖；流量统计/硬盘/宿主机检测子选项保持默认关闭 |
| CPU 调频 cpufreq | `CONFIG_PACKAGE_cpufreq=y` | 上游仓库自带 `package/emortal/cpufreq` 但 `configs/an7581.config` 默认未启用；内核 `an7581/config-6.18` 已内置 `ARM_AIROHA_SOC_CPUFREQ` 与 `CPU_FREQ_DEFAULT_GOV_ONDEMAND`。启用后 `10-cpufreq` 与 `99-custom-settings` 第 10 段生效（ondemand 500MHz–1.2GHz），`luci-app-airoha-npu` 的 CPU 频率页面保存到 `/etc/config/cpufreq` 也能开机重放 |
| DDNS + Cloudflare | `ddns-scripts`、`ddns-scripts-cloudflare`、`luci-app-ddns`、`luci-i18n-ddns-zh-cn` | 上游 `configs/release.config` 已自带（`ddns-scripts-services` 由依赖自动选中） |
| 主题 | `luci-theme-bootstrap`、`luci-theme-lxinwrt` | 默认 `luci.main.mediaurlbase=/luci-static/bootstrap`，保留上游新增的 LxinWrt 可选；Argon、Footstrap、Vantage 及仪表盘已移除 |

## 使用

推送到 `hg5585f-cu` 分支且命中 `variants/hg5585f-cu/**` 时会自动触发；
也可在 Actions 页面手动运行 **Build PonWrt (FiberHome HG5585F-CU Clean)**，
注意手动运行时选择 `hg5585f-cu` 分支。

产物在 Actions Artifacts `PonWrt-HG5585F-CU-clean-firmware` 中（含
sysupgrade/recovery itb、manifest、`sha256sums.txt`），并发布到 GitHub Releases，
标签形如 `hg5585f-cu-v<run_number>-<run_attempt>-<YYMMDD-HHMM>`（如 `hg5585f-cu-v12-1-270102-1655`），
其中日期时间为北京时间；固件文件名统一为 `ponwrt-hg5585f-cu-<YYMMDD-HHMM>-squashfs-sysupgrade.itb` /
`ponwrt-hg5585f-cu-<YYMMDD-HHMM>-initramfs-recovery.itb`（如 `ponwrt-hg5585f-cu-270102-1655-squashfs-sysupgrade.itb`）。
逐文件的 `.itb.sha256` / `.manifest.sha256` 不再生成（校验值统一在 `sha256sums.txt`）。

本地预演清理可执行（离线/不想联网克隆 wechatpush 时加 `HG5585F_CU_SKIP_WECHATPUSH=1`）：

```bash
bash variants/hg5585f-cu/apply.sh
```

## 移除项清单

| 类别 | 移除内容 |
| --- | --- |
| Honk eBPF 透明代理 | `honk`、`luci-app-honk`、`luci-lib-daeuniverse`、`v2ray-geoip`、`v2ray-geosite`、`honk-ppe-gate.sh`、`sb/sb-bonk/sb-honk`、firewall4 honk 门控补丁、`kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-tun`、`kmod-inet-diag`、`kmod-veth`、`kmod-dummy`、`kmod-sched-bpf`、`bpftool-minimal`、NFQUEUE 相关 kmod、内核 BTF/eBPF/KPROBES 选项 |
| Lucky | `lucky`、`luci-app-lucky` |
| AWAvenue | `awavenue-ads.sh`、`awavenue-whitelist.txt`、`/usr/share/awavenue/` 规则、`99-custom-settings` 中的应用与 cron 任务 |
| Tailscale | `tailscale`、`luci-app-tailscale-community`、i18n 包、自定义 `/etc/init.d/tailscale`、默认关闭逻辑与调优脚本中的 tailscale0/cgroup 引用 |
| 其他主题 | `luci-theme-argon`、`luci-theme-footstrap`、Vantage 全部 `files/` 文件（配置、lmo、菜单/ACL、ucode、模板、静态资源与仪表盘 JS）、`99-custom-settings` 中的 Vantage 主题项 |
| SideStore 规则 | `/etc/nftables.d/30-sidestore.nft`（无 iif/proto 限制的 `10.7.0.1` 回环反射 + `notrack`）及 `sysupgrade.conf`、`99-custom-settings` 中的引用 |
| 冗余/遗留软件包 | `ethtool`（与 `ethtool-full` 冲突）、`msd_lite`/`luci-app-msd_lite`、`yq`、`wget-ssl`、`luci-app-diskman`、`kmod-crypto-des`、`kmod-crypto-user`、`kmod-mtd-rw`、`dnsmasq_full_tftp`、`dnsmasq_full_auth` |

> 说明：`kmod-wireguard`、`kmod-tcp-bbr`、`kmod-sched-cake/ets`、`tc-tiny`、`ip-full`、
> `curl`、`ca-bundle` 等通用网络/调优依赖保留。`fiberhome_hg5585f-cu-usb-sfp`
> 硬件改版机型未包含。
