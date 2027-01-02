#!/bin/sh
# Airoha AN7581 / AN7583 原生硬件 QoS v2（纯主线 HTB+ETS offload + flowtable 708/999-05，零私有内核模块、零常驻进程）
#   - 整形：pon0 root HTB offload (default $minor) -> QDMA1 T-CONT 通道硬件 Egress TRTCM
#   - 调度：HTB 叶子下挂 ETS offload -> 8 队列 2SP(Q7,Q6) + 6WRR(Q0..Q5)
#   - 架构：全奇数中置锚点 Q7(控制SP+分桶限速熔断) > Q5(交互高权) > Q3(默认锚点) > Q1(Bulk低权)
#           既避开补丁 708 偶数/零值哨兵陷阱，又在 LAN 侧默认 SP 下保持 7>5>3>1 严格单调，彻底消除下行优先级反转；
#           对未进 PPE 的 Honk 透明代理 (dae0) 与本机出站连接按 ct original bytes 执行 Q3->Q1 单向无乱序大象流沉降；
#           自动同步并还原上网 802.1Q VLAN 0:X egress-qos-map，严守零篡改线速 DSCP/ECN 铁律。
. /lib/functions.sh

TABLE="airoha_hwqos"
LOCK="/var/lock/airoha-hwqos.lock"
VLAN_STATE="/var/run/airoha-hwqos.vlan_restore"
APPLIED_STATE="/var/run/airoha-hwqos.applied"
LOGFILE="/var/log/airoha-hwqos.log"
LEGACY_QUANTA="4000 1000 1500 1500 2000 3000"
DEFAULT_QUANTA="2000 600 1500 3000 2000 4500"

log() {
	local ts msg="$*"
	logger -t airoha-hwqos "$msg"
	echo "airoha-hwqos: $msg"
	ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '-')"
	mkdir -p /var/log 2>/dev/null || true
	printf '[%s] %s\n' "$ts" "$msg" >> "$LOGFILE" 2>/dev/null || true
	if [ -f "$LOGFILE" ] && [ "$(wc -l < "$LOGFILE" 2>/dev/null || echo 0)" -gt 240 ]; then
		tail -n 180 "$LOGFILE" > "${LOGFILE}.tmp" 2>/dev/null && mv -f "${LOGFILE}.tmp" "$LOGFILE" 2>/dev/null || true
	fi
}

json_escape() {
	printf '%s' "$1" | awk 'BEGIN { ORS="" } {
		gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, "")
		if (NR > 1) printf "\\n"
		printf "%s", $0
	}'
}

is_airoha_758x() {
	[ -r /proc/device-tree/compatible ] || return 1
	tr '\0' '\n' < /proc/device-tree/compatible 2>/dev/null | grep -qE 'airoha,(en|an)758[13]'
}

sanitize_dev() {
	printf '%s' "$1" | awk '/^[A-Za-z0-9._-]+$/ { print; exit }'
}

# 清洗端口列表（支持单端口 53 与区间 27015-27050），返回逗号分隔的 nft 集合元素；$2=1 时拦截典型高吞吐端口防 SP 饿死
sanitize_ports() {
	local raw="$1" filter_sp="${2:-0}"
	printf '%s' "$raw" | tr ',' ' ' | awk -v fsp="$filter_sp" '
	function valid_p(p) { return (p ~ /^[0-9]+$/ && (p + 0) >= 1 && (p + 0) <= 65535) }
	function is_heavy(a, b) {
		return ((a <= 80 && b >= 80) || (a <= 443 && b >= 443) ||
			(a <= 8080 && b >= 8080) || (a <= 8443 && b >= 8443))
	}
	{
		for (i = 1; i <= NF; i++) {
			tok = $i
			if (tok ~ /^[0-9]+-[0-9]+$/) {
				split(tok, r, "-")
				a = r[1] + 0; b = r[2] + 0
				if (!valid_p(r[1]) || !valid_p(r[2]) || a > b) continue
				if (fsp == 1 && is_heavy(a, b)) continue
				out[++n] = a "-" b
			} else if (valid_p(tok)) {
				a = tok + 0
				if (fsp == 1 && is_heavy(a, a)) continue
				out[++n] = a
			}
		}
	}
	END {
		for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? ", " : ""), out[i]
	}'
}

detect_blocked_sp_ports() {
	printf '%s' "$1" | tr ',' ' ' | awk '
	{
		for (i = 1; i <= NF; i++) {
			tok = $i
			if (tok ~ /^[0-9]+-[0-9]+$/) {
				split(tok, r, "-"); a = r[1] + 0; b = r[2] + 0
			} else if (tok ~ /^[0-9]+$/) {
				a = tok + 0; b = a
			} else continue
			if ((a <= 80 && b >= 80) || (a <= 443 && b >= 443) ||
			    (a <= 8080 && b >= 8080) || (a <= 8443 && b >= 8443))
				bad[++n] = tok
		}
	}
	END { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), bad[i] }'
}

sanitize_ipv4_set() {
	printf '%s' "$1" | tr ',' ' ' | awk '
	function ok_ip(s,   n, a, i, m) {
		m = -1
		if (index(s, "/") > 0) {
			split(s, p, "/")
			if (p[2] !~ /^[0-9]+$/) return 0
			m = p[2] + 0
			if (m < 8 || m > 32) return 0
			s = p[1]
		}
		n = split(s, a, ".")
		if (n != 4) return 0
		for (i = 1; i <= 4; i++) {
			if (a[i] !~ /^[0-9]+$/ || (a[i] + 0) > 255) return 0
		}
		return 1
	}
	{
		for (i = 1; i <= NF; i++) if (ok_ip($i)) out[++k] = $i
	}
	END { for (i = 1; i <= k; i++) printf "%s%s", (i > 1 ? ", " : ""), out[i] }'
}

sanitize_mac_set() {
	printf '%s' "$1" | tr ',' ' ' | awk '
	{
		for (i = 1; i <= NF; i++) {
			m = tolower($i)
			if (m ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) out[++k] = m
		}
	}
	END { for (i = 1; i <= k; i++) printf "%s%s", (i > 1 ? ", " : ""), out[i] }'
}

sanitize_quanta() {
	local q_clean
	q_clean=$(printf '%s' "$1" | tr ',' ' ' | awk '
	{
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^[0-9]+$/ && ($i + 0) >= 100 && ($i + 0) <= 65535)
				out[++k] = $i + 0
		}
	}
	END {
		if (k == 6) {
			for (i = 1; i <= 6; i++) printf "%s%s", (i > 1 ? " " : ""), out[i]
		}
	}')
	[ -n "$q_clean" ] && printf '%s' "$q_clean" || printf '%s' "$DEFAULT_QUANTA"
}

detect_channel() {
	# 优先在非 0 业务通道 (channel 1..3) 中选取 tx_packets 最大的活跃 T-CONT，避免冷启动时被 OMCI 通道 0 包数误导；
	# 仅当 1..3 全为 0 且通道 0 有流量时才返回 0（交由 force_channel0 安全门控裁决）。
	local dev="${1:-pon0}" dp="/sys/kernel/debug/airoha-xpon-${dev}/datapath"
	local attempt=0 max_tries="${2:-4}" ch
	[ -r "$dp" ] || return 1
	while [ "$attempt" -lt "$max_tries" ]; do
		ch=$(awk -F'[_: ]+' '
			/^channel_[0-9]+_tx_packets/ {
				idx = $2 + 0; pkts = $5 + 0
				if (idx >= 1 && idx <= 3 && pkts > max_svc) {
					max_svc = pkts; c_svc = idx
				} else if (idx == 0 && pkts > max_c0) {
					max_c0 = pkts
				}
			}
			END {
				if (max_svc > 0) print c_svc
				else if (max_c0 > 0) print 0
			}' "$dp" 2>/dev/null)
		if [ -n "$ch" ]; then
			echo "$ch"
			return 0
		fi
		attempt=$((attempt + 1))
		[ "$attempt" -lt "$max_tries" ] && sleep 1
	done
	return 1
}

# 若上网 802.1Q VLAN 配置了 0:X (X>0) egress-qos-map 但未映射 1/3/5/7，自动补齐防止改为奇数 priority 后 802.1p P-bit 脱靶
sync_vlan_egress_qos() {
	local base_dev="$1" vf vdev br_link p0 add_args
	restore_vlan_egress_qos
	command -v ip >/dev/null 2>&1 || return 0
	for vf in /proc/net/vlan/"${base_dev}".*; do
		[ -r "$vf" ] || continue
		vdev="${vf##*/}"
		if [ -L "/sys/class/net/$vdev/brport/bridge" ]; then
			br_link=$(readlink "/sys/class/net/$vdev/brport/bridge" 2>/dev/null || true)
			case "$br_link" in */br-iptv|br-iptv) continue ;; esac
		fi
		add_args=$(awk '
			/egress PRIORITY mappings:/ {
				for (i = 1; i <= NF; i++) {
					if ($i ~ /^[0-9]+:[0-7]$/) {
						split($i, a, ":")
						m[a[1] + 0] = a[2] + 0
						has[a[1] + 0] = 1
					}
				}
			}
			END {
				p0 = (0 in m) ? m[0] : 0
				if (p0 > 0) {
					out = ""
					if (!(1 in has)) out = out " 1:" p0
					if (!(3 in has)) out = out " 3:" p0
					if (!(5 in has)) out = out " 5:" p0
					if (!(7 in has)) out = out " 7:" p0
					if (out != "") print substr(out, 2)
				}
			}' "$vf" 2>/dev/null)
		if [ -n "$add_args" ]; then
			# shellcheck disable=SC2086
			if ip link set dev "$vdev" type vlan egress-qos-map $add_args 2>/dev/null; then
				printf '%s %s\n' "$vdev" "$add_args" >> "$VLAN_STATE"
				log "synced VLAN 802.1p egress-qos-map on $vdev ($add_args)"
			fi
		fi
	done
}

restore_vlan_egress_qos() {
	[ -r "$VLAN_STATE" ] || return 0
	command -v ip >/dev/null 2>&1 || { rm -f "$VLAN_STATE"; return 0; }
	local vdev rest tok k reset_args
	while read -r vdev rest; do
		[ -n "$vdev" ] && [ -d "/sys/class/net/$vdev" ] || continue
		reset_args=""
		for tok in $rest; do
			k="${tok%%:*}"
			case "$k" in 1|3|5|7) reset_args="$reset_args $k:0" ;; esac
		done
		# shellcheck disable=SC2086
		[ -n "$reset_args" ] && ip link set dev "$vdev" type vlan egress-qos-map $reset_args 2>/dev/null || true
	done < "$VLAN_STATE"
	rm -f "$VLAN_STATE"
}

nft_apply() {
	local up="$1" p7="$2" p5="$3" p1="$4" hip="$5" hmac="$6" bip="$7" bmac="$8" cs1="$9" ele_mb="${10}" ele_proto="${11:-smart}"
	local sp_kbps udp_trig_kbps udp_keep_kbps classify_rules=""
	local ele_fwd_tail="" ele_out_tail="" udp_sets="" udp_chain="" ele_bytes=0 proto_expr="tcp"

	# Q7 SP 分桶速率帽：取上行带宽 ~5%（下限 256 kbytes/s ≈ 2 Mbit/s，上限 2048 kbytes/s ≈ 16 Mbit/s），超限平滑回落至 Q5，零丢包
	sp_kbps=$(( up * 128 * 5 / 100 ))
	[ "$sp_kbps" -lt 256 ] && sp_kbps=256
	[ "$sp_kbps" -gt 2048 ] && sp_kbps=2048

	# UDP 双阈值施密特触发器速率参数（用于 smart 智能双模）：
	#   - 触发线 R_trig = clamp(25% * up, 256..2560 KB/s ≈ 2..20 Mbps)，配合 burst 256 KB（内核实际满桶 = rate*1s + burst），过滤视频通话与短突发
	#   - 维持线 R_keep = clamp(1% * up, 32..96 KB/s ≈ 256..768 kbps)，严格低于 Q1 多流并发保底份额防集体振荡，停传 10s 自动恢复 Q3 零乱序
	udp_trig_kbps=$(( up * 128 * 25 / 100 ))
	[ "$udp_trig_kbps" -lt 256 ] && udp_trig_kbps=256
	[ "$udp_trig_kbps" -gt 2560 ] && udp_trig_kbps=2560
	udp_keep_kbps=$(( up * 128 / 100 ))
	[ "$udp_keep_kbps" -lt 32 ] && udp_keep_kbps=32
	[ "$udp_keep_kbps" -gt 96 ] && udp_keep_kbps=96

	# 1. Q7 控制层（ICMP 与控制端口各自独立限速桶，防连坐，超限降入 Q5 WRR；命中后 accept 仅结束本表进入 fw4(0)，免疫大象流沉降）
	classify_rules="$classify_rules
		meta l4proto { icmp, ipv6-icmp } limit rate ${sp_kbps} kbytes/second burst 64 kbytes counter meta priority set 7 accept comment \"hwqos_q7_icmp\"
		meta l4proto { icmp, ipv6-icmp } counter meta priority set 5 accept comment \"hwqos_q7_overflow\""

	if [ -n "$p7" ]; then
		classify_rules="$classify_rules
		meta l4proto { tcp, udp } ct original proto-dst { $p7 } limit rate ${sp_kbps} kbytes/second burst 128 kbytes counter meta priority set 7 accept comment \"hwqos_q7_port\"
		meta l4proto { tcp, udp } ct original proto-dst { $p7 } counter meta priority set 5 accept comment \"hwqos_q7_overflow\""
	fi

	# 2. Q5 高优交互层（高优主力设备 IP/MAC + 交互/游戏/语音/SSH/Tailscale 端口；命中即 accept 离开本表，永不被沉降误杀）
	[ -n "$hmac" ] && classify_rules="$classify_rules
		iifname \"br-lan\" ether saddr { $hmac } counter meta priority set 5 accept comment \"hwqos_q5_host\""
	[ -n "$hip" ] && classify_rules="$classify_rules
		ip saddr { $hip } counter meta priority set 5 accept comment \"hwqos_q5_host\"
		ip daddr { $hip } counter meta priority set 5 accept comment \"hwqos_q5_host\""
	[ -n "$p5" ] && classify_rules="$classify_rules
		meta l4proto { tcp, udp } ct original proto-dst { $p5 } counter meta priority set 5 accept comment \"hwqos_q5_port\""

	# 3. Q1 低优后台层（指定低优主机 MAC/IP + BT/Bulk 端口 + 可选只读识别标准后台标记 DSCP CS1）
	[ -n "$bmac" ] && classify_rules="$classify_rules
		iifname \"br-lan\" ether saddr { $bmac } counter meta priority set 1 accept comment \"hwqos_q1_host\""
	[ -n "$bip" ] && classify_rules="$classify_rules
		ip saddr { $bip } counter meta priority set 1 accept comment \"hwqos_q1_host\"
		ip daddr { $bip } counter meta priority set 1 accept comment \"hwqos_q1_host\""
	[ -n "$p1" ] && classify_rules="$classify_rules
		meta l4proto { tcp, udp } ct original proto-dst { $p1 } counter meta priority set 1 accept comment \"hwqos_q1_port\""
	if [ "$cs1" = "1" ]; then
		classify_rules="$classify_rules
		ip dscp cs1 counter meta priority set 1 accept comment \"hwqos_q1_cs1\"
		ip6 dscp cs1 counter meta priority set 1 accept comment \"hwqos_q1_cs1\""
	fi

	# 4. 未进 PPE 的 Honk 透明代理 (dae0 上行出口，严格排除 oifname br-lan 下行回包) 与本机出站连接大象流沉降 (Q3 -> Q1)
	#    位于 classify_explicit 之后：不依赖原 skb->priority 值（规避 ip_forward_update_priority 干扰），确保 Q7/Q5 免疫误杀
	case "$ele_mb" in ''|*[!0-9]*|0) ele_mb=0 ;; esac
	if [ "$ele_mb" -gt 0 ]; then
		ele_bytes=$(( ele_mb * 1048576 ))
		case "$ele_proto" in
			smart)
				udp_sets="
	set udp_trig4 {
		type ipv4_addr . inet_service . ipv4_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 10s
	}
	set udp_keep4 {
		type ipv4_addr . inet_service . ipv4_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 15s
	}
	set udp_demoted4 {
		type ipv4_addr . inet_service . ipv4_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 10s
	}
	set udp_trig6 {
		type ipv6_addr . inet_service . ipv6_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 10s
	}
	set udp_keep6 {
		type ipv6_addr . inet_service . ipv6_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 15s
	}
	set udp_demoted6 {
		type ipv6_addr . inet_service . ipv6_addr . inet_service
		size 2048
		flags dynamic, timeout
		timeout 10s
	}"
				udp_chain="
	chain udp_elephant {
		ip saddr . udp sport . ip daddr . udp dport @udp_demoted4 meta length >= 600 update @udp_keep4 { ip saddr . udp sport . ip daddr . udp dport limit rate over ${udp_keep_kbps} kbytes/second burst 64 kbytes } update @udp_demoted4 { ip saddr . udp sport . ip daddr . udp dport timeout 10s } counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
		ip saddr . udp sport . ip daddr . udp dport @udp_demoted4 counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
		meta length >= 600 update @udp_trig4 { ip saddr . udp sport . ip daddr . udp dport limit rate over ${udp_trig_kbps} kbytes/second burst 256 kbytes } add @udp_demoted4 { ip saddr . udp sport . ip daddr . udp dport timeout 10s } counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
		ip6 saddr . udp sport . ip6 daddr . udp dport @udp_demoted6 meta length >= 600 update @udp_keep6 { ip6 saddr . udp sport . ip6 daddr . udp dport limit rate over ${udp_keep_kbps} kbytes/second burst 64 kbytes } update @udp_demoted6 { ip6 saddr . udp sport . ip6 daddr . udp dport timeout 10s } counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
		ip6 saddr . udp sport . ip6 daddr . udp dport @udp_demoted6 counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
		meta length >= 600 update @udp_trig6 { ip6 saddr . udp sport . ip6 daddr . udp dport limit rate over ${udp_trig_kbps} kbytes/second burst 256 kbytes } add @udp_demoted6 { ip6 saddr . udp sport . ip6 daddr . udp dport timeout 10s } counter meta priority set 1 accept comment \"hwqos_q1_udp_elephant\"
	}"
				ele_fwd_tail="iifname \"dae0\" oifname != \"br-lan\" meta l4proto tcp ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\"
		iifname \"dae0\" oifname != \"br-lan\" meta l4proto udp jump udp_elephant"
				ele_out_tail="meta l4proto tcp ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\"
		meta l4proto udp jump udp_elephant"
				;;
			tcp_udp)
				proto_expr="{ tcp, udp }"
				ele_fwd_tail="iifname \"dae0\" oifname != \"br-lan\" meta l4proto ${proto_expr} ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\""
				ele_out_tail="meta l4proto ${proto_expr} ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\""
				;;
			*)
				ele_fwd_tail="iifname \"dae0\" oifname != \"br-lan\" meta l4proto tcp ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\""
				ele_out_tail="meta l4proto tcp ct original bytes >= ${ele_bytes} counter meta priority set 1 accept comment \"hwqos_q1_elephant\""
				;;
		esac
	fi

	nft delete table inet "$TABLE" 2>/dev/null || true
	nft -f - <<EOF
table inet $TABLE {$udp_sets
	chain classify_explicit {$classify_rules
	}$udp_chain
	chain forward {
		type filter hook forward priority filter - 5; policy accept;
		iifname "br-iptv" accept
		oifname "br-iptv" accept
		jump classify_explicit
		$ele_fwd_tail
		counter meta priority set 3 comment "hwqos_q3_default"
	}
	chain output {
		type filter hook output priority filter - 5; policy accept;
		oifname { "lo", "br-lan", "br-iptv" } accept
		jump classify_explicit
		$ele_out_tail
		counter meta priority set 3 comment "hwqos_q3_default"
	}
}
EOF
}

do_stop() {
	local dev
	config_load airoha_hwqos 2>/dev/null || true
	config_get dev main device "pon0"
	dev=$(sanitize_dev "$dev"); [ -n "$dev" ] || dev="pon0"

	nft delete table inet "$TABLE" 2>/dev/null || true
	for d in "$dev" pon0; do
		tc qdisc show dev "$d" 2>/dev/null | grep -q "qdisc htb 10: root" &&
			tc qdisc del dev "$d" root 2>/dev/null || true
	done
	restore_vlan_egress_qos
	rm -f "$APPLIED_STATE"
	log "stopped ($dev root qdisc, VLAN sync and nft table removed)"
}

do_start() {
	local force_apply="${1:-0}"
	local enabled up dev ch f0 minor q_raw q
	local p7_raw p5_raw p3_raw p1_raw hip_raw hmac_raw bip_raw bmac_raw cs1 ele_mb ele_proto
	local blocked_sp p7 p5 p1 hip hmac bip bmac sig old_sig

	config_load airoha_hwqos
	config_get_bool enabled main enabled 0
	[ "$enabled" = 1 ] || { do_stop >/dev/null; return 0; }
	command -v tc >/dev/null || { log "tc not installed"; return 1; }

	config_get dev main device "pon0"
	dev=$(sanitize_dev "$dev"); [ -n "$dev" ] || dev="pon0"
	[ -d "/sys/class/net/$dev" ] || { log "device $dev not found"; return 1; }

	config_get up main upload_mbit 0
	case "$up" in ''|*[!0-9]*|0) log "upload_mbit must be > 0"; return 1 ;; esac
	[ "$up" -le 10000 ] || { log "upload_mbit ($up) exceeds 10000 Mbit/s sanity cap"; return 1; }

	config_get ch main channel auto
	[ "$ch" = auto ] && ch=$(detect_channel "$dev" 4)
	case "$ch" in [0-3]) ;; *) log "cannot detect active T-CONT channel on $dev (PON not registered?)"; return 1 ;; esac

	# 通道 0 与 OMCI/OAM 控制帧共享 QDMA 通道，默认拒绝整形，需显式 force_channel0=1
	if [ "$ch" = 0 ]; then
		config_get_bool f0 main force_channel0 0
		[ "$f0" = 1 ] || { log "T-CONT on channel 0 shares OMCI path; set force_channel0=1 to override"; return 1; }
	fi
	minor=$ch; [ "$ch" = 0 ] && minor=4   # 驱动: HTB channel = classid minor % 4, ETS channel = parent minor % 4

	config_get q_raw main quanta "$DEFAULT_QUANTA"
	# 保留旧配置热升级兼容：若仍是 v1 默认串（Q0=4000），自动平滑升级为 v2 Q3 中置锚点权重
	[ "$q_raw" = "$LEGACY_QUANTA" ] && q_raw="$DEFAULT_QUANTA"
	q=$(sanitize_quanta "$q_raw")

	config_get p7_raw main prio7_dport "53 123 853"
	config_get p5_raw main prio5_dport "22 3389 41641"
	config_get p3_raw main prio3_dport ""
	config_get p1_raw main prio1_dport ""
	config_get hip_raw main high_ip ""
	config_get hmac_raw main high_mac ""
	config_get bip_raw main bulk_ip ""
	config_get bmac_raw main bulk_mac ""
	config_get_bool cs1 main trust_dscp_cs1 1
	config_get ele_mb main proxy_elephant_mb "8"
	config_get ele_proto main proxy_elephant_proto "smart"
	case "$ele_proto" in
		smart|tcp|tcp_udp) ;;
		*) ele_proto="smart" ;;
	esac

	blocked_sp=$(detect_blocked_sp_ports "$p7_raw")
	[ -n "$blocked_sp" ] && log "WARNING: stripped high-bandwidth port(s) [$blocked_sp] from prio7_dport (SP) to prevent queue starvation"
	p7=$(sanitize_ports "$p7_raw" 1)
	p5=$(sanitize_ports "$p5_raw $p3_raw" 0)
	p1=$(sanitize_ports "$p1_raw" 0)
	hip=$(sanitize_ipv4_set "$hip_raw")
	hmac=$(sanitize_mac_set "$hmac_raw")
	bip=$(sanitize_ipv4_set "$bip_raw")
	bmac=$(sanitize_mac_set "$bmac_raw")

	# 配置指纹幂等去重：避免 uci.apply(procd trigger) + 前端显式 reload 引发 1 秒内双次删建 qdisc 与计数器归零
	sig="${dev}|${ch}|${up}|${q}|${p7}|${p5}|${p1}|${hip}|${hmac}|${bip}|${bmac}|${cs1}|${ele_mb}|${ele_proto}"
	if [ "$force_apply" != "1" ] && [ -r "$APPLIED_STATE" ]; then
		read -r old_sig < "$APPLIED_STATE" 2>/dev/null || old_sig=""
		if [ "$old_sig" = "$sig" ] && \
		   tc qdisc show dev "$dev" 2>/dev/null | grep -qE '^qdisc htb 10: .*offloaded' && \
		   nft list table inet "$TABLE" >/dev/null 2>&1; then
			return 0
		fi
	fi

	modprobe sch_htb 2>/dev/null || true
	modprobe sch_ets 2>/dev/null || true
	tc qdisc del dev "$dev" root 2>/dev/null || true

	tc qdisc replace dev "$dev" root handle 10: htb default "$minor" offload || {
		log "htb offload rejected on $dev"; do_stop; return 1
	}
	tc class add dev "$dev" parent 10: classid "10:$minor" htb rate "${up}mbit" ceil "${up}mbit" || {
		log "htb class 10:$minor rejected"; do_stop; return 1
	}
	# 8 band：band0/1 = 队列 7/6 严格优先(SP)；band2..7 = 队列 0..5 WRR（AN7581/7583 offload 要求的 priomap 布局）
	# shellcheck disable=SC2086
	tc qdisc replace dev "$dev" parent "10:$minor" handle "$minor:" ets bands 8 strict 2 \
		quanta $q priomap 2 3 4 5 6 7 1 0 2 3 4 5 6 7 1 0 ||
		log "ets offload rejected, keeping HTB shaper only (queues stay SP)"

	sync_vlan_egress_qos "$dev"
	nft_apply "$up" "$p7" "$p5" "$p1" "$hip" "$hmac" "$bip" "$bmac" "$cs1" "$ele_mb" "$ele_proto" || {
		log "nft classify table failed"; do_stop; return 1
	}
	printf '%s\n' "$sig" > "$APPLIED_STATE" 2>/dev/null || true
	log "started: dev=$dev channel=$ch rate=${up}mbit quanta=[$q] elephant_demote=${ele_mb}MiB(${ele_proto})"
}

do_status() {
	local dev ch qos_mode="n/a" txq_cngst="n/a" dyn_thr="n/a" dp
	config_load airoha_hwqos 2>/dev/null || true
	config_get dev main device "pon0"
	dev=$(sanitize_dev "$dev"); [ -n "$dev" ] || dev="pon0"
	dp="/sys/kernel/debug/airoha-xpon-${dev}/datapath"

	ch=$(detect_channel "$dev" 1 2>/dev/null || echo "unknown")
	if is_airoha_758x && command -v devmem >/dev/null 2>&1; then
		qos_mode="$(devmem 0x1fb57040 2>/dev/null || echo n/a)"
		txq_cngst="$(devmem 0x1fb570a0 2>/dev/null || echo n/a)"
		dyn_thr="$(devmem 0x1fb570ac 2>/dev/null || echo n/a)"
	fi
	printf 'DEVICE=%s\n' "$dev"
	printf 'TCONT_CHANNEL=%s\n' "$ch"
	printf 'QDMA1_CHAN_QOS_MODE=%s\n' "$qos_mode"
	printf 'QDMA1_TXQ_CNGST=%s\n' "$txq_cngst"
	printf 'QDMA1_DYN_QUEUE_THR=%s\n' "$dyn_thr"
	echo "--- qdisc (offload summary) ---"
	tc -s qdisc show dev "$dev" 2>/dev/null | awk '/^qdisc (htb|ets|mq) /{print; show=1; next} show && /Sent /{print; show=0}'
	echo "--- classes ---"
	tc -s class show dev "$dev" 2>/dev/null
	echo "--- nftables ---"
	nft list table inet "$TABLE" 2>/dev/null || echo "(table inet $TABLE not loaded)"
	if [ -r /sys/kernel/debug/ppe/entries ]; then
		echo "--- ppe summary ---"
		awk '/^[0-9a-fA-F]+ / { t++; if ($2 == "BND") b++ } END { printf "PPE_BOUND=%d PPE_TOTAL=%d\n", b+0, t+0 }' /sys/kernel/debug/ppe/entries 2>/dev/null
	fi
	[ -r "$dp" ] && { echo "--- xpon datapath ---"; grep -E "^(tx_packets_|channel_[0-3]_tx_packets:)" "$dp"; }
}

do_log() {
	if [ -s "$LOGFILE" ]; then
		cat "$LOGFILE"
	fi
	if command -v logread >/dev/null 2>&1; then
		local sys_logs
		sys_logs="$(logread -e 'airoha-hwqos' 2>/dev/null | tail -n 80 || true)"
		if [ -n "$sys_logs" ] && [ ! -s "$LOGFILE" ]; then
			printf '%s\n' "$sys_logs"
		fi
	fi
}

do_status_json() {
	local enabled=0 up=0 dev="pon0" cfg_ch="auto" det_ch="unknown" quanta_cfg=""
	local p7_cfg="" p5_cfg="" p3_cfg="" p1_cfg="" hip_cfg="" bip_cfg="" hmac_cfg="" bmac_cfg="" ele_mb=8 ele_proto="smart" cs1=1
	local qos_mode="" txq_cngst="" dyn_thr="" qdisc_out nft_out dp
	local htb_off=0 ets_off=0 active=0 rate_str="" hw_sent_pkts=0 hw_sent_bytes=0 dev_tx_bytes=0 dev_tx_pkts=0
	local ppe_bnd=0 ppe_tot=0 honk_running=0 now_ms=0 udp_demoted_cnt=0 udp_demoted_keys=""
	local counters_json chan_pkts_json top_flows_json lan_hosts_json

	config_load airoha_hwqos 2>/dev/null || true
	config_get_bool enabled main enabled 0
	config_get up main upload_mbit 0
	config_get dev main device "pon0"
	config_get cfg_ch main channel "auto"
	config_get quanta_cfg main quanta "$DEFAULT_QUANTA"
	[ "$quanta_cfg" = "$LEGACY_QUANTA" ] && quanta_cfg="$DEFAULT_QUANTA"
	config_get p7_cfg main prio7_dport "53 123 853"
	config_get p5_cfg main prio5_dport "22 3389 41641"
	config_get p3_cfg main prio3_dport ""
	config_get p1_cfg main prio1_dport ""
	config_get hip_cfg main high_ip ""
	config_get bip_cfg main bulk_ip ""
	config_get hmac_cfg main high_mac ""
	config_get bmac_cfg main bulk_mac ""
	config_get ele_mb main proxy_elephant_mb "8"
	config_get ele_proto main proxy_elephant_proto "smart"
	case "$ele_proto" in
		smart|tcp|tcp_udp) ;;
		*) ele_proto="smart" ;;
	esac
	config_get_bool cs1 main trust_dscp_cs1 1
	dev=$(sanitize_dev "$dev"); [ -n "$dev" ] || dev="pon0"
	dp="/sys/kernel/debug/airoha-xpon-${dev}/datapath"

	if [ -r /proc/uptime ]; then
		now_ms=$(awk '{ printf "%.0f", $1 * 1000 }' /proc/uptime 2>/dev/null || echo 0)
	fi

	det_ch=$(detect_channel "$dev" 1 2>/dev/null || echo "unknown")
	if is_airoha_758x && command -v devmem >/dev/null 2>&1; then
		qos_mode="$(devmem 0x1fb57040 2>/dev/null || true)"
		txq_cngst="$(devmem 0x1fb570a0 2>/dev/null || true)"
		dyn_thr="$(devmem 0x1fb570ac 2>/dev/null || true)"
	fi

	if [ -r "$dp" ]; then
		chan_pkts_json=$(awk -F'[_: ]+' '
			/^channel_[0-3]_tx_packets/ { c[$2+0] = $5+0 }
			END { printf "[%.0f,%.0f,%.0f,%.0f]", c[0]+0, c[1]+0, c[2]+0, c[3]+0 }' "$dp" 2>/dev/null)
	fi
	[ -n "$chan_pkts_json" ] || chan_pkts_json="[0,0,0,0]"

	qdisc_out="$(tc -s qdisc show dev "$dev" 2>/dev/null || true)"
	printf '%s\n' "$qdisc_out" | grep -qE '^qdisc htb 10: .*offloaded' && htb_off=1
	printf '%s\n' "$qdisc_out" | grep -qE '^qdisc ets [0-9]+: .*offloaded' && ets_off=1
	rate_str="$(tc class show dev "$dev" 2>/dev/null | awk '/class htb 10:/ { for (i=1;i<=NF;i++) if ($i=="rate") { print $(i+1); exit } }')"

	set -- $(printf '%s\n' "$qdisc_out" | awk '
		/^qdisc ets / { in_ets=1; next }
		/^qdisc / { in_ets=0 }
		in_ets && /Sent [0-9]+ bytes [0-9]+ pkt/ {
			for (i=1;i<=NF;i++) {
				if ($i=="Sent") b=$(i+1)+0
				if ($i=="pkt" || $i=="pkt,") p=$(i-1)+0
			}
			printf "%.0f %.0f\n", p+0, b+0; exit
		}')
	hw_sent_pkts="${1:-0}"
	hw_sent_bytes="${2:-0}"
	if [ "$hw_sent_pkts" = "0" ] && [ "$htb_off" -eq 1 ]; then
		set -- $(printf '%s\n' "$qdisc_out" | awk '
			/^qdisc htb 10:/ { in_htb=1; next }
			/^qdisc / { in_htb=0 }
			in_htb && /Sent [0-9]+ bytes [0-9]+ pkt/ {
				for (i=1;i<=NF;i++) {
					if ($i=="Sent") b=$(i+1)+0
					if ($i=="pkt" || $i=="pkt,") p=$(i-1)+0
				}
				printf "%.0f %.0f\n", p+0, b+0; exit
			}')
		hw_sent_pkts="${1:-0}"
		hw_sent_bytes="${2:-0}"
	fi

	[ -r "/sys/class/net/$dev/statistics/tx_bytes" ] && read -r dev_tx_bytes < "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || dev_tx_bytes=0
	[ -r "/sys/class/net/$dev/statistics/tx_packets" ] && read -r dev_tx_pkts < "/sys/class/net/$dev/statistics/tx_packets" 2>/dev/null || dev_tx_pkts=0

	nft_out="$(nft list table inet "$TABLE" 2>/dev/null || true)"
	if [ "$htb_off" -eq 1 ] && [ -n "$nft_out" ]; then
		active=1
	fi

	counters_json=$(printf '%s\n' "$nft_out" | awk '
		/counter packets [0-9]+ bytes [0-9]+ .*comment "hwqos_/ {
			p=0; b=0; tag=""
			for (i=1; i<=NF; i++) {
				if ($i == "packets") p = $(i+1) + 0
				else if ($i == "bytes") b = $(i+1) + 0
				else if ($i == "comment") {
					tag = $(i+1); gsub(/"/, "", tag)
				}
			}
			if (tag ~ /^hwqos_q7_(icmp|port)$/) { q7p += p; q7b += b }
			else if (tag == "hwqos_q7_overflow") { q7ov_p += p; q7ov_b += b; q5p += p; q5b += b }
			else if (tag ~ /^hwqos_q5_/) { q5p += p; q5b += b }
			else if (tag ~ /^hwqos_q3_/) { q3p += p; q3b += b }
			else if (tag == "hwqos_q1_elephant") { q1p += p; q1b += b; ele_p += p; ele_b += b }
			else if (tag == "hwqos_q1_udp_elephant") { q1p += p; q1b += b; ele_p += p; ele_b += b; uele_p += p; uele_b += b }
			else if (tag ~ /^hwqos_q1_/) { q1p += p; q1b += b }
		}
		END {
			printf "{\"q7_pkts\":%.0f,\"q7_bytes\":%.0f,\"q7_overflow_pkts\":%.0f,\"q5_pkts\":%.0f,\"q5_bytes\":%.0f,\"q3_pkts\":%.0f,\"q3_bytes\":%.0f,\"q1_pkts\":%.0f,\"q1_bytes\":%.0f,\"elephant_pkts\":%.0f,\"elephant_bytes\":%.0f,\"udp_elephant_pkts\":%.0f,\"udp_elephant_bytes\":%.0f}",
				q7p+0, q7b+0, q7ov_p+0, q5p+0, q5b+0, q3p+0, q3b+0, q1p+0, q1b+0, ele_p+0, ele_b+0, uele_p+0, uele_b+0
		}')

	# 从内存中已读取的 nft_out 解析当前处于 @udp_demoted4/6 锁存态的活跃 UDP 大象流（仅解析 elements = { ... }，零额外子进程开销）
	udp_demoted_keys=$(printf '%s\n' "$nft_out" | awk '
		/set udp_demoted[46] \{/ { in_set=1; in_elem=0; next }
		in_set && /^\t\}/ { in_set=0; in_elem=0; next }
		in_set && /elements = \{/ { in_elem=1 }
		in_set && in_elem {
			line = $0
			gsub(/.*elements = \{|\}/, "", line)
			n = split(line, items, ",")
			for (i = 1; i <= n; i++) {
				s = items[i]
				sub(/ expires .*/, "", s)
				gsub(/^[ \t]+|[ \t]+$/, "", s)
				if (split(s, f, " . ") == 4) {
					gsub(/[ \t]/, "", f[1]); gsub(/[ \t]/, "", f[2])
					gsub(/[ \t]/, "", f[3]); gsub(/[ \t]/, "", f[4])
					print f[1] "|" f[2] "|" f[3] "|" f[4]
				}
			}
			if ($0 ~ /\}/) in_elem=0
		}')
	if [ -n "$udp_demoted_keys" ]; then
		udp_demoted_cnt=$(printf '%s\n' "$udp_demoted_keys" | wc -l | tr -d ' ')
	fi

	# 使用轻量 /sys/kernel/debug/ppe/bind（仅遍历已绑定流，避免全表扫描 /entries 引发百毫秒级开销）
	if [ -r /sys/kernel/debug/ppe/bind ]; then
		ppe_bnd=$(awk '/^[0-9a-fA-F]+ / { b++ } END { print b+0 }' /sys/kernel/debug/ppe/bind 2>/dev/null || echo 0)
		ppe_tot="$ppe_bnd"
	elif [ -r /sys/kernel/debug/ppe/entries ]; then
		set -- $(awk '/^[0-9a-fA-F]+ / { t++; if ($2 == "BND") b++ } END { printf "%d %d\n", b+0, t+0 }' /sys/kernel/debug/ppe/entries 2>/dev/null)
		ppe_bnd="${1:-0}"
		ppe_tot="${2:-0}"
	fi

	# 单次收集在线 LAN 设备与 IP->MAC 映射（消除重复调用 ip neigh）
	local neigh_raw="" leases_raw="" ip_mac_map=""
	[ -r /tmp/dhcp.leases ] && leases_raw="$(cat /tmp/dhcp.leases 2>/dev/null || true)"
	neigh_raw="$(ip -4 neigh show dev br-lan 2>/dev/null || true)"
	lan_hosts_json=$(awk -v leases="$leases_raw" -v neigh="$neigh_raw" '
		function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
		BEGIN {
			nl = split(leases, ll, "\n")
			for (i = 1; i <= nl; i++) {
				if (split(ll[i], a, " ") >= 4) {
					mac = tolower(a[2]); ip = a[3]; nm = (a[4] != "*" && a[4] != "") ? a[4] : ""
					if (mac ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/ && ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
						if (!(mac in seen)) { order[++n] = mac; seen[mac] = 1 }
						ips[mac] = ip
						if (nm != "") names[mac] = nm
					}
				}
			}
			nn = split(neigh, nl2, "\n")
			for (i = 1; i <= nn; i++) {
				nf = split(nl2[i], a, " ")
				if (nf < 4 || a[nf] == "FAILED") continue
				ip = a[1]; mac = ""
				for (j = 2; j < nf; j++) if (a[j] == "lladdr") { mac = tolower(a[j+1]); break }
				if (mac ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/ && ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
					if (!(mac in seen)) { order[++n] = mac; seen[mac] = 1 }
					ips[mac] = ip
				}
			}
			printf "["
			for (i = 1; i <= n && i <= 64; i++) {
				m = order[i]
				printf "%s{\"ip\":\"%s\",\"mac\":\"%s\",\"name\":\"%s\"}", (i > 1 ? "," : ""), esc(ips[m]), esc(m), esc(names[m])
			}
			printf "]"
		}' 2>/dev/null)
	[ -n "$lan_hosts_json" ] || lan_hosts_json="[]"

	# 有界采样前 300 条活跃 conntrack 连接并推导其硬件队列归属（复用内存中的 leases/neigh，零额外子进程）
	if [ -r /proc/net/nf_conntrack ]; then
		ip_mac_map=$(awk -v leases="$leases_raw" -v neigh="$neigh_raw" '
			BEGIN {
				nl = split(leases, ll, "\n")
				for (i = 1; i <= nl; i++) if (split(ll[i], a, " ") >= 3) printf "%s %s\n", a[3], tolower(a[2])
				nn = split(neigh, nl2, "\n")
				for (i = 1; i <= nn; i++) {
					nf = split(nl2[i], a, " ")
					if (nf >= 4 && a[nf] != "FAILED") {
						for (j = 2; j < nf; j++) if (a[j] == "lladdr") { printf "%s %s\n", a[1], tolower(a[j+1]); break }
					}
				}
			}' 2>/dev/null)
		top_flows_json=$(head -n 300 /proc/net/nf_conntrack 2>/dev/null | awk \
			-v p7="$p7_cfg" -v p5="$p5_cfg $p3_cfg" -v p1="$p1_cfg" \
			-v hip="$hip_cfg" -v bip="$bip_cfg" -v hmac="$hmac_cfg" -v bmac="$bmac_cfg" \
			-v ipmac="$ip_mac_map" -v ele_mb="${ele_mb:-8}" -v ele_proto="$ele_proto" \
			-v udp_dem="$udp_demoted_keys" '
		function load_ports(str, arr, ranges,   n, a, i) {
			gsub(/,/, " ", str)
			n = split(str, a, " ")
			for (i = 1; i <= n; i++) {
				if (a[i] ~ /^[0-9]+-[0-9]+$/) {
					ranges[++ranges[0]] = a[i]
				} else if (a[i] ~ /^[0-9]+$/) {
					arr[a[i] + 0] = 1
				}
			}
		}
		function match_port(pt, arr, ranges,   i, r) {
			if (pt in arr) return 1
			for (i = 1; i <= ranges[0]; i++) {
				split(ranges[i], r, "-")
				if (pt >= (r[1] + 0) && pt <= (r[2] + 0)) return 1
			}
			return 0
		}
		function load_set(str, arr, lower_flag,   n, a, i, v) {
			gsub(/,/, " ", str)
			n = split(str, a, " ")
			for (i = 1; i <= n; i++) {
				if (a[i] != "") {
					v = lower_flag ? tolower(a[i]) : a[i]
					arr[v] = 1
				}
			}
		}
		function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
		BEGIN {
			load_ports(p7, p7m, p7r)
			load_ports(p5, p5m, p5r)
			load_ports(p1, p1m, p1r)
			load_set(hip, hipm, 0)
			load_set(bip, bipm, 0)
			load_set(hmac, hmacm, 1)
			load_set(bmac, bmacm, 1)
			n_im = split(ipmac, im_lines, "\n")
			for (i = 1; i <= n_im; i++) {
				if (split(im_lines[i], kv, " ") == 2) ip2mac[kv[1]] = kv[2]
			}
			n_ud = split(udp_dem, ud_lines, "\n")
			for (i = 1; i <= n_ud; i++) {
				if (ud_lines[i] != "") udem[ud_lines[i]] = 1
			}
			ele_lim = (ele_mb + 0) * 1048576
		}
		{
			proto = $3
			if (proto != "tcp" && proto != "udp" && proto != "icmp" && proto != "icmpv6") next
			src = ""; dst = ""; sport = 0; dport = 0; obytes = 0; rbytes = 0; hw = 0; off = 0
			seen_src = 0; seen_bytes = 0
			for (i = 4; i <= NF; i++) {
				if ($i ~ /^src=/ && !seen_src) { src = substr($i, 5); seen_src = 1 }
				else if ($i ~ /^dst=/ && seen_src == 1) { dst = substr($i, 5); seen_src = 2 }
				else if ($i ~ /^sport=/ && sport == 0) { sport = substr($i, 7) + 0 }
				else if ($i ~ /^dport=/ && dport == 0) { dport = substr($i, 7) + 0 }
				else if ($i ~ /^bytes=/ && seen_bytes == 0) { obytes = substr($i, 7) + 0; seen_bytes = 1 }
				else if ($i ~ /^bytes=/ && seen_bytes == 1) { rbytes = substr($i, 7) + 0; seen_bytes = 2 }
				else if ($i == "[HW_OFFLOAD]") { hw = 1 }
				else if ($i == "[OFFLOAD]") { off = 1 }
			}
			if (src == "127.0.0.1" || dst == "127.0.0.1" || (obytes + rbytes) < 2048) next
			smac = (src in ip2mac) ? ip2mac[src] : ""
			dmac = (dst in ip2mac) ? ip2mac[dst] : ""
			path = hw ? "PPE 硬卸载" : (off ? "Flow 软卸载" : "CPU / Honk")
			ele_proto_ok = (proto == "tcp" || (ele_proto == "tcp_udp" && proto == "udp"))
			ukey = src "|" sport "|" dst "|" dport
			q = "Q3 默认"
			if (proto == "icmp" || proto == "icmpv6" || match_port(dport, p7m, p7r)) q = "Q7 控制(SP)"
			else if ((src in hipm) || (dst in hipm) || (smac in hmacm) || (dmac in hmacm) || match_port(dport, p5m, p5r)) q = "Q5 交互"
			else if ((src in bipm) || (dst in bipm) || (smac in bmacm) || (dmac in bmacm) || match_port(dport, p1m, p1r)) q = "Q1 低优"
			else if (proto == "udp" && ele_proto == "smart" && (ukey in udem)) q = "Q1 UDP大流(动态)"
			else if (!hw && !off && ele_lim > 0 && ele_proto_ok && obytes >= ele_lim) q = "Q1 沉降大流"

			tot = obytes
			if (count < 12) count++
			else if (tot <= key[12]) next
			for (j = count; j > 1 && tot > key[j-1]; j--) {
				key[j] = key[j-1]; row[j] = row[j-1]
			}
			key[j] = tot
			row[j] = sprintf("{\"proto\":\"%s\",\"src\":\"%s\",\"dst\":\"%s\",\"dport\":%d,\"up_bytes\":%.0f,\"down_bytes\":%.0f,\"path\":\"%s\",\"queue\":\"%s\"}",
				esc(proto), esc(src), esc(dst), dport, obytes, rbytes, path, q)
		}
		END {
			printf "["
			for (i = 1; i <= count; i++) printf "%s%s", (i > 1 ? "," : ""), row[i]
			printf "]"
		}' 2>/dev/null)
	fi
	[ -n "$top_flows_json" ] || top_flows_json="[]"

	pidof honk-core >/dev/null 2>&1 && honk_running=1

	printf '{"ts_ms":%s,"enabled":%d,"active":%d,"device":"%s","configured_mbit":%d,"effective_rate":"%s","quanta":"%s","configured_channel":"%s","detected_channel":"%s","htb_offloaded":%d,"ets_offloaded":%d,"qdma1_qos_mode":"%s","qdma1_txq_cngst":"%s","qdma1_dyn_thr":"%s","xpon_chan_pkts":%s,"hw_ets_packets":%s,"hw_ets_bytes":%s,"dev_tx_bytes":%s,"dev_tx_packets":%s,"ppe_bound":%d,"ppe_total":%d,"honk_running":%d,"elephant_proto":"%s","udp_demoted_active":%d,"counters":%s,"top_flows":%s,"lan_hosts":%s}\n' \
		"${now_ms:-0}" "$enabled" "$active" "$(json_escape "$dev")" "${up:-0}" "$(json_escape "$rate_str")" \
		"$(json_escape "$quanta_cfg")" "$(json_escape "$cfg_ch")" "$(json_escape "$det_ch")" "$htb_off" "$ets_off" \
		"$(json_escape "$qos_mode")" "$(json_escape "$txq_cngst")" "$(json_escape "$dyn_thr")" \
		"$chan_pkts_json" "$hw_sent_pkts" "$hw_sent_bytes" "${dev_tx_bytes:-0}" "${dev_tx_pkts:-0}" "$ppe_bnd" "$ppe_tot" "$honk_running" \
		"$(json_escape "$ele_proto")" "${udp_demoted_cnt:-0}" "$counters_json" "$top_flows_json" "$lan_hosts_json"
}

case "$1" in
	status) do_status ;;
	status-json) do_status_json ;;
	log) do_log ;;
	clear-log) : > "$LOGFILE" 2>/dev/null || true ;;
	start|reload|restart|stop)
		exec 9>"$LOCK"
		flock 9
		case "$1" in
			start|reload) do_start 0 ;;
			restart) do_start 1 ;;
			stop) do_stop ;;
		esac
		;;
	*)
		echo "usage: $0 start|stop|reload|status|status-json|log|clear-log"
		exit 1
		;;
esac
