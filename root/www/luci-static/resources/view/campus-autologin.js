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
const dumpInterfaces = rpc.declare({ object: 'network.interface', method: 'dump', expect: { interface: [] } });
const states = {
	DISCONNECTED: '上游未连接', CONNECTING: '无线关联中', NO_IP: '等待 DHCP',
	CHECKING: '检测中', PORTAL_REQUIRED: '需要门户认证', AUTHENTICATING: '正在认证',
	VERIFYING: '正在验证公网', ONLINE: '公网已验证', NETWORK_ERROR: '网络异常',
	AUTH_FAILED: '认证失败', COOLDOWN: '退避等待'
};
const reasons = {
	no_association: '未关联上游热点', no_carrier: '未检测到网线链路',
	wired_disabled: '有线监测已停用', wireless_disabled: '无线监测已停用',
	wired_device_mismatch: '实际出口与有线设备配置不符', auth_busy: '另一条链路正在认证', associating: '正在关联热点', awaiting_dhcp: '等待有效租约',
	unusable_address: '地址尚不可用', ssid_not_allowed: 'SSID 未列入白名单', probing: '正在检测',
	public_verified: '两个独立端点通过验证', dns_unavailable: '上游 DNS 不可用',
	external_probes_inconclusive: '公网探测结果不足', portal_unavailable: '门户暂时无法访问',
	portal_changed: '门户页面与记录不符', observed_http_portal: '发现已知校园门户',
	credentials_missing: '尚未保存校园网凭据',
	campus_http_portal: '正在通过受限 HTTP 门户认证', trusted_profile: '正在通过 HTTPS 信任配置认证',
	second_login: '正在进行二次认证（清理被顶下后的残留会话）',
	secure_profile_missing: '缺少经核验的 HTTPS 认证配置', profile_mismatch: '安全配置、门户或动态参数未通过核验',
	password: '账号或密码错误', captcha: '需要验证码', account: '账号状态异常', device_limit: '设备数受限',
	operator: '运营商不符', uncertain: '提交结果未知，已停止重试', temporary: '服务器暂时繁忙',
	unverified: '门户接受登录，公网复验未通过', retry_limit: '达到重试上限',
	backoff: '等待下次尝试', verified: '认证后公网已验证', none: '尚无认证记录'
};
function dateText(s) { return s ? new Date(s * 1000).toLocaleString() : '—'; }
function button(text, handler) {
	return E('button', { type: 'button', 'class': 'btn cbi-button', click: ui.createHandlerFn(null, handler) }, text);
}
return view.extend({
	load: function() {
		// GL.iNet's /ubus/ redirects to the vendor UI. Use the authenticated
		// LuCI dispatcher for this view, including its form and interface dump calls.
		if (rpc.getBaseURL() === '/ubus/') rpc.setBaseURL(L.url('admin/ubus'));
		return Promise.all([status(), dumpInterfaces()]);
	},
	render: async function(data) {
		const map = new form.Map('campus_autologin', '校园网自动认证');
		const section = map.section(form.NamedSection, 'main', 'campus', '基本设置');
		section.addremove = false;
		function field(type, key, title) { return section.option(type, key, title); }
		field(form.Flag, 'enabled', '启用自动认证').rmempty = false;
		field(form.Flag, 'recover', '会话失效后自动重新认证').rmempty = false;
		const authMode = field(form.ListValue, 'auth_mode', '认证传输模式');
		authMode.default = 'http_campus';
		authMode.value('http_campus', '校园网受限 HTTP（172.25.255.6:801）');
		authMode.value('https', '严格 HTTPS 证书固定（需预置信任目录）');
		const ifaces = Array.from(new Set(
			['wan', 'wwan'].concat((data[1] || []).map(i => i && i.interface).filter(n => n && n !== 'loopback'))
		));
		const wired = field(form.ListValue, 'wired_interface', '有线校园网上游接口');
		wired.default = 'wan';
		wired.value('disabled', '停用');
		ifaces.forEach(name => wired.value(name));
		const wiredDevice = field(form.Value, 'wired_device', '有线底层设备');
		wiredDevice.default = 'eth0';
		const net = field(form.ListValue, 'interface', '无线校园网上游接口');
		net.default = 'disabled';
		net.value('disabled', '停用');
		ifaces.forEach(name => net.value(name));
		field(form.DynamicList, 'ssid', '校园网 SSID 白名单');
		field(form.DynamicList, 'server', '认证服务器 IP 白名单').datatype = 'ip4addr';
		const basip = field(form.Value, 'basip', '接入服务器 IP（basip）');
		basip.datatype = 'ip4addr';
		basip.placeholder = '172.25.255.12';
		basip.rmempty = true;
		const op = field(form.ListValue, 'operator', '运营商');
		op.default = 'cmcc';
		op.value('cmcc', '中国移动（@cmcc）');
		op.value('telecom', '中国电信（@telecom）');
		op.value('unicom', '中国联通（@unicom）');
		op.value('campus', '校园网（无后缀）');
		for (const [key, title, lo, hi] of [
			['interval','正常检测间隔（秒）',5,86400], ['quick','异常复检间隔（秒）',2,300],
			['timeout','单次探测超时（秒）',1,20], ['attempts','最大认证尝试次数',1,10],
			['ceiling','退避上限（秒）',10,86400]]) {
			const opt = field(form.Value, key, title); opt.datatype = 'range(' + lo + ',' + hi + ')'; opt.rmempty = false;
		}
		const live = E('div'), record = E('pre', {style:'white-space:pre-wrap;max-height:18em;overflow:auto'});
		const boot = E('input', {type:'checkbox'});
		const account = E('input',{type:'text', autocomplete:'off', placeholder:'校园网账号'});
		const pwd = E('input',{type:'password', autocomplete:'new-password', placeholder:'校园网密码'});
		const stored = E('span');
		const secureUi = window.location.protocol === 'https:';
		function draw(result) {
			
			boot.checked = !!result.boot;
			stored.textContent = result.credentials ? '已保存凭据' : '尚未保存凭据';
			function rows(d) { return [
				['服务',result.running?'运行中':'已停止'],['上游接口',[d.interface,d.device].filter(Boolean).join(' / ')],
				['热点',d.ssid],['链路类型',({wired:'有线',associated:'无线已关联',down:'无线未连接'})[d.wireless]],
				['IPv4',d.ipv4],['DNS',({ok:'可用',failed:'异常'})[d.dns]||'待检测'],
				['互联网',({online:'已验证',unverified:'未验证'})[d.internet]||'待检测'],
				['认证状态',states[d.state]],['原因',reasons[d.reason]||d.reason],['上次认证',dateText(d.last_auth)],
				['上次结果',reasons[d.last_result]||d.last_result],['连续认证失败',d.failures],
				['下次检测',result.running?dateText(d.next_check):'—']
			]; }
			function table(d) {
				return E('table',{'class':'table'},rows(d || {}).map(p=>E('tr',{'class':'tr'},[
					E('th',{'class':'th'},p[0]),E('td',{'class':'td'},String(p[1] ?? '—'))])));
			}
			live.replaceChildren(E('h4',{},'有线校园网'),table(result.wired),
				E('h4',{},'无线中继'),table(result.detail));
		}
		async function refresh(){ draw(await status()); }
		async function command(name){ await act(name); await refresh(); }
		boot.addEventListener('change',async()=>{ try { await command(boot.checked?'enable':'disable'); }
			catch(e){ui.addNotification(null,E('p',{},String(e))); await refresh();} });
		draw(data[0]); poll.add(refresh,5);
		const httpsUrl = 'https://' + window.location.host + window.location.pathname + window.location.search;
		return E('div',{},[await map.render(), E('h3',{},'实时状态'),live,
			E('label',{},[boot,' 开机启动']),E('div',{'class':'cbi-section'},[
				...Object.entries({check:'立即检测',auth:'手动认证',start:'启动',stop:'停止',restart:'重启'}).map(([k,v])=>button(v,()=>command(k)))
			]),E('h3',{},'校园网凭据'),E('p',{},[stored,'。同时填写账号和密码可替换已保存的凭据（只需填原始账号，后缀由上方运营商选项自动附加）。']),
			...(secureUi ? [account,' ',pwd,' ',button('保存凭据',async()=>{
				if (!/^[A-Za-z0-9._-]{1,64}$/.test(account.value) || !pwd.value) throw new Error('请填写有效账号和密码');
				await saveCredentials(account.value,pwd.value); pwd.value=''; account.value='';
				ui.addNotification(null, E('p', {}, '校园网凭据已保存。'), 'info');
				await refresh();
			})] : [E('p',{},['请使用 HTTPS 管理地址保存凭据：', E('a', {href: httpsUrl}, httpsUrl)])]),E('h3',{},'运行日志'),button('查看日志',async()=>{record.textContent=(await log()).lines || '暂无记录';}),
			button('清除日志',async()=>{await command('clear');record.textContent='';}),record]);
	}
});

