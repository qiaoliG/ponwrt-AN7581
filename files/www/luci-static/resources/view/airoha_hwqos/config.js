'use strict';
'require fs';
'require ui';
'require uci';
'require poll';
'require form';
'require view';

var HELPER = '/usr/libexec/airoha-hwqos.sh';

function formatBytes(bytes) {
	var b = Number(bytes) || 0;
	if (b < 1024) return b + ' B';
	if (b < 1048576) return (b / 1024).toFixed(1) + ' KiB';
	if (b < 1073741824) return (b / 1048576).toFixed(2) + ' MiB';
	return (b / 1073741824).toFixed(2) + ' GiB';
}

function formatPkts(pkts) {
	var p = Number(pkts) || 0;
	if (p < 1000) return String(Math.round(p));
	if (p < 1000000) return (p / 1000).toFixed(1) + 'K';
	return (p / 1000000).toFixed(2) + 'M';
}

function formatBps(bps) {
	var v = Number(bps) || 0;
	if (v <= 0) return '0 bps';
	if (v < 1000) return Math.round(v) + ' bps';
	if (v < 1000000) return (v / 1000).toFixed(1) + ' Kbps';
	return (v / 1000000).toFixed(2) + ' Mbps';
}

function decodeQdmaModeNibble(nibble) {
	var map = {
		0: '8WRR',
		1: '8SP (原厂默认)',
		2: '1SP + 7WRR',
		3: '2SP + 6WRR (ETS)',
		4: '3SP + 5WRR',
		5: '4SP + 4WRR',
		6: '5SP + 3WRR',
		7: '6SP + 2WRR'
	};
	return map[nibble] || ('Mode ' + nibble);
}

function decodeQdmaChannels(hexStr) {
	var out = [];
	var clean = String(hexStr || '').replace(/^0x/i, '');
	if (!/^[0-9a-fA-F]{1,8}$/.test(clean)) {
		for (var k = 0; k < 4; k++) out.push({ ch: k, mode: -1, label: 'n/a' });
		return out;
	}
	var val = parseInt(clean, 16) >>> 0;
	for (var i = 0; i < 4; i++) {
		var nib = (val >>> (i * 4)) & 0xf;
		out.push({ ch: i, mode: nib, label: decodeQdmaModeNibble(nib) });
	}
	return out;
}

function parseStatusJson(raw) {
	try {
		return JSON.parse((raw || '').trim());
	} catch (e) {
		return {
			ts_ms: 0,
			enabled: 0,
			active: 0,
			device: 'pon0',
			configured_mbit: 0,
			effective_rate: '',
			quanta: '2000 600 1500 3000 2000 4500',
			detected_channel: 'unknown',
			htb_offloaded: 0,
			ets_offloaded: 0,
			qdma1_qos_mode: '',
			xpon_chan_pkts: [0, 0, 0, 0],
			hw_ets_packets: 0,
			hw_ets_bytes: 0,
			dev_tx_bytes: 0,
			dev_tx_packets: 0,
			ppe_bound: 0,
			ppe_total: 0,
			honk_running: 0,
			counters: {},
			top_flows: [],
			lan_hosts: []
		};
	}
}

function validatePortList(allowHeavySp) {
	return function(section_id, value) {
		if (!value || !value.trim())
			return true;
		var tokens = value.trim().split(/[\s,]+/);
		for (var i = 0; i < tokens.length; i++) {
			var t = tokens[i];
			var a, b;
			if (/^\d+-\d+$/.test(t)) {
				var parts = t.split('-');
				a = parseInt(parts[0], 10);
				b = parseInt(parts[1], 10);
				if (a < 1 || b > 65535 || a > b)
					return _('无效端口区间 "%s"（范围 1-65535，且起始需小于结束）').format(t);
			} else if (/^\d+$/.test(t)) {
				a = b = parseInt(t, 10);
				if (a < 1 || a > 65535)
					return _('无效端口号 "%s"（范围 1-65535）').format(t);
			} else {
				return _('格式错误 "%s"：请使用空格分隔端口号或区间（如 53 123 27015-27050）').format(t);
			}
			if (!allowHeavySp) {
				var hitsHeavy = (a <= 80 && b >= 80) || (a <= 443 && b >= 443) ||
					(a <= 8080 && b >= 8080) || (a <= 8443 && b >= 8443);
				if (hitsHeavy)
					return _('安全护栏拦截：严禁将 80/443/8080/8443 等高吞吐端口放入 Q7 严格优先(SP)队列，否则会饿死普通网页与管理连接！如需提权请放入 Q5。');
			}
		}
		return true;
	};
}

function validateIpv4List(section_id, value) {
	if (!value || !value.trim())
		return true;
	var tokens = value.trim().split(/[\s,]+/);
	for (var i = 0; i < tokens.length; i++) {
		var t = tokens[i];
		var m = t.match(/^(\d+\.\d+\.\d+\.\d+)(?:\/(\d+))?$/);
		if (!m)
			return _('无效 IPv4 地址 "%s"（支持单 IP 如 192.168.1.50 或网段 192.168.1.128/28）').format(t);
		var octs = m[1].split('.');
		for (var j = 0; j < 4; j++) {
			if (parseInt(octs[j], 10) > 255)
				return _('无效 IPv4 地址 "%s"').format(t);
		}
		if (m[2] !== undefined) {
			var mask = parseInt(m[2], 10);
			if (mask < 8 || mask > 32)
				return _('CIDR 掩码 "%s" 需在 /8 到 /32 之间').format(t);
		}
	}
	return true;
}

function validateMacList(section_id, value) {
	if (!value || !value.trim())
		return true;
	var tokens = value.trim().split(/[\s,]+/);
	for (var i = 0; i < tokens.length; i++) {
		if (!/^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/.test(tokens[i]))
			return _('无效 MAC 地址 "%s"（示例：aa:bb:cc:11:22:33）').format(tokens[i]);
	}
	return true;
}

function validateQuanta(section_id, value) {
	if (!value || !value.trim())
		return _('请输入 6 个 WRR 队列权重整数（对应硬件队列 Q0..Q5）');
	var tokens = value.trim().split(/[\s,]+/);
	if (tokens.length !== 6)
		return _('必须恰好包含 6 个整数（依次对应 Q0 Q1 Q2 Q3 Q4 Q5，示例：2000 600 1500 3000 2000 4500）');
	for (var i = 0; i < 6; i++) {
		var v = parseInt(tokens[i], 10);
		if (!/^\d+$/.test(tokens[i]) || v < 100 || v > 65535)
			return _('权重 "%s" 超出有效范围（100 - 65535）').format(tokens[i]);
	}
	return true;
}

return view.extend({
	prevSample: null,
	autoPollEnabled: true,

	load: function() {
		return Promise.all([
			uci.load('airoha_hwqos').catch(function() { return null; }),
			fs.exec_direct(HELPER, ['status-json']).catch(function() { return '{}'; }),
			fs.exec_direct(HELPER, ['log']).catch(function() { return ''; })
		]);
	},

	computeRates: function(st) {
		var rates = { hw_bps: 0, hw_pps: 0, q7_bps: 0, q5_bps: 0, q3_bps: 0, q1_bps: 0 };
		var prev = this.prevSample;
		var nowMs = Number(st.ts_ms) || Date.now();

		if (prev && prev.ts_ms && nowMs > prev.ts_ms) {
			var dt = (nowMs - prev.ts_ms) / 1000;
			if (dt >= 0.4 && dt <= 30) {
				var c = st.counters || {};
				var pc = prev.counters || {};
				var curTxB = Number(st.dev_tx_bytes) || Number(st.hw_ets_bytes) || 0;
				var prevTxB = Number(prev.dev_tx_bytes) || Number(prev.hw_ets_bytes) || 0;
				rates.hw_bps = Math.max(0, (curTxB - prevTxB) * 8 / dt);
				rates.hw_pps = Math.max(0, ((Number(st.hw_ets_packets) || 0) - (Number(prev.hw_ets_packets) || 0)) / dt);
				rates.q7_bps = Math.max(0, ((Number(c.q7_bytes) || 0) - (Number(pc.q7_bytes) || 0)) * 8 / dt);
				rates.q5_bps = Math.max(0, ((Number(c.q5_bytes) || 0) - (Number(pc.q5_bytes) || 0)) * 8 / dt);
				rates.q3_bps = Math.max(0, ((Number(c.q3_bytes) || 0) - (Number(pc.q3_bytes) || 0)) * 8 / dt);
				rates.q1_bps = Math.max(0, ((Number(c.q1_bytes) || 0) - (Number(pc.q1_bytes) || 0)) * 8 / dt);
			}
		}
		this.prevSample = {
			ts_ms: nowMs,
			dev_tx_bytes: st.dev_tx_bytes,
			hw_ets_bytes: st.hw_ets_bytes,
			hw_ets_packets: st.hw_ets_packets,
			counters: Object.assign({}, st.counters || {})
		};
		return rates;
	},

	buildDashboard: function(st, rates, readonly) {
		var c = st.counters || {};
		var badgeText, badgeBg, badgeColor;

		if (st.active && st.htb_offloaded && st.ets_offloaded) {
			badgeText = _('🟢 硬件卸载运行中 (HTB + ETS Offloaded)');
			badgeBg = 'rgba(22, 163, 74, 0.14)';
			badgeColor = '#16a34a';
		} else if (st.active && st.htb_offloaded) {
			badgeText = _('🟡 仅 HTB 硬件整形生效 (ETS 未启用)');
			badgeBg = 'rgba(202, 138, 4, 0.15)';
			badgeColor = '#ca8a04';
		} else if (st.enabled) {
			badgeText = _('🟠 已开启但尚未就绪（请确认带宽 > 0 且 PON 已完成 O5 注册）');
			badgeBg = 'rgba(234, 88, 12, 0.15)';
			badgeColor = '#ea580c';
		} else {
			badgeText = _('⚪ 已关闭（零开销原生 PPE 直通）');
			badgeBg = 'rgba(107, 114, 128, 0.14)';
			badgeColor = '#6b7280';
		}

		var cellStyle = 'padding: 10px 12px; border: 1px solid rgba(128,128,128,0.22); border-radius: 8px;';
		var labelStyle = 'font-size: 12px; opacity: 0.72; margin-bottom: 4px;';
		var valStyle = 'font-size: 14px; font-weight: 600; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;';

		/* 上行硬件整形水位计算 */
		var capBps = (Number(st.configured_mbit) || 0) * 1000000;
		var utilPct = (st.active && capBps > 0) ? Math.min(100, Math.round((rates.hw_bps / capBps) * 100)) : 0;
		var barColor = utilPct >= 90 ? '#ef4444' : (utilPct >= 65 ? '#f59e0b' : '#22c55e');

		/* QDMA1 CH0..CH3 芯片通道拓扑解码 */
		var chList = decodeQdmaChannels(st.qdma1_qos_mode);
		var chPkts = Array.isArray(st.xpon_chan_pkts) ? st.xpon_chan_pkts : [0, 0, 0, 0];
		var detChNum = parseInt(st.detected_channel, 10);
		var chCards = chList.map(function(item) {
			var isTarget = (item.ch === detChNum);
			var isEts = (item.mode === 3);
			var borderCol = isEts ? '#16a34a' : (isTarget ? '#3b82f6' : 'rgba(128,128,128,0.22)');
			var roleTag = item.ch === 0 ? _('OMCI / 控制共享') : (isTarget ? _('活跃业务 T-CONT ★') : _('备用通道'));
			return E('div', {
				'style': 'padding: 8px 10px; border-radius: 8px; border: 1px solid ' + borderCol + ';' +
					(isEts ? ' background: rgba(22, 163, 74, 0.06);' : '')
			}, [
				E('div', { 'style': 'display:flex; justify-content:space-between; font-size:12px; font-weight:600;' }, [
					E('span', {}, 'QDMA1 CH' + item.ch),
					E('span', { 'style': 'opacity:0.75; font-weight:500;' }, roleTag)
				]),
				E('div', { 'style': 'font-size:13px; font-family:ui-monospace,monospace; margin-top:3px; font-weight:600;' }, item.label),
				E('div', { 'style': 'font-size:11px; opacity:0.7; margin-top:2px; font-family:ui-monospace,monospace;' },
					'PON TX: ' + formatPkts(chPkts[item.ch] || 0) + ' pkts')
			]);
		});

		/* 四级硬件队列可视化流量占比条 + 满载争抢理论权重占比计算 */
		var totBytes = (Number(c.q7_bytes) || 0) + (Number(c.q5_bytes) || 0) + (Number(c.q3_bytes) || 0) + (Number(c.q1_bytes) || 0);
		var quantaArr = String(st.quanta || '2000 600 1500 3000 2000 4500').trim().split(/\s+/);
		var wQ1 = parseInt(quantaArr[1], 10) || 600;
		var wQ3 = parseInt(quantaArr[3], 10) || 3000;
		var wQ5 = parseInt(quantaArr[5], 10) || 4500;
		var wSum = wQ1 + wQ3 + wQ5;
		var shareQ5 = Math.round((wQ5 / wSum) * 100);
		var shareQ3 = Math.round((wQ3 / wSum) * 100);
		var shareQ1 = Math.max(1, 100 - shareQ5 - shareQ3);

		var queueBar = function(title, weightBadge, desc, pkts, bytes, liveBps, color, extraNote) {
			var pct = totBytes > 0 ? Math.max(0, Math.min(100, (Number(bytes || 0) / totBytes) * 100)) : 0;
			var pctLabel = totBytes > 0 ? pct.toFixed(1) + '%' : '0.0%';
			return E('div', { 'style': cellStyle + ' border-left: 4px solid ' + color + ';' }, [
				E('div', { 'style': 'display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:6px;' }, [
					E('div', { 'style': 'display:flex; align-items:center; gap:6px;' }, [
						E('strong', { 'style': 'font-size:13px;' }, title),
						E('span', {
							'style': 'font-size:11px; padding:1px 6px; border-radius:4px; border:1px solid rgba(128,128,128,0.3); font-family:ui-monospace,monospace;'
						}, weightBadge)
					]),
					E('div', { 'style': 'font-size:12px; font-family:ui-monospace,monospace;' }, [
						(liveBps > 0 ? E('strong', { 'style': 'color:' + color + '; margin-right:8px;' }, formatBps(liveBps)) : ''),
						E('span', {}, formatPkts(pkts) + ' pkts · ' + formatBytes(bytes) + ' (' + pctLabel + ')')
					])
				]),
				E('div', {
					'style': 'height: 6px; width: 100%; background: rgba(128,128,128,0.16); border-radius: 999px; overflow: hidden; margin: 7px 0 5px 0;'
				}, [
					E('div', {
						'style': 'height: 100%; width: ' + (pct > 0 ? Math.max(2, pct) : 0) + '%; background: ' + color + '; border-radius: 999px; transition: width 0.35s ease;'
					})
				]),
				E('div', { 'style': 'font-size:12px; opacity:0.75;' }, desc + (extraNote ? ' · ' + extraNote : ''))
			]);
		};

		/* 活跃连接与硬件队列归属透视表（关联局域网设备名） */
		var hostMap = {};
		(Array.isArray(st.lan_hosts) ? st.lan_hosts : []).forEach(function(h) {
			if (h && h.ip && h.name) hostMap[h.ip] = h.name;
		});
		var fmtEndpoint = function(ip, port) {
			var label = (ip && hostMap[ip]) ? (hostMap[ip] + ' (' + ip + ')') : (ip || '-');
			return port ? (label + ':' + port) : label;
		};
		var flows = Array.isArray(st.top_flows) ? st.top_flows : [];
		var flowRows = flows.length > 0 ? flows.map(function(f) {
			var qCol = '#3b82f6';
			if (String(f.queue).indexOf('Q7') === 0) qCol = '#ef4444';
			else if (String(f.queue).indexOf('Q5') === 0) qCol = '#f59e0b';
			else if (String(f.queue).indexOf('Q1') === 0) qCol = '#6b7280';
			var isPpe = String(f.path).indexOf('PPE') === 0;
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'style': 'font-family:ui-monospace,monospace; font-size:12px;' }, String(f.proto || '').toUpperCase()),
				E('td', { 'class': 'td', 'style': 'font-family:ui-monospace,monospace; font-size:12px;' }, fmtEndpoint(f.src, 0)),
				E('td', { 'class': 'td', 'style': 'font-family:ui-monospace,monospace; font-size:12px;' }, fmtEndpoint(f.dst, f.dport)),
				E('td', { 'class': 'td', 'style': 'font-size:12px;' }, [
					E('span', {
						'style': 'padding:2px 6px; border-radius:4px; font-size:11px; font-weight:600; ' +
							(isPpe ? 'background:rgba(22,163,74,0.14); color:#16a34a;' : 'background:rgba(59,130,246,0.14); color:#3b82f6;')
					}, f.path)
				]),
				E('td', { 'class': 'td', 'style': 'font-size:12px;' }, [
					E('span', {
						'style': 'padding:2px 6px; border-radius:4px; font-size:11px; font-weight:600; border:1px solid ' + qCol + '; color:' + qCol + ';'
					}, f.queue)
				]),
				E('td', { 'class': 'td', 'style': 'font-family:ui-monospace,monospace; font-size:12px; text-align:right;' }, formatBytes(f.up_bytes)),
				E('td', { 'class': 'td', 'style': 'font-family:ui-monospace,monospace; font-size:12px; text-align:right;' }, formatBytes(f.down_bytes))
			]);
		}) : [
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'colspan': '7', 'style': 'text-align:center; opacity:0.7; padding:12px;' },
					_('当前无大于 2 KiB 的活跃转发/出站连接'))
			])
		];

		var toggleBtn = st.active
			? E('button', {
				'class': 'cbi-button cbi-button-negative',
				'id': 'hwqos-quick-toggle',
				'disabled': readonly || null,
				'click': ui.createHandlerFn(this, 'handleQuickToggle', false)
			}, _('⏹ 一键关闭硬件 QoS'))
			: E('button', {
				'class': 'cbi-button cbi-button-apply',
				'id': 'hwqos-quick-toggle',
				'disabled': readonly || null,
				'click': ui.createHandlerFn(this, 'handleQuickToggle', true)
			}, _('⚡ 一键开启硬件 QoS'));

		/* 根据当前实际生效参数反向识别预设（纯只读推导，杜绝状态漂移） */
		var curQuantaNorm = quantaArr.join(' ');
		var curEleMb = String(uci.get('airoha_hwqos', 'main', 'proxy_elephant_mb') || '8');
		var curEleProto = String(uci.get('airoha_hwqos', 'main', 'proxy_elephant_proto') || 'smart');
		var activePreset = 'custom';
		if (curQuantaNorm === '2000 600 1500 3000 2000 4500' && curEleMb === '8' && (curEleProto === 'smart' || curEleProto === 'tcp'))
			activePreset = 'balanced';
		else if (curQuantaNorm === '1500 400 1200 2500 1800 6000' && curEleMb === '4' && (curEleProto === 'smart' || curEleProto === 'tcp'))
			activePreset = 'gaming';
		else if (curQuantaNorm === '1800 250 1500 3500 2000 5000' && curEleMb === '4' && (curEleProto === 'smart' || curEleProto === 'tcp'))
			activePreset = 'bulk_clamp';

		var presetBtn = function(id, label) {
			var isCur = (activePreset === id);
			return E('button', {
				'class': 'cbi-button ' + (isCur ? 'cbi-button-action' : 'cbi-button-neutral'),
				'type': 'button',
				'disabled': readonly || null,
				'click': ui.createHandlerFn(this, 'handleApplyPreset', id)
			}, (isCur ? '✓ ' : '') + label);
		}.bind(this);

		return E('div', { 'class': 'cbi-section', 'id': 'hwqos-status-card' }, [
			/* 标题栏与一键控制区 */
			E('div', { 'style': 'display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:10px; margin-bottom:12px;' }, [
				E('div', { 'style': 'display:flex; align-items:center; gap:10px; flex-wrap:wrap;' }, [
					E('h3', { 'style': 'margin:0;' }, _('Airoha QDMA1 硬件级 QoS 实时驾驶舱')),
					E('span', {
						'style': 'padding: 4px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; background:' + badgeBg + '; color:' + badgeColor + ';'
					}, badgeText)
				]),
				E('div', { 'style': 'display:flex; gap:8px; flex-wrap:wrap; align-items:center;' }, [
					toggleBtn,
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'id': 'hwqos-btn-autopoll',
						'click': ui.createHandlerFn(this, 'handleTogglePoll')
					}, this.autoPollEnabled ? _('⏱ 自动刷新: 5s') : _('⏸ 已暂停自动刷新')),
					E('button', {
						'class': 'cbi-button cbi-button-action',
						'id': 'hwqos-btn-refresh',
						'click': ui.createHandlerFn(this, 'handleRefreshAll')
					}, _('🔄 立即刷新')),
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'id': 'hwqos-btn-diag',
						'click': ui.createHandlerFn(this, 'handleShowDiag')
					}, _('📄 寄存器/TC详情'))
				])
			]),

			/* 核心指标四宫格 */
			E('div', {
				'style': 'display:grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap:10px; margin-bottom:12px;'
			}, [
				E('div', { 'style': cellStyle }, [
					E('div', { 'style': labelStyle }, _('实时硬件整形吞吐 / 设定上限')),
					E('div', { 'style': valStyle },
						st.active
							? (formatBps(rates.hw_bps) + ' / ' + (st.effective_rate || (st.configured_mbit + 'Mbit')) + ' (' + utilPct + '%)')
							: _('未启用整形 (原生线速)')),
					E('div', { 'style': 'height:5px; width:100%; background:rgba(128,128,128,0.16); border-radius:999px; overflow:hidden; margin-top:6px;' }, [
						E('div', { 'style': 'height:100%; width:' + utilPct + '%; background:' + barColor + '; transition:width 0.35s ease;' })
					])
				]),
				E('div', { 'style': cellStyle }, [
					E('div', { 'style': labelStyle }, _('上行接口 & 业务 T-CONT 通道')),
					E('div', { 'style': valStyle },
						(st.device || 'pon0') + ' · T-CONT ch=' + (st.detected_channel !== '' ? st.detected_channel : 'unknown')),
					E('div', { 'style': 'font-size:11px; opacity:0.7; margin-top:4px;' },
						'ETS 累计调度: ' + formatPkts(st.hw_ets_packets) + ' pkts · 光口总发: ' + formatBytes(st.dev_tx_bytes))
				]),
				E('div', { 'style': cellStyle }, [
					E('div', { 'style': labelStyle }, _('QDMA1 寄存器 & PPE 硬件流表')),
					E('div', { 'style': valStyle },
						(st.qdma1_qos_mode || 'n/a') + ' · ' + (st.ppe_bound || 0) + ' BND'),
					E('div', { 'style': 'font-size:11px; opacity:0.7; margin-top:4px;' },
						'CNGST=' + (st.qdma1_txq_cngst || 'n/a') + ' (WRED 已安全关闭)')
				]),
				E('div', { 'style': cellStyle }, [
					E('div', { 'style': labelStyle }, _('Honk 透明代理 & UDP 大流守护')),
					E('div', { 'style': valStyle },
						st.honk_running
							? (st.elephant_proto === 'smart'
								? _('🟢 Honk · TCP+UDP 智能沉降')
								: _('🟢 Honk 运行中 · 单向沉降守护'))
							: (st.elephant_proto === 'smart'
								? _('⚪ 直连 · TCP+UDP 智能沉降')
								: _('⚪ 直连模式 (Honk 未运行)'))),
					E('div', { 'style': 'font-size:11px; opacity:0.7; margin-top:4px;' },
						_('已沉降: ') + formatBytes(c.elephant_bytes || 0) +
						(st.elephant_proto === 'smart'
							? (' · ' + (st.udp_demoted_active > 0
								? _('⚡ 锁存 UDP 大流: %d 条').format(st.udp_demoted_active)
								: _('锁存 UDP 大流: 0')))
							: ''))
				])
			]),

			/* QDMA1 CH0..CH3 硬件通道芯片状态解码 */
			E('div', { 'style': 'margin-bottom: 12px;' }, [
				E('div', { 'style': 'font-size:12px; font-weight:600; opacity:0.8; margin-bottom:6px;' },
					_('芯片 QDMA1 四通道硬件调度器拓扑 (0x1fb57040 实时解码)')),
				E('div', { 'style': 'display:grid; grid-template-columns: repeat(auto-fit, minmax(170px, 1fr)); gap:8px;' }, chCards)
			]),

			/* 四级队列分类流量占比条 */
			E('div', { 'style': 'margin-bottom: 12px;' }, [
				E('div', { 'style': 'font-size:12px; font-weight:600; opacity:0.8; margin-bottom:6px;' },
					_('四级全奇数无反转硬件队列分类统计（分类首包 + CPU/Honk 全量包计数）')),
				E('div', { 'style': 'display:grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap:8px;' }, [
					queueBar(_('Q7 严格优先控制层'), 'SP 最高优 + 速率熔断', _('ICMP / DNS / DoT / NTP 微流量（免疫大象流沉降）'),
						c.q7_pkts, c.q7_bytes, rates.q7_bps, '#ef4444',
						(c.q7_overflow_pkts > 0 ? _('触发防饿死回落 Q5: ') + formatPkts(c.q7_overflow_pkts) + ' pkts' : '')),
					queueBar(_('Q5 高优实时交互层'), 'WRR ' + wQ5 + ' · 争抢份额 ~' + shareQ5 + '%', _('SSH / 游戏 / 语音 / 高优主力设备（免疫沉降）'),
						c.q5_pkts, c.q5_bytes, rates.q5_bps, '#f59e0b', ''),
					queueBar(_('Q3 默认常规主力层'), 'WRR ' + wQ3 + ' · 争抢份额 ~' + shareQ3 + '%', _('日常网页 / 视频 / UDP 复用隧道 / 默认 PPE 锚点'),
						c.q3_pkts, c.q3_bytes, rates.q3_bps, '#3b82f6', ''),
					queueBar(_('Q1 低优后台让路层'), 'WRR ' + wQ1 + ' · 争抢保底 ~' + shareQ1 + '%', _('NAS / BT / DSCP CS1 / 代理 TCP+UDP 大象流'),
						c.q1_pkts, c.q1_bytes, rates.q1_bps, '#6b7280',
						(c.elephant_pkts > 0
							? (_('大流沉降: ') + formatPkts(c.elephant_pkts) + ' pkts' +
								(c.udp_elephant_pkts > 0 ? (' (含 UDP ' + formatPkts(c.udp_elephant_pkts) + ')') : ''))
							: ''))
				])
			]),

			/* Top 活跃连接队列归属透视折叠区 */
			E('details', { 'style': 'margin-bottom: 10px; border: 1px solid rgba(128,128,128,0.22); border-radius: 8px; padding: 8px 12px;' }, [
				E('summary', { 'style': 'cursor:pointer; font-weight:600; font-size:13px;' },
					_('🔍 活跃高流量连接与硬件队列归属透视 (Top %d 采样)').format(flows.length)),
				E('div', { 'style': 'overflow-x:auto; margin-top:8px;' }, [
					E('table', { 'class': 'table cbi-section-table', 'style': 'margin:0;' }, [
						E('tr', { 'class': 'tr table-titles' }, [
							E('th', { 'class': 'th' }, _('协议')),
							E('th', { 'class': 'th' }, _('源地址')),
							E('th', { 'class': 'th' }, _('目标地址:端口')),
							E('th', { 'class': 'th' }, _('转发路径')),
							E('th', { 'class': 'th' }, _('硬件队列归属')),
							E('th', { 'class': 'th', 'style': 'text-align:right;' }, _('累计上行')),
							E('th', { 'class': 'th', 'style': 'text-align:right;' }, _('累计下行'))
						])
					].concat(flowRows))
				])
			]),

			/* 稳态带宽 88% 快速换算 & 无状态一键场景权重预设条（不覆盖自定义设备/端口） */
			E('div', {
				'style': 'display:flex; align-items:center; justify-content:space-between; gap:10px; flex-wrap:wrap; padding-top:8px; border-top:1px dashed rgba(128,128,128,0.25); font-size:12px;'
			}, [
				E('div', { 'style': 'display:flex; align-items:center; gap:6px; flex-wrap:wrap;' }, [
					E('span', { 'style': 'opacity:0.8;' }, _('🧮 测速稳态均值 (Mbps):')),
					E('input', {
						'type': 'number',
						'id': 'hwqos-calc-input',
						'min': '2',
						'max': '10000',
						'placeholder': _('如 56'),
						'style': 'width: 80px; padding: 3px 6px;'
					}),
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'type': 'button',
						'disabled': readonly || null,
						'click': ui.createHandlerFn(this, 'handleCalcRate')
					}, _('按 88% 填入'))
				]),
				E('div', { 'style': 'display:flex; align-items:center; gap:6px; flex-wrap:wrap;' }, [
					E('span', { 'style': 'opacity:0.8;' },
						_('🎯 一键场景预设') + (activePreset === 'custom' ? _(' (当前: 自定义)') : '') + ':'),
					presetBtn('balanced', _('⚖️ 均衡低延迟')),
					presetBtn('gaming', _('🎮 竞技交互优先')),
					presetBtn('bulk_clamp', _('🧊 强力压制下载机'))
				])
			]),

			E('pre', {
				'id': 'hwqos-diag-box',
				'style': 'display:none; margin-top:10px; padding:10px; border-radius:8px; border:1px solid rgba(128,128,128,0.3); font-size:12px; line-height:1.45; overflow-x:auto; max-height:320px;'
			}, '')
		]);
	},

	buildLogSection: function(initialLog, readonly) {
		return E('div', { 'class': 'cbi-section', 'id': 'hwqos-log-section' }, [
			E('div', { 'style': 'display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:8px; margin-bottom:8px;' }, [
				E('div', {}, [
					E('h3', { 'style': 'margin:0;' }, _('硬件 QoS 运行记录与事件日志 (Execution Log)')),
					E('div', { 'style': 'font-size:12px; opacity:0.75; margin-top:2px;' },
						_('记录每次开关切换、T-CONT 硬件通道识别、WAN 重拨自动重下发、VLAN 802.1p 映射同步及防饿死端口拦截事件（保存于内存 tmpfs，零闪存磨损）。'))
				]),
				E('div', { 'style': 'display:flex; gap:8px; flex-wrap:wrap;' }, [
					E('button', {
						'class': 'cbi-button cbi-button-action',
						'type': 'button',
						'click': ui.createHandlerFn(this, 'handleRefreshLog')
					}, _('🔄 刷新记录')),
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'type': 'button',
						'click': ui.createHandlerFn(this, 'handleCopyLog')
					}, _('📋 复制记录')),
					E('button', {
						'class': 'cbi-button cbi-button-negative',
						'type': 'button',
						'disabled': readonly || null,
						'click': ui.createHandlerFn(this, 'handleClearLog')
					}, _('🗑 清空记录'))
				])
			]),
			E('textarea', {
				'id': 'hwqos-live-log',
				'readonly': 'readonly',
				'wrap': 'off',
				'style': 'width: 100%; min-height: 170px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; line-height: 1.5; border: 1px solid rgba(128,128,128,0.3); border-radius: 8px; padding: 10px; box-sizing: border-box; resize: vertical;'
			}, [ (initialLog || '').trim() || _('暂无运行记录（开启、关闭或修改硬件 QoS 后将在此显示详细事件轨迹）') ])
		]);
	},

	refreshCardDom: function() {
		var self = this;
		return fs.exec_direct(HELPER, ['status-json']).then(function(raw) {
			var st = parseStatusJson(raw);
			var rates = self.computeRates(st);
			var oldCard = document.getElementById('hwqos-status-card');
			if (oldCard && oldCard.parentNode) {
				var wasDiagOpen = false, oldDiagText = '', wasFlowsOpen = false;
				var oldDiag = document.getElementById('hwqos-diag-box');
				if (oldDiag && oldDiag.style.display !== 'none') {
					wasDiagOpen = true;
					oldDiagText = oldDiag.textContent;
				}
				var oldDetails = oldCard.querySelector('details');
				if (oldDetails && oldDetails.open)
					wasFlowsOpen = true;

				var newCard = self.buildDashboard(st, rates, !L.hasViewPermission());
				if (wasFlowsOpen) {
					var newDetails = newCard.querySelector('details');
					if (newDetails) newDetails.open = true;
				}
				if (wasDiagOpen) {
					var newDiag = newCard.querySelector('#hwqos-diag-box');
					if (newDiag) {
						newDiag.style.display = 'block';
						newDiag.textContent = oldDiagText;
					}
				}
				oldCard.parentNode.replaceChild(newCard, oldCard);
			}
		});
	},

	handleRefreshLog: function() {
		return fs.exec_direct(HELPER, ['log']).then(function(out) {
			var area = document.getElementById('hwqos-live-log');
			if (area) {
				area.value = (out || '').trim() || _('暂无运行记录');
				area.scrollTop = area.scrollHeight;
			}
		});
	},

	handleCopyLog: function() {
		var area = document.getElementById('hwqos-live-log');
		if (!area || !area.value) return;
		if (navigator.clipboard && navigator.clipboard.writeText) {
			navigator.clipboard.writeText(area.value).then(function() {
				ui.addNotification(null, E('p', {}, _('运行记录已复制到剪贴板。')), 'info');
			});
		} else {
			area.select();
			document.execCommand('copy');
			ui.addNotification(null, E('p', {}, _('运行记录已复制。')), 'info');
		}
	},

	handleClearLog: function() {
		var self = this;
		return fs.exec_direct(HELPER, ['clear-log']).then(function() {
			return self.handleRefreshLog();
		});
	},

	handleRefreshAll: function() {
		var self = this;
		return Promise.all([
			self.refreshCardDom(),
			self.handleRefreshLog()
		]);
	},

	handleTogglePoll: function() {
		this.autoPollEnabled = !this.autoPollEnabled;
		var btn = document.getElementById('hwqos-btn-autopoll');
		if (btn)
			btn.textContent = this.autoPollEnabled ? _('⏱ 自动刷新: 5s') : _('⏸ 已暂停自动刷新');
	},

	handleShowDiag: function() {
		var box = document.getElementById('hwqos-diag-box');
		if (!box) return;
		if (box.style.display !== 'none' && box.textContent) {
			box.style.display = 'none';
			return;
		}
		box.style.display = 'block';
		box.textContent = _('正在读取 QDMA1 / tc / nftables / xpon 实时硬件状态...');
		return fs.exec_direct(HELPER, ['status']).then(function(out) {
			box.textContent = (out || '').trim() || _('(无输出)');
		}).catch(function(err) {
			box.textContent = _('读取失败: ') + err.message;
		});
	},

	handleCalcRate: function() {
		var inp = document.getElementById('hwqos-calc-input');
		var measured = inp ? parseFloat(inp.value) : NaN;
		if (!measured || measured <= 0) {
			ui.addNotification(null, E('p', {}, _('请先输入测速得到的 15~20 秒稳态上行均值（例如 50M 签约实测稳态 56 Mbps 则输入 56）。')), 'warning');
			return;
		}
		var target = Math.max(1, Math.round(measured * 0.88));
		var rateField = document.getElementById('widget.cbid.airoha_hwqos.main.upload_mbit');
		if (rateField) {
			rateField.value = String(target);
			rateField.dispatchEvent(new Event('change', { bubbles: true }));
		}
		uci.set('airoha_hwqos', 'main', 'upload_mbit', String(target));
		ui.addNotification(null, E('p', {},
			_('已按稳态均值 %s Mbps × 88%% 计算出最佳整形值 %d Mbit/s 并填入，请点击「⚡ 一键开启硬件 QoS」或底部「保存并应用」生效。').format(measured, target)), 'info');
	},

	handleApplyPreset: function(name) {
		var self = this;
		var presets = {
			balanced: {
				label: _('均衡低延迟（默认）'),
				quanta: '2000 600 1500 3000 2000 4500',
				ele_mb: '8',
				ele_proto: 'smart',
				extra_p5: []
			},
			gaming: {
				label: _('竞技交互优先（Q5 15:1 压制 Q1，增量补齐 WebRTC/语音 3478-3481）'),
				quanta: '1500 400 1200 2500 1800 6000',
				ele_mb: '4',
				ele_proto: 'smart',
				extra_p5: ['3478-3481']
			},
			bulk_clamp: {
				label: _('强力压制下载机（Q1 压至 ~2.5% 保底防断连，空闲仍满速）'),
				quanta: '1800 250 1500 3500 2000 5000',
				ele_mb: '4',
				ele_proto: 'smart',
				extra_p5: []
			}
		};
		var p = presets[name];
		if (!p) return Promise.resolve();

		if (!uci.get('airoha_hwqos', 'main'))
			uci.add('airoha_hwqos', 'hwqos', 'main');

		var setVal = function(opt, val) {
			var el = document.getElementById('widget.cbid.airoha_hwqos.main.' + opt);
			if (el) {
				el.value = val;
				el.dispatchEvent(new Event('change', { bubbles: true }));
			}
			uci.set('airoha_hwqos', 'main', opt, val);
		};

		setVal('quanta', p.quanta);
		setVal('proxy_elephant_mb', p.ele_mb);
		setVal('proxy_elephant_proto', p.ele_proto);
		if (p.extra_p5.length > 0) {
			var p5El = document.getElementById('widget.cbid.airoha_hwqos.main.prio5_dport');
			var curP5 = (p5El ? p5El.value : (uci.get('airoha_hwqos', 'main', 'prio5_dport') || '22 3389 41641')).trim();
			var tokens = curP5 ? curP5.split(/[\s,]+/) : [];
			p.extra_p5.forEach(function(tok) {
				if (tokens.indexOf(tok) === -1) tokens.push(tok);
			});
			setVal('prio5_dport', tokens.join(' '));
		}

		var isEnabled = (uci.get('airoha_hwqos', 'main', 'enabled') === '1');
		return uci.save().then(function() {
			return uci.apply();
		}).catch(function() {
			/* 继续执行热重载或刷新状态 */
		}).then(function() {
			if (isEnabled)
				return fs.exec(HELPER, ['reload']);
			return { code: 0, stdout: '' };
		}).then(function(res) {
			if (isEnabled && res && res.code !== 0) {
				var errMsg = ((res.stdout || res.stderr) || '').trim();
				ui.addNotification(null, E('p', {},
					_('已保存预设「%s」，但硬件重载未就绪：%s').format(p.label, errMsg || ('exit ' + res.code))), 'warning');
			} else if (isEnabled) {
				ui.addNotification(null, E('p', {},
					_('已一键切换并即时热生效「%s」（你的自定义设备与端口均已保留）。').format(p.label)), 'info');
			} else {
				ui.addNotification(null, E('p', {},
					_('已保存预设「%s」（当前硬件 QoS 处于关闭状态，开启后即按此预设运行）。').format(p.label)), 'info');
			}
			return self.handleRefreshAll();
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, _('应用预设失败: %s').format(err.message)), 'danger');
		});
	},

	handleQuickToggle: function(turnOn) {
		var self = this;
		var rateField = document.getElementById('widget.cbid.airoha_hwqos.main.upload_mbit');
		var curRate = rateField ? parseInt(rateField.value, 10) : parseInt(uci.get('airoha_hwqos', 'main', 'upload_mbit') || '0', 10);

		if (turnOn && (!curRate || curRate <= 0)) {
			ui.addNotification(null, E('p', {},
				_('开启前请先设置「上行整形带宽 (Mbit/s)」（大于 0），可使用面板中的换算器按稳态测速均值的 88% 自动计算。')), 'warning');
			if (rateField) rateField.focus();
			return Promise.resolve();
		}

		if (!uci.get('airoha_hwqos', 'main'))
			uci.add('airoha_hwqos', 'hwqos', 'main');

		uci.set('airoha_hwqos', 'main', 'enabled', turnOn ? '1' : '0');
		if (turnOn && curRate > 0)
			uci.set('airoha_hwqos', 'main', 'upload_mbit', String(curRate));

		var enableChk = document.getElementById('widget.cbid.airoha_hwqos.main.enabled');
		if (enableChk) enableChk.checked = !!turnOn;

		return uci.save().then(function() {
			return uci.apply();
		}).catch(function() {
			/* 继续执行幂等脚本保证立即生效 */
		}).then(function() {
			return fs.exec(HELPER, [turnOn ? 'start' : 'stop']);
		}).then(function(res) {
			var msg = ((res && (res.stdout || res.stderr)) || '').trim();
			if (res && res.code !== 0) {
				ui.addNotification(null, E('p', {}, _('硬件 QoS 未能激活（安全护栏触发）：%s').format(msg || ('exit ' + res.code))), 'warning');
			} else if (msg) {
				ui.addNotification(null, E('p', {}, msg), 'info');
			}
			return self.handleRefreshAll();
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, _('切换硬件 QoS 失败: %s').format(err.message)), 'danger');
		});
	},

	handleSaveApply: function(ev, mode) {
		var self = this;
		return this.super('handleSaveApply', [ev, mode]).then(function() {
			return fs.exec(HELPER, ['reload']);
		}).then(function(res) {
			var msg = ((res && (res.stdout || res.stderr)) || '').trim();
			if (res && res.code !== 0) {
				ui.addNotification(null, E('p', {}, _('规则已保存但硬件尚未就绪：%s').format(msg || ('exit ' + res.code))), 'warning');
			}
			return self.handleRefreshAll();
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, _('应用硬件 QoS 规则出错: %s').format(err.message)), 'danger');
		});
	},

	render: function(data) {
		var self = this;
		var st = parseStatusJson(data ? data[1] : '{}');
		var initialLog = (data && data[2]) ? data[2] : '';
		var rates = this.computeRates(st);
		var lanHosts = Array.isArray(st.lan_hosts) ? st.lan_hosts : [];
		var m, s, o;

		if (!uci.get('airoha_hwqos', 'main'))
			uci.add('airoha_hwqos', 'hwqos', 'main');

		/* 仅在当前页面打开且浏览器标签页可见时按 5s 轻量刷新，关闭网页或切后台 0% CPU 开销 */
		poll.add(function() {
			if (!self.autoPollEnabled)
				return Promise.resolve();
			if (typeof document !== 'undefined' && document.visibilityState !== 'visible')
				return Promise.resolve();
			return self.refreshCardDom();
		}, 5);

		m = new form.Map('airoha_hwqos', _('原生硬件级 QoS (Airoha QDMA + PPE)'),
			_('基于 Linux 主线 HTB + ETS 硬件卸载与 Flowtable 优先级透传（补丁 708 + 999-05），通用于全部 AN7581 / AN7583 PON 机型。零私有内核模块、零后台常驻进程、下行 2.5G 线速零损，统一调度 PPE 硬转发流与 Honk 透明代理流量。'));
		m.readonly = !L.hasViewPermission();

		s = m.section(form.NamedSection, 'main', 'hwqos', _('硬件整形与四级无反转队列策略'));
		s.addremove = false;
		s.anonymous = false;

		s.tab('basic', _('基础设置'));
		s.tab('rules', _('分流与设备策略'));
		s.tab('advanced', _('高级硬件参数'));

		/* ---- Tab 1: 基础设置 ---- */
		o = s.taboption('basic', form.Flag, 'enabled', _('启用硬件 QoS'),
			_('关闭时自动清除 pon0 根队列与独立 nftables 分类表，100% 恢复原生硬件直通，无需重启。'));
		o.default = '0';
		o.rmempty = false;

		o = s.taboption('basic', form.Value, 'upload_mbit', _('上行整形带宽 (Mbit/s)'),
			_('必填（启用时 > 0）。运营商 BRAS 突发桶会拉高测速前 1~2 秒峰值，请按 15~20 秒稳态上行均值的 85%~90% 填写（例如 50M 签约稳态 ~56 Mbps 填 48；100M 签约稳态 ~110 Mbps 填 96）。'));
		o.datatype = 'uinteger';
		o.placeholder = '48';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			var en = this.section.formvalue(section_id, 'enabled');
			var v = parseInt(value, 10);
			if (isNaN(v) || v < 0 || v > 10000)
				return _('请输入 0 - 10000 之间的整数');
			if (en === '1' && v === 0)
				return _('启用硬件 QoS 时，上行整形带宽必须大于 0 Mbit/s');
			return true;
		};

		o = s.taboption('basic', form.Value, 'proxy_elephant_mb', _('代理/本机大象流自动沉降阈值 (MiB)'),
			_('针对未进 PPE 的 Honk 透明代理 (dae0) 及路由器本机出站连接：单连接累计上行超过该阈值后，自动从 Q3 单向沉降入 Q1 低优队列（位于 Q7/Q5 之后，不误杀高优流，先快后慢严格零 TCP 乱序）。填 0 关闭。'));
		o.datatype = 'uinteger';
		o.default = '8';
		o.placeholder = '8';
		o.rmempty = false;

		o = s.taboption('basic', form.ListValue, 'proxy_elephant_proto', _('大象流沉降作用协议'),
			_('推荐使用「TCP + UDP 智能双模」：TCP 按累计字节单向沉降，UDP 使用小包免疫 (<600B) + 双阈值施密特迟滞触发器（持续大包超速才锁存进 Q1 防乱序，停传 10s 自动恢复 Q3，不永久锁死 Hysteria2 / WireGuard / 语音游戏）。'));
		o.value('smart', _('TCP + UDP 智能双模（推荐：零乱序且 UDP 停传自动恢复 Q3）'));
		o.value('tcp', _('仅 TCP 单流（完全跳过 UDP 沉降）'));
		o.value('tcp_udp', _('TCP + UDP 累计字节（旧版硬压制，谨慎用于复用隧道）'));
		o.default = 'smart';
		o.rmempty = false;

		o = s.taboption('basic', form.Flag, 'trust_dscp_cs1', _('识别后台 DSCP CS1 自动让路'),
			_('只读识别客户端主动标记的 RFC 8325 后台流量（DSCP CS1=8，如 qBittorrent / Windows Update / Apple 后台同步）并归入 Q1 低优队列，绝不篡改线速 DSCP/ECN 字节。'));
		o.default = '1';
		o.rmempty = false;

		/* ---- Tab 2: 分流与设备策略 ---- */
		o = s.taboption('rules', form.Value, 'prio7_dport', _('Q7 严格优先控制端口 (SP + 熔断保护)'),
			_('仅限 DNS / NTP 等微带宽控制端口（空格分隔）。内置分桶速率帽防洪泛（超限自动回落 Q5 不丢包），且禁止填入 80/443 等大流量端口。'));
		o.default = '53 123 853';
		o.placeholder = '53 123 853';
		o.validate = validatePortList(false);

		o = s.taboption('rules', form.Value, 'prio5_dport', _('Q5 高优交互 / 游戏 / 语音端口 (WRR 高权)'),
			_('高交互实时业务端口（空格分隔，支持单端口与区间，如：22 3389 41641 27015-27050 3478-3481）。'));
		o.default = '22 3389 41641';
		o.placeholder = '22 3389 41641 27015-27050';
		o.validate = validatePortList(true);

		o = s.taboption('rules', form.Value, 'high_ip', _('Q5 高优主力设备 IPv4（可选）'),
			_('指定电竞主机或主力办公设备 IPv4（多个地址用空格分隔，或从下拉列表选择在线设备）。'));
		o.placeholder = '192.168.1.10';
		lanHosts.forEach(function(h) {
			o.value(h.ip, h.ip + (h.name ? ' (' + h.name + ')' : '') + ' [' + h.mac + ']');
		});
		o.validate = validateIpv4List;

		o = s.taboption('rules', form.Value, 'high_mac', _('Q5 高优主力设备 MAC（可选）'),
			_('指定高优设备源 MAC 地址（多个 MAC 用空格分隔，或下拉快选）。'));
		lanHosts.forEach(function(h) {
			o.value(h.mac, h.mac + ' (' + (h.name || h.ip) + ')');
		});
		o.validate = validateMacList;

		o = s.taboption('rules', form.Value, 'prio1_dport', _('Q1 低优后台 / BT 端口 (WRR 低权，可选)'),
			_('大流量下载/P2P 端口（空格分隔，如 6881-6889 51413）。空闲时仍可 100% 跑满上行，繁忙时自动为 Q3/Q5 让路。'));
		o.placeholder = '6881-6889 51413';
		o.validate = validatePortList(true);

		o = s.taboption('rules', form.Value, 'bulk_ip', _('Q1 低优下载设备 IPv4（如 NAS / 下载机，可选）'),
			_('将常驻上传/同步的 NAS 或下载机 IPv4 放入 Q1 低优队列（多个用空格分隔，或下拉快选），避免满速上传拖慢全家网络，且在 LAN 下行侧保持 7>5>3>1 单调无反转。'));
		o.placeholder = '192.168.1.200';
		lanHosts.forEach(function(h) {
			o.value(h.ip, h.ip + (h.name ? ' (' + h.name + ')' : '') + ' [' + h.mac + ']');
		});
		o.validate = validateIpv4List;

		o = s.taboption('rules', form.Value, 'bulk_mac', _('Q1 低优下载设备 MAC（可选）'),
			_('按源 MAC 指定 NAS / 下载机进入 Q1 低优队列（多个用空格分隔，或下拉快选）。'));
		lanHosts.forEach(function(h) {
			o.value(h.mac, h.mac + ' (' + (h.name || h.ip) + ')');
		});
		o.validate = validateMacList;

		/* ---- Tab 3: 高级硬件参数 ---- */
		o = s.taboption('advanced', form.Value, 'device', _('物理上行接口'),
			_('默认 pon0，兼容全系列 AN7581 / AN7583 PON 光猫机型。'));
		o.default = 'pon0';
		o.placeholder = 'pon0';
		o.rmempty = false;

		o = s.taboption('advanced', form.ListValue, 'channel', _('T-CONT QDMA 硬件通道'),
			_('推荐保持「自动检测」：优先从 airoha-xpon 数据面选取活跃的非 0 业务 T-CONT 通道。'));
		o.value('auto', _('自动检测 (auto)'));
		o.value('1', _('通道 1 (常见默认上网 T-CONT)'));
		o.value('2', _('通道 2'));
		o.value('3', _('通道 3'));
		o.value('0', _('通道 0 (与 OMCI/OAM 共享，不推荐)'));
		o.default = 'auto';
		o.rmempty = false;

		o = s.taboption('advanced', form.Flag, 'force_channel0', _('允许在通道 0 强制整形（高风险）'),
			_('仅当运营商 OLT 确实将唯一业务 T-CONT 分配在通道 0 时开启；配置过低带宽可能影响 OMCI 控制报文。'));
		o.default = '0';
		o.rmempty = false;

		o = s.taboption('advanced', form.Value, 'quanta', _('WRR 队列 Q0..Q5 硬件权重 (Quanta)'),
			_('6 个空格分隔整数，依次对应 Q0 Q1(低优) Q2 Q3(默认主力) Q4 Q5(高优交互)。默认：2000 600 1500 3000 2000 4500。'));
		o.default = '2000 600 1500 3000 2000 4500';
		o.placeholder = '2000 600 1500 3000 2000 4500';
		o.rmempty = false;
		o.validate = validateQuanta;

		var statusCard = this.buildDashboard(st, rates, m.readonly);
		var logCard = this.buildLogSection(initialLog, m.readonly);
		return m.render().then(function(mapEl) {
			return E('div', {}, [ statusCard, mapEl, logCard ]);
		});
	}
});
