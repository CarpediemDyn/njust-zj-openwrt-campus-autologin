'use strict';
'require view';
'require rpc';
'require form';
'require ui';
'require poll';

const status = rpc.declare({ object: 'campus', method: 'status', expect: {} });
const log = rpc.declare({ object: 'campus', method: 'log', expect: {} });
const act = rpc.declare({ object: 'campus', method: 'action', reject: true, params: ['name'] });
const saveCredentials = rpc.declare({ object: 'campus', method: 'credentials', reject: true, params: ['account', 'password'] });
const getLearning = rpc.declare({ object: 'campus', method: 'learn_status', expect: {} });
const learn = rpc.declare({ object: 'campus', method: 'learn', reject: true, params: ['name', 'group', 'days', 'id'] });
const dumpInterfaces = rpc.declare({ object: 'network.interface', method: 'dump', expect: { interface: [] } });

const states = {
	DISCONNECTED: '未连接', CONNECTING: '正在连接 Wi-Fi', NO_IP: '等待分配 IP',
	CHECKING: '正在检查网络', PORTAL_REQUIRED: '需要登录', AUTHENTICATING: '正在登录',
	VERIFYING: '正在确认联网', ONLINE: '已在线', NETWORK_ERROR: '网络异常',
	AUTH_FAILED: '登录失败', COOLDOWN: '等待重试', QUIET_WINDOW: '免打扰时段内'
};
const reasons = {
	no_association: '还没有连上 Wi-Fi 热点', no_carrier: '没有检测到网线连接',
	wired_disabled: '已停用网线接入', wireless_disabled: '已停用 Wi-Fi 中继',
	wired_device_invalid: '自动识别到的网卡不是有线网卡',
	wired_device_unavailable: '路由器还没有给这个接口分配网卡',
	wired_device_mismatch: '实际网卡与底层固定配置不一致（可改用自动识别）',
	auth_busy: '另一条线路正在登录', associating: '正在连接热点', awaiting_dhcp: '等待路由器获取 IP 地址',
	unusable_address: 'IP 地址暂不可用', ssid_not_allowed: '当前 Wi-Fi 不在「允许自动登录的校园网 Wi-Fi」里',
	probing: '正在检查网络', public_verified: '外网已通过两个独立网站验证',
	dns_unavailable: '上级网络的 DNS 暂时不可用', external_probes_inconclusive: '暂时无法确认外网是否可用',
	portal_unavailable: '校园网登录页暂时打不开', portal_changed: '校园网登录页与预期不符',
	observed_http_portal: '检测到校园网登录页，需要登录',
	credentials_missing: '还没有保存校园网账号和密码',
	campus_http_portal: '正在通过校园网登录页登录', trusted_profile: '正在通过 HTTPS 安全配置登录',
	second_login: '正在补登一次（清理被顶下线后的残留会话）',
	secure_profile_missing: '缺少 HTTPS 安全配置', profile_mismatch: '登录页参数与预期不符，已暂停登录以保护账号',
	password: '账号或密码错误', captcha: '需要输入验证码', account: '账号状态异常（欠费、停机或不存在）',
	device_limit: '同时在线的设备数已达上限', operator: '宽带运营商选择不正确',
	uncertain: '登录结果不确定', temporary: '校园网服务器暂时繁忙',
	unverified: '登录页已接受，但外网还没有通', retry_limit: '连续失败，已暂停',
	scheduled_blackout: '正处于断网免打扰时段，暂停自动登录', learn_retry: '正在检测断网时间，稍后再试',
	backoff: '等待下次尝试', retry_cooldown: '连续失败多次，改为间隔较长时间再试',
	verified: '登录后外网已确认连通', none: '还没有登录记录'
};

function dateText(s) { return s ? new Date(s * 1000).toLocaleString() : '—'; }
function button(text, handler) {
	return E('button', { type: 'button', 'class': 'btn cbi-button', click: ui.createHandlerFn(null, handler) }, text);
}
function flexRow(children) {
	return E('div', { style: 'display:flex;flex-wrap:wrap;gap:.5em;align-items:center;min-width:0;max-width:100%' }, children);
}
function table(rows) {
	return E('table', {
		'class': 'table', style: 'width:100%;table-layout:fixed;white-space:normal;overflow-wrap:anywhere'
	}, rows.map(([key, value]) => E('tr', { 'class': 'tr' }, [
		E('th', { 'class': 'th', scope: 'row', style: 'width:38%;white-space:normal' }, key),
		E('td', { 'class': 'td', style: 'white-space:normal;overflow-wrap:anywhere' }, String(value ?? '—'))
	])));
}

function statusPanel(title, selector, disabledReason) {
	const summary = E('summary', { style: 'cursor:pointer;font-weight:600;padding:.5em 0' });
	const body = E('div', { style: 'min-width:0' });
	const node = E('details', { style: 'min-width:0;max-width:100%;overflow-wrap:anywhere' }, [summary, body]);
	let disabled, runtimeDisabled = false, description = '';
	node.open = true;
	function label() {
		const hint = disabled ? (node.open ? '未启用，点击折叠' : '未启用，点击展开') : description;
		const text = hint ? title + '（' + hint + '）' : title;
		if (summary.textContent !== text) summary.textContent = text;
	}
	node.addEventListener('toggle', label);
	function update(sample) {
		// No sample is available while the monitor is starting or stopped.
		if (sample.interface || sample.reason || sample.state)
			runtimeDisabled = sample.interface === 'disabled' || sample.reason === disabledReason;
		const configured = selector.cfgvalue('main') ?? selector.default;
		const nextDisabled = configured === 'disabled' || runtimeDisabled;
		// Only the enabled/disabled transition decides the default; the 5 s poll never
		// overrides a panel the user opened or closed by hand.
		if (disabled !== nextDisabled) {
			disabled = nextDisabled;
			node.open = !disabled;
		}
		description = states[sample.state] || (sample.interface && sample.interface !== 'disabled' ? sample.interface : '') || '待检查';
		label();
		return disabled;
	}
	return { node, body, update };
}

const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
const validTime = /^(?:[01][0-9]|2[0-3]):[0-5][0-9]$/;

function nameError(value) {
	return value.trim() && new TextEncoder().encode(value.trim()).length <= 128 &&
		!/[\u0000-\u001f\u007f]/.test(value) ? true : '请填写有效的分组名称（最多 128 字节）';
}

function durationText(seconds) {
	seconds = Math.max(0, Number(seconds) || 0);
	return Math.floor(seconds / 3600) + ' 小时 ' + Math.floor(seconds % 3600 / 60) + ' 分钟';
}

function learningCard(map, serviceRunning, initial, refresh) {
	const summary = E('p', { 'aria-live': 'polite' });
	const group = E('input', {
		type: 'text', 'class': 'cbi-input-text', 'aria-label': '分组名称', placeholder: '分组名称',
		style: 'max-width:100%;box-sizing:border-box'
	});
	const choices = Object.fromEntries(weekdays.map((label, i) => [String(i + 1), label]));
	const days = new ui.Dropdown([], choices, {
		multiple: true, optional: true, display_items: 2, select_placeholder: '选择生效日期'
	});
	const start = button('开始 24 小时检测', async () => { await learn('start'); await refresh(); });
	const stop = button('停止检测', async () => { await learn('stop'); await refresh(); });
	let result = initial || {};
	const save = button('保存到生效日期', async () => {
		const name = group.value.trim(), selected = L.toArray(days.getValue());
		const validation = nameError(name);
		if (validation !== true) throw new Error(validation);
		if (!selected.length) throw new Error('请至少选择一天');
		await learn('apply', name, selected.join(','), result.id);
		window.location.reload();
	});
	const fields = E('div', { style: 'display:flex;gap:.5em;flex-wrap:wrap;align-items:center' },
		[group, days.render(), save]);
	// Always visible: this block must never be collapsible.
	const node = E('section', { style: 'margin:.6em 0 1em' }, [
		E('h4', {}, '自动检测断网与来网时间（24h）'),
		E('p', { 'class': 'cbi-section-descr' }, '让路由器连续观察 24 小时，自动找出学校每天的断网和来网时间，再一键生成免打扰规则。'),
		summary, flexRow([start, stop]), fields
	]);
	function draw(data) {
		result = data || {};
		const running = result.status === 'running';
		const complete = result.status === 'completed';
		const suffix = result.detected_off_time ? '，已识别断网时间 ' + result.detected_off_time : '';
		const messages = {
			running: '检测中（' + (result.worker === 'wired' ? '网线接入' : 'Wi-Fi 中继') + '） · 已运行 ' +
				durationText(result.elapsed) + ' · 剩余 ' + durationText(result.remaining) + suffix,
			completed: '检测完成 · ' + result.detected_off_time + ' ～ ' + result.detected_on_time,
			no_outage: '24 小时内未检测到持续断网时段',
			no_recovery: '24 小时内未检测到来网时间' + suffix,
			stopped: '检测已停止'
		};
		const applicable = complete && result.detected_off_time !== result.detected_on_time;
		const message = (messages[result.status] || '未运行') +
			(complete && !applicable ? '（两个时间落在同一分钟，请手动调整后新增规则）' : '');
		if (summary.textContent !== message) summary.textContent = message;
		start.hidden = running;
		start.disabled = !!map.readonly || !serviceRunning();
		stop.hidden = !running;
		stop.disabled = !!map.readonly;
		fields.hidden = !applicable || !!map.readonly;
		fields.style.display = fields.hidden ? 'none' : 'flex';
	}
	return { node, draw };
}

// Mirrors wired-device.sh closely enough to give instant feedback in the browser.
// The router performs the authoritative check.
function wiredNameOk(name) {
	return !!name && name !== 'lo' && /^[A-Za-z0-9_.-]{1,15}$/.test(name) &&
		!/^(apcli|wlan|ra[0-9]|rai[0-9]|rax[0-9])/.test(name);
}

return view.extend({
	load: function() {
		// GL.iNet's /ubus/ redirects to the vendor UI. Use the authenticated
		// LuCI dispatcher for this view, including its form and interface dump calls.
		if (rpc.getBaseURL() === '/ubus/') rpc.setBaseURL(L.url('admin/ubus'));
		return Promise.all([status(), dumpInterfaces(), getLearning()]);
	},
	render: async function(data) {
		let running = !!data[0].running;
		let lastDetected = data[0].detected || {};
		let lastDetail = data[0].detail || {};
		let ssidKey = null;

		// Interface name -> { device, ipv4 } from the live netifd dump.
		const ifaceData = {};
		(data[1] || []).forEach(i => {
			if (!i || !i.interface || i.interface === 'loopback') return;
			ifaceData[i.interface] = {
				device: i.l3_device || i.device || '',
				ipv4: ((i['ipv4-address'] || [])[0] || {}).address || ''
			};
		});
		const ifaceNames = Array.from(new Set(['wan', 'wwan'].concat(Object.keys(ifaceData),
			[lastDetected.wired_interface, lastDetected.wireless_interface].filter(n => n && n !== 'disabled' && n !== 'loopback'))));
		function ifaceLabel(name) {
			const info = ifaceData[name] || {};
			const parts = [info.device, info.ipv4].filter(Boolean);
			return name + '（' + (parts.length ? parts.join(' · ') : '未连接') + '）';
		}

		const map = new form.Map('campus_autologin', '校园网自动登录',
			'自动保持校园网在线，支持网线接入和 Wi-Fi 中继。选好宽带运营商、保存账号密码，再打开自动登录开关即可使用。');
		const section = map.section(form.NamedSection, 'main', 'campus', '基本设置');
		section.addremove = false;
		function field(type, key, title, description) {
			const opt = section.option(type, key, title);
			if (description) opt.description = description;
			return opt;
		}

		// A read-only row: shows live information but can never be edited or written to UCI.
		function readonlyRow(key, title, description) {
			const opt = field(form.DummyValue, key, title, description);
			const holder = E('div', { style: 'min-width:0;max-width:100%;overflow-wrap:anywhere' });
			opt.renderWidget = () => holder;
			opt.write = function() {};
			opt.remove = function() {};
			opt.holder = holder;
			return opt;
		}

		const enabledOpt = field(form.Flag, 'enabled', '开启校园网自动登录',
			'开启后，路由器发现掉线或需要登录时，会自动完成校园网登录。');
		enabledOpt.rmempty = false;

		// 路由器重启后自动运行 (procd boot flag, not stored in UCI)
		const boot = E('input', { type: 'checkbox', id: 'campus-boot' });
		const bootOpt = field(form.DummyValue, '_boot', '路由器重启后自动运行',
			'勾选后，路由器断电重启也会自动恢复登录监测，无需再来手动启动。');
		bootOpt.renderWidget = () => E('label', {}, [boot, ' 重启后自动运行']);
		bootOpt.write = function() {};
		bootOpt.remove = function() {};

		const op = field(form.ListValue, 'operator', '宽带运营商', '账号后缀会自动附加，只需在下面填写原始账号。');
		op.default = 'cmcc';
		op.value('cmcc', '中国移动（自动附加 @cmcc）');
		op.value('telecom', '中国电信（自动附加 @telecom）');
		op.value('unicom', '中国联通（自动附加 @unicom）');
		op.value('campus', '校园网（无后缀）');

		const wired = field(form.ListValue, 'wired_interface', '网线接入接口（有线）',
			'括号里是网卡名和当前 IP，哪个接了校园网一目了然。大多数情况保持 wan 即可。');
		wired.default = 'wan';
		wired.value('disabled', '停用网线接入');
		ifaceNames.forEach(name => wired.value(name, ifaceLabel(name)));

		const wiredRo = readonlyRow('_wired_device_ro', '有线底层网卡（自动识别）',
			'由路由器根据上面的接口自动读取，不能手动修改，换路由器也不会因网卡名不同而失败。');
		function wiredText() {
			const sel = wired.formvalue('main') || wired.cfgvalue('main') || 'wan';
			if (sel === 'disabled') return '已停用网线接入';
			let dev = '';
			if (lastDetected.wired_interface === sel && lastDetected.wired_device) dev = lastDetected.wired_device;
			else if (wiredNameOk((ifaceData[sel] || {}).device)) dev = ifaceData[sel].device;
			if (!dev) {
				if (lastDetected.wired_interface === sel && reasons[lastDetected.wired_device_reason])
					return '暂未识别到网卡（' + reasons[lastDetected.wired_device_reason] + '）';
				return '暂未识别到有效有线网卡（请确认 ' + sel + ' 已接入网线且不是无线/回环接口）';
			}
			const pinned = lastDetected.wired_device_config;
			let text = dev + '（自动识别）';
			if (pinned && pinned !== 'auto' && pinned !== dev)
				text += '；注意：底层配置仍固定为 ' + pinned + '，建议改回自动识别';
			return text;
		}
		function updateWiredRo() {
			const text = wiredText();
			if (wiredRo.holder.textContent !== text) wiredRo.holder.textContent = text;
		}
		wired.onchange = function() { updateWiredRo(); updatePolicy(); };

		const net = field(form.ListValue, 'interface', 'Wi-Fi 中继接口（无线）',
			'只有通过 Wi-Fi 中继上校园网时才需要选择；不用中继就保持「停用」。');
		net.default = 'disabled';
		net.value('disabled', '停用 Wi-Fi 中继');
		ifaceNames.forEach(name => net.value(name, ifaceLabel(name)));
		net.onchange = function() { ssidKey = null; updateSsidRo(); };

		const ssidRo = readonlyRow('_detected_ssid', '当前已连的 Wi-Fi 热点',
			'路由器自动读取到的热点名，可一键加入下面的允许列表，避免手输拼错。');
		const ssidOpt = field(form.DynamicList, 'ssid', '允许自动登录的校园网 Wi-Fi',
			'只有连接到这里列出的 Wi-Fi 时才会发送账号密码，防止误连其他热点。仅启用 Wi-Fi 中继时生效。');
		function currentSsids() {
			const el = ssidOpt.getUIElement('main');
			return el ? L.toArray(el.getValue()).filter(Boolean) : L.toArray(ssidOpt.cfgvalue('main')).filter(Boolean);
		}
		function addSsid(value) {
			const el = ssidOpt.getUIElement('main');
			if (!el) return false;
			if (currentSsids().includes(value)) return true;
			if (typeof el.addItem === 'function') {
				el.addItem(el.node, value);
				return true;
			}
			const input = el.node && el.node.querySelector('.add-item input');
			const add = el.node && el.node.querySelector('.add-item .cbi-button-add, .add-item .btn, .add-item button');
			if (input && add) {
				input.value = value;
				add.click();
				return true;
			}
			if (typeof el.setValue === 'function') {
				el.setValue(currentSsids().concat([value]));
				return true;
			}
			return false;
		}
		function updateSsidRo() {
			const liveSsid = lastDetected.wireless_ssid || lastDetail.ssid || '';
			const listed = !!liveSsid && currentSsids().includes(liveSsid);
			const wirelessSel = net.formvalue('main') || net.cfgvalue('main') || 'disabled';
			const key = [liveSsid, listed, wirelessSel === 'disabled'].join('|');
			if (key === ssidKey) return;
			ssidKey = key;
			if (!liveSsid) {
				ssidRo.holder.replaceChildren(E('span', {}, wirelessSel === 'disabled'
					? '尚未启用 Wi-Fi 中继；选择中继接口并保存后，这里会显示当前连接的热点。'
					: '暂未连接到热点，请先在路由器的中继设置里连上校园网 Wi-Fi。'));
				return;
			}
			const addButton = E('button', {
				type: 'button', 'class': 'btn cbi-button cbi-button-action',
				click: ui.createHandlerFn(null, () => {
					if (!addSsid(liveSsid)) throw new Error('无法自动加入，请手动在下方输入热点名称');
					ssidKey = null; updateSsidRo();
					ui.addNotification(null, E('p', {}, '已加入「' + liveSsid + '」，请点击页面底部的「保存并应用」生效。'), 'info');
				})
			}, listed ? '已在允许列表中' : '一键加入允许列表');
			if (listed) addButton.disabled = true;
			ssidRo.holder.replaceChildren(flexRow([E('strong', {}, liveSsid), addButton]));
		}

		// 账号与密码
		const stored = E('span');
		const account = E('input', {
			type: 'text', autocomplete: 'off', placeholder: '校园网账号（学号）', 'class': 'cbi-input-text',
			style: 'flex:1 1 11em;min-width:0;max-width:100%;box-sizing:border-box'
		});
		const pwd = E('input', {
			type: 'password', autocomplete: 'new-password', placeholder: '校园网密码', 'class': 'cbi-input-password',
			style: 'flex:1 1 11em;min-width:0;max-width:100%;box-sizing:border-box'
		});
		const secureUi = window.location.protocol === 'https:';
		const httpsUrl = 'https://' + window.location.host + window.location.pathname + window.location.search;
		const credCard = E('div', { 'class': 'cbi-section', style: 'min-width:0;max-width:100%' }, [
			E('h3', {}, '校园网账号与密码'),
			E('p', {}, [stored, '。只需填写原始账号（学号），不用手动加 @cmcc 等后缀，后缀会按上面的「宽带运营商」自动补上。同时填写账号和密码再保存，即可替换已保存的内容。']),
			...(secureUi ? [flexRow([account, pwd, button('保存账号和密码', async () => {
				if (!/^[A-Za-z0-9._-]{1,64}$/.test(account.value) || !pwd.value) throw new Error('请填写有效的账号和密码');
				await saveCredentials(account.value, pwd.value); pwd.value = ''; account.value = '';
				ui.addNotification(null, E('p', {}, '校园网账号和密码已安全保存。'), 'info');
				await refresh();
			})])] : [E('p', {}, ['为保护密码，请使用 HTTPS 管理地址保存：', E('a', { href: httpsUrl }, httpsUrl)])])
		]);
		const schedules = map.section(form.TableSection, 'schedule', '断网免打扰时段',
			'学校固定断网的时间段（如夜间）可以在这里设置，期间路由器不会反复尝试登录。新装默认没有规则。');
		schedules.anonymous = true;
		schedules.addremove = true;
		const enabled = schedules.option(form.Flag, 'enabled', '启用');
		enabled.default = '0';
		enabled.rmempty = false;
		const name = schedules.option(form.Value, 'name', '分组名称');
		name.rmempty = false;
		name.validate = (sid, value) => nameError(value);
		const dayField = schedules.option(form.MultiValue, 'days', '生效日期');
		dayField.rmempty = false;
		dayField.display_size = 2;
		dayField.placeholder = '选择日期';
		weekdays.forEach((label, i) => dayField.value(String(i + 1), label));
		dayField.validate = (sid, value) =>
			L.toArray(value).length > 0 && L.toArray(value).every(day => /^[1-7]$/.test(day)) || '请至少选择一天';
		const off = schedules.option(form.Value, 'off_time', '断网时间');
		const on = schedules.option(form.Value, 'on_time', '来网时间');
		for (const [field, other, example] of [[off, on, '23:30'], [on, off, '06:00']]) {
			field.rmempty = false;
			field.placeholder = example;
			field.size = 5;
			field.onchange = (event, sid) => other.getUIElement(sid)?.triggerValidation();
			field.validate = (sid, value) => {
				if (!validTime.test(value)) return '请输入 24 小时时间（HH:MM）';
				return value !== other.formvalue(sid) || '断网与来网时间不能相同';
			};
		}
		const learning = learningCard(map, () => running, data[2], refresh);
		let schedNode = null;
		const renderSchedules = schedules.render.bind(schedules);
		schedules.render = async () => {
			const element = await renderSchedules();
			element.insertBefore(learning.node, element.querySelector('.cbi-section-table'));
			schedNode = element;
			return element;
		};

		// 实时状态
		const wiredStatus = statusPanel('有线校园网', wired, 'wired_disabled');
		const wirelessStatus = statusPanel('无线中继', net, 'wireless_disabled');
		const service = E('p');
		const live = E('div', {}, [wiredStatus.node, wirelessStatus.node]);

		// 运行策略说明（只读）: collapsed by default and never touched by the poll.
		const policyBody = E('div', { style: 'min-width:0' });
		const policy = E('details', { style: 'min-width:0;max-width:100%;overflow-wrap:anywhere;margin:.6em 0' }, [
			E('summary', { style: 'cursor:pointer;font-weight:600;padding:.5em 0' }, '运行策略说明（只读，点击展开查看内置参数）'),
			policyBody
		]);
		policy.open = false;
		function updatePolicy() {
			const d = lastDetected || {};
			const basipNote = ({
				portal: '已从校园网登录页跳转参数自动获取',
				config: '底层配置值'
			})[d.basip_source] || '默认值，出现登录页跳转时会自动获取';
			policyBody.replaceChildren(
				E('p', { 'class': 'cbi-section-descr' }, '以下参数已使用经过验证的稳定值，只供查看，不能在页面上修改，避免改得太频繁被校园网封禁、或改得太大导致长时间不重连。'),
				table([
					['认证服务器地址', (d.server || '172.25.255.6') + '（内置安全锁定）'],
					['接入网关 IP（basip）', (d.basip || '172.25.255.12') + '（' + basipNote + '）'],
					['认证传输通道', d.auth_mode === 'https'
						? '严格 HTTPS 证书固定模式（底层已配置）'
						: '校园网受限 HTTP 通道（172.25.255.6:801，内置锁定，避免误切严格 HTTPS 导致不可用）'],
					['有线底层网卡', wiredText()],
					['掉线后自动重新登录', d.recover === 0 ? '已关闭（底层配置）' : '已开启（内置推荐）'],
					['正常检查间隔', (d.interval ?? 60) + ' 秒'],
					['异常复检间隔', (d.quick ?? 8) + ' 秒'],
					['单次探测超时', (d.timeout ?? 4) + ' 秒'],
					['快速重试次数', (d.attempts ?? 3) + ' 次'],
					['长间隔重试上限', (d.ceiling ?? 900) + ' 秒']
				]),
				E('p', { 'class': 'cbi-section-descr' }, '高级用户仍可通过路由器上的 UCI 配置（/etc/config/campus_autologin）调整，升级时会原样保留。')
			);
		}

		const record = E('pre', { style: 'white-space:pre-wrap;max-height:18em;overflow:auto;max-width:100%' });

		function draw(result) {
			running = !!result.running;
			lastDetected = result.detected || lastDetected || {};
			lastDetail = result.detail || {};
			service.textContent = '自动登录服务：' + (running ? '运行中' : '已停止');
			boot.checked = !!result.boot;
			stored.textContent = result.credentials ? '已安全保存账号和密码' : '尚未保存账号和密码';
			function rows(d, disabled, wireless) {
				const history = [['上次登录时间', dateText(d.last_auth)], ['上次登录结果', reasons[d.last_result] || d.last_result]];
				if (disabled) return [['监测状态', '未启用'], ...history, ['下次检查时间', '—']];
				return [
					['监测状态', running ? (d.state ? '监测中' : '等待状态') : '已停止'],
					['当前网口', [d.interface, d.device].filter(Boolean).join(' / ')],
					...(wireless ? [['当前热点', d.ssid]] : []),
					['连接方式', ({ wired: '网线接入', associated: 'Wi-Fi 已连接', down: 'Wi-Fi 未连接' })[d.wireless]],
					['IPv4 地址', d.ipv4], ['DNS 状态', ({ ok: '正常', failed: '异常' })[d.dns] || '等待检查'],
					['外网连通状态', ({ online: '已连通', unverified: '未连通' })[d.internet] || '等待检查'],
					['登录状态', states[d.state]], ['状态说明', reasons[d.reason] || d.reason], ...history,
					['连续失败次数', d.failures],
					['下次检查时间', result.running ? dateText(d.next_check) : '—'],
					...(d.schedule_clock === 'unsynced' ? [['免打扰时段', '路由器时间尚未同步，暂时不会按免打扰时段暂停']] : [])
				];
			}
			function updateStatus(panel, d, wireless) {
				d = d || {};
				const disabled = panel.update(d);
				panel.body.replaceChildren(table(rows(d, disabled, wireless)));
			}
			updateStatus(wiredStatus, result.wired, false);
			updateStatus(wirelessStatus, result.detail, true);
			updateWiredRo(); updateSsidRo(); updatePolicy();
		}
		async function refresh() {
			const [current, detection] = await Promise.all([status(), getLearning()]);
			draw(current); learning.draw(detection);
		}
		async function command(nameKey) { await act(nameKey); await refresh(); }
		boot.addEventListener('change', async () => {
			try { await command(boot.checked ? 'enable' : 'disable'); }
			catch (e) { ui.addNotification(null, E('p', {}, String(e))); await refresh(); }
		});

		const formNode = await map.render();
		if (schedNode && schedNode.parentNode) schedNode.parentNode.insertBefore(credCard, schedNode);
		else formNode.appendChild(credCard);
		draw(data[0]); learning.draw(data[2]); poll.add(refresh, 5);
		const actions = flexRow(Object.entries({
			check: '立即检查网络', auth: '立即登录一次', start: '启动服务', stop: '停止服务', restart: '重启服务'
		}).map(([k, v]) => button(v, () => command(k))));
		return E('div', { style: 'min-width:0;max-width:100%' }, [
			formNode, E('h3', {}, '实时状态'), service,
			E('div', { 'class': 'cbi-section' }, [actions]), live, policy,
			E('h3', {}, '运行日志'),
			flexRow([
				button('查看日志', async () => { record.textContent = (await log()).lines || '暂无记录'; }),
				button('清空日志', async () => { await command('clear'); record.textContent = ''; })
			]), record
		]);
	}
});
