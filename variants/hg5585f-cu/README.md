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

当前已同步上游 `master` 至 `667fbe7`（`8b0d59e`/`47c807b`/`667fbe7`，含 `999-06`
GDM3/4 MBI TX 死锁与 XFI 复位修复，即 2.5G 口 `lan1 down/up` 相关修复）。

## 构建时做了什么

1. 删除 `package/honk`、`package/luci-app-honk`、`package/luci-lib-daeuniverse`、
   `package/lucky`、`package/luci-app-lucky`。
2. 删除 overlay 中 Honk / Sing-Box 脚本（`sb`、`sb-bonk`、`sb-honk`、
   `honk-ppe-gate.sh`）、AWAvenue 规则与脚本（`awavenue-*`、`/usr/share/awavenue`）、
   Tailscale 自定义 init 脚本。
3. 删除 firewall4 的 `002-firewall4-add-honk-ppe-offload-gate.patch`
   （其余 001/003/004/005/006/007 补丁已实测可正常依次应用）。
4. 清理 `99-custom-settings`、`sysupgrade.conf`、`ponwrt-net-tuning.sh` 等
   脚本中的 Honk / Lucky / AWAvenue / Tailscale 配置与引用。
5. 默认 LAN 地址设为 `192.168.0.1/24`（与 `config_generate` 生成的
   `192.168.1.1/24` 格式一致；仅当仍为出厂默认 `192.168.1.1` 时生效）。
6. 由上游配置生成 `.build/hg5585f-cu.config` 与 `.build/release.config`：
   - 设备只保留 `fiberhome_hg5585f-cu`；
   - 关闭 Honk 专用内核 BTF/eBPF/KPROBES 选项与代理专用 kmod；
   - 移除 Honk / Lucky / AWAvenue / Tailscale 相关软件包。
7. 追加本变体额外插件（见下节）。
8. 克隆 `tty228/luci-app-wechatpush` 最新 `master` 到 `package/`，并在
   `customize.sh` 末尾删除 `feeds install -a` 产生的旧版 feed 副本
   （luci feed 里是 3.6.12，缺少 2026-10 的 fw4/黑名单转发修复）。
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

## 额外插件

| 插件 | 配置项 | 来源 |
| --- | --- | --- |
| AdGuard dnsproxy | `CONFIG_PACKAGE_dnsproxy=y` | immortalwrt/packages `net/dnsproxy`（仅命令行 + procd init + `/etc/config/dnsproxy`，默认未启用；feeds 内无官方 LuCI 页面） |
| wechatpush | `CONFIG_PACKAGE_luci-app-wechatpush=y` + `luci-i18n-wechatpush-zh-cn` | 直接克隆 `https://github.com/tty228/luci-app-wechatpush` master（当前 3.6.13），自动带上 `iputils-arping`、`curl`、`jq`、`bash`、`luci-lua-runtime` 依赖；流量统计/硬盘/宿主机检测子选项保持默认关闭 |
| CPU 调频 cpufreq | `CONFIG_PACKAGE_cpufreq=y` | 上游仓库自带 `package/emortal/cpufreq` 但 `configs/an7581.config` 默认未启用；内核 `an7581/config-6.18` 已内置 `ARM_AIROHA_SOC_CPUFREQ` 与 `CPU_FREQ_DEFAULT_GOV_ONDEMAND`。启用后 `10-cpufreq` 与 `99-custom-settings` 第 10 段生效（ondemand 500MHz–1.2GHz），`luci-app-airoha-npu` 的 CPU 频率页面保存到 `/etc/config/cpufreq` 也能开机重放 |
| DDNS + Cloudflare | `ddns-scripts`、`ddns-scripts-cloudflare`、`luci-app-ddns`、`luci-i18n-ddns-zh-cn` | 上游 `configs/release.config` 已自带（`ddns-scripts-services` 由依赖自动选中） |
| Bootstrap 主题 | `luci-theme-bootstrap` | 上游 `configs/an7581.config` 已为 `=y`，无需额外改动；固件默认主题仍是 Maofan（`luci.main.mediaurlbase`） |

## 使用

推送到 `hg5585f-cu` 分支且命中 `variants/hg5585f-cu/**` 时会自动触发；
也可在 Actions 页面手动运行 **Build PonWrt (FiberHome HG5585F-CU Clean)**，
注意手动运行时选择 `hg5585f-cu` 分支。

产物在 Actions Artifacts `PonWrt-HG5585F-CU-clean-firmware` 中（含
sysupgrade/recovery itb、manifest、sha256），并发布到 GitHub Releases，
标签形如 `hg5585f-cu-v<run_number>-<run_attempt>`（如 `hg5585f-cu-v3-1`）。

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

> 说明：`kmod-wireguard`、`kmod-tcp-bbr`、`kmod-sched-cake/ets`、`tc-tiny`、`ip-full`、
> `curl`、`ca-bundle` 等通用网络/调优依赖保留。`fiberhome_hg5585f-cu-usb-sfp`
> 硬件改版机型未包含。
