#!/bin/sh
# End-to-end local harness for site-auth using a real local HTTP mock Dr.COM server.
set -eu
cd "$(dirname "$0")/.."
base=$PWD
tmp=$(mktemp -d)
server_pid=
cleanup() {
	[ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || :
	rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/bin" "$tmp/etc/campus-autologin" "$tmp/tmp/campus-autologin/wired" "$tmp/sys/class/net/eth0" "$tmp/sys/class/net/eth1" "$tmp/sys/class/net/eth2/wireless" "$tmp/sys/class/net/apclii0" "$tmp/lib"

# Minimal OpenWrt /lib/functions.sh shim
cat >"$tmp/lib/functions.sh" <<'EOF'
config_load() { :; }
config_foreach() {
	if [ "${MOCK_QUIET:-0}" = 1 ] && [ "$2" = schedule ]; then "$1" night; fi
}
config_get() {
	local val=
	case "$3" in enabled) val=1;; off_time) val=23:30;; on_time) val=06:00;; esac
	eval "$1=\$val"
}
config_list_foreach() {
	local section=$1 option=$2 fn=$3 vals item
	case "$option" in
		days) vals=1;;
		server) vals=${MOCK_SERVERS:-172.25.255.6};;
		ssid) vals=${MOCK_SSIDS:-xx-xxx-5G};;
		*) vals=;;
	esac
	for item in $vals; do "$fn" "$item"; done
}
EOF

# UCI shim
cat >"$tmp/bin/uci" <<'EOF'
#!/bin/sh
[ "${1:-}" = -q ] && shift
[ "${1:-}" = get ] && shift
case "$1" in
	campus_autologin.main.auth_mode) printf '%s\n' "${MOCK_AUTH_MODE:-http_campus}";;
	campus_autologin.main.operator) printf '%s\n' "${MOCK_OPERATOR:-cmcc}";;
	campus_autologin.main.wired_device) printf '%s\n' "${MOCK_WIRED_DEV-eth0}";;
	campus_autologin.main.wired_interface) printf '%s\n' "${MOCK_WIRED_IFACE:-wan}";;
	campus_autologin.main.basip) printf '%s\n' "${MOCK_BASIP-172.25.255.12}";;
	*) exit 1;;
esac
EOF

# ubus shim
cat >"$tmp/bin/ubus" <<'EOF'
#!/bin/sh
if [ "${MOCK_NO_L3:-0}" = 1 ]; then
	printf '{"device":"%s","ipv4-address":[{"address":"%s"}]}\n' "${MOCK_DEV:-eth0}" "${MOCK_ADDR:-192.0.2.10}"
else
	printf '{"l3_device":"%s","ipv4-address":[{"address":"%s"}]}\n' "${MOCK_DEV:-eth0}" "${MOCK_ADDR:-192.0.2.10}"
fi
EOF

# iw shim
cat >"$tmp/bin/iw" <<'EOF'
#!/bin/sh
if [ "${3:-}" = info ]; then
	case "${2:-}" in apclii0) exit 0;; *) exit 1;; esac
fi
printf 'Connected to 00:11:22:33:44:55 (on %s)\n\tSSID: %s\n' "${2:-apclii0}" "${MOCK_LIVE_SSID:-xx-xxx-5G}"
EOF

# ls shim (emulates root UID=0 while preserving real mode bits for -ln checks)
REAL_LS=/bin/ls
[ -x "$REAL_LS" ] || REAL_LS=/usr/bin/ls
cat >"$tmp/bin/ls" <<EOF
#!/bin/sh
if [ "\${1:-}" = -ln ]; then
	"$REAL_LS" "\$@" | awk '{\$3="0"; print}'
else
	exec "$REAL_LS" "\$@"
fi
EOF

# jsonfilter shim backed by python3
cat >"$tmp/bin/jsonfilter" <<'EOF'
#!/usr/bin/env python3
import json, sys
data = None
expr = None
i = 1
while i < len(sys.argv):
    a = sys.argv[i]
    if a == '-i':
        data = open(sys.argv[i+1], 'r', encoding='utf-8').read()
        i += 2
    elif a == '-s':
        data = sys.argv[i+1]
        i += 2
    elif a == '-e':
        expr = sys.argv[i+1]
        i += 2
    else:
        i += 1
obj = json.loads(data)
if expr == '@':
    sys.exit(0)
if expr == '@["ipv4-address"][0].address':
    v = obj["ipv4-address"][0]["address"]
else:
    parts = expr.lstrip('@.').split('.')
    v = obj
    for p in parts:
        if isinstance(v, dict) and p in v:
            v = v[p]
        else:
            sys.exit(1)
if v is None:
    sys.exit(1)
print(v)
EOF

# Start local Python mock Dr.COM server on ephemeral loopback port
cat >"$tmp/mock_server.py" <<'EOF'
import gzip, json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

state_file = sys.argv[1]
log_file = sys.argv[2]

class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        cfg = json.loads(open(state_file, encoding='utf-8').read())
        u = urllib.parse.urlsplit(self.path)
        qs = urllib.parse.parse_qs(u.query, keep_blank_values=True)
        with open(log_file, 'a', encoding='utf-8') as f:
            f.write(json.dumps({'path': u.path, 'query': {k: v[0] for k, v in qs.items()}}, ensure_ascii=False) + '\n')
        if u.path == '/a41.js':
            body = f"var enableHttps=0;\nvar epHTTPPort=801;\nvar page_data_encrypt='{cfg.get('encrypt', '0')}';\n".encode()
            if cfg.get('gzip_a41'):
                body = gzip.compress(body)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        if u.path == '/eportal/portal/page/loadConfig':
            payload = {
                'code': 1,
                'msg': 'ok',
                'data': {
                    'login_method': cfg.get('login_method', '1'),
                    'account_prefix': cfg.get('account_prefix', '0'),
                    'en_md5': cfg.get('en_md5', '0'),
                    'enable_https': cfg.get('enable_https', '0'),
                    'ep_http_port': cfg.get('ep_http_port', '801'),
                    'domain_name': '',
                    'program_index': 'jXvHaI1725602229',
                    'page_index': 'pIVVqd1725602260',
                }
            }
            cb = qs.get('callback', ['dr1003'])[0]
            body = f"{cb}({json.dumps(payload, ensure_ascii=False)});".encode()
            if cfg.get('gzip_cfg'):
                body = gzip.compress(body)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        if u.path == '/eportal/portal/login':
            if cfg.get('login_status', 200) != 200:
                self.send_response(cfg['login_status'])
                self.end_headers()
                return
            cb = qs.get('callback', ['dr1003'])[0]
            reply = cfg.get('login_reply', {'result': '1', 'msg': 'Portal协议认证成功！'})
            body = f"{cb}({json.dumps(reply, ensure_ascii=False)})".encode()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        if u.path == '/eportal/portal/err_code':
            cb = qs.get('callback', ['dr1003'])[0]
            err_reply = cfg.get('err_reply', {'result': 1, 'error_prompt_zh': 'AC认证失败'})
            body = f"{cb}({json.dumps(err_reply, ensure_ascii=False)})".encode()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

srv = HTTPServer(('127.0.0.1', 0), H)
print(srv.server_port, flush=True)
srv.serve_forever()
EOF

printf '{}' >"$tmp/state.json"
: >"$tmp/requests.jsonl"
python3 "$tmp/mock_server.py" "$tmp/state.json" "$tmp/requests.jsonl" >"$tmp/port" &
server_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$tmp/port" ] && break; sleep 0.1; done
PORT=$(cat "$tmp/port")

# curl wrapper: enforces --interface / --noproxy / fixed 172.25.255.6, rejects secrets in argv, redirects to 127.0.0.1:$PORT
cat >"$tmp/bin/curl" <<EOF
#!/bin/sh
set -eu
for arg in "\$@"; do
	case "\$arg" in
		*SecretPwd*) echo "LEAKED PASSWORD IN ARGV" >&2; exit 99;;
	esac
done
args=""
real_url=""
for arg in "\$@"; do
	case "\$arg" in
		--interface) skip_next=1; continue;;
		if!*) continue;;
		http://172.25.255.6:80/*) real_url="http://127.0.0.1:$PORT/\${arg#http://172.25.255.6:80/}";;
		http://172.25.255.6:801/*) real_url="http://127.0.0.1:$PORT/\${arg#http://172.25.255.6:801/}";;
	esac
done
# Strip --interface <val> and rewrite target URL to loopback mock server
exec python3 - "$PORT" "\$@" <<'PY'
import os, sys
port = sys.argv[1]
raw = sys.argv[2:]
out = []
i = 0
while i < len(raw):
    if raw[i] == '--interface':
        assert raw[i+1].startswith('if!'), f'missing if! prefix: {raw[i+1]}'
        i += 2
        continue
    v = raw[i]
    if v.startswith('http://172.25.255.6:80/'):
        v = f'http://127.0.0.1:{port}/' + v[len('http://172.25.255.6:80/'):]
    elif v.startswith('http://172.25.255.6:801/'):
        v = f'http://127.0.0.1:{port}/' + v[len('http://172.25.255.6:801/'):]
    out.append(v)
    i += 1
os.execv('/usr/bin/curl', ['/usr/bin/curl'] + out)
PY
EOF

cat >"$tmp/bin/date" <<'EOF'
#!/bin/sh
if [ "$1" = '+%Y %w %H:%M %S' ] && [ "${MOCK_QUIET:-0}" = 1 ]; then
	echo '2026 2 05:59 59'
else
	exec /bin/date "$@"
fi
EOF

chmod +x "$tmp/bin/"*

# Create test copy of site-auth with only root filesystem paths relocated to $tmp
sed \
	-e "s|/lib/functions.sh|$tmp/lib/functions.sh|g" \
	-e "s|/etc/campus-autologin|$tmp/etc/campus-autologin|g" \
	-e "s|/tmp/campus-autologin|$tmp/tmp/campus-autologin|g" \
	-e "s|/sys/class/net|$tmp/sys/class/net|g" \
	"$base/root/usr/libexec/campus-autologin/site-auth" >"$tmp/site-auth"
chmod +x "$tmp/site-auth"
cp "$base/root/usr/libexec/campus-autologin/schedule.sh" "$tmp/schedule.sh"
sed -e "s|/sys/class/net|$tmp/sys/class/net|g" "$base/root/usr/libexec/campus-autologin/wired-device.sh" >"$tmp/wired-device.sh"

printf '1\n' >"$tmp/sys/class/net/eth0/carrier"
printf '02:00:00:00:00:01\n' >"$tmp/sys/class/net/eth0/address"
printf '02:00:00:00:00:02\n' >"$tmp/sys/class/net/apclii0/address"
printf '1\n' >"$tmp/sys/class/net/eth1/carrier"; printf '02:00:00:00:00:03\n' >"$tmp/sys/class/net/eth1/address"
printf '1\n' >"$tmp/sys/class/net/eth2/carrier"; printf '02:00:00:00:00:04\n' >"$tmp/sys/class/net/eth2/address"

cat >"$tmp/etc/campus-autologin/credentials.json" <<'EOF'
{"account":"20260001","password":"SecretPwd&a=1+2%3# !"}
EOF
chmod 600 "$tmp/etc/campus-autologin/credentials.json"

printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-01' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"

export PATH="$tmp/bin:$PATH"

run_auth() { "$tmp/site-auth" "$@"; }

# 1. Happy path: wired validate + login with gzip a41.js & loadConfig & special-char password
printf '{"gzip_a41":true,"gzip_cfg":true,"login_reply":{"result":"1","msg":"Portal协议认证成功！"}}' >"$tmp/state.json"
: >"$tmp/requests.jsonl"
run_auth validate wan eth0 192.0.2.10 '' wired
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = accepted ] || { echo "wired login expected accepted, got $out"; exit 1; }
python3 - "$tmp/requests.jsonl" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1], encoding='utf-8')]
login_reqs = [r for r in reqs if r['path'] == '/eportal/portal/login']
assert len(login_reqs) == 1, login_reqs
q = login_reqs[0]['query']
assert q['user_account'] == '20260001@cmcc', q
assert q['user_password'] == 'SecretPwd&a=1+2%3# !', q
assert q['wlan_user_ip'] == '192.0.2.10', q
assert q['wlan_user_mac'] == '020000000001', q
assert q['wlan_ac_ip'] == '' and q['wlan_ac_name'] == '', q
assert q['login_method'] == '1' and q['terminal_type'] == '1', q
cfg_reqs = [r for r in reqs if r['path'] == '/eportal/portal/page/loadConfig']
assert cfg_reqs[0]['query']['wlan_vlan_id'] == '0', cfg_reqs[0]
assert 'program_index' in cfg_reqs[0]['query'], cfg_reqs[0]
PY
printf 'wired_happy_path OK\n'

# 2. Operators (telecom, unicom, campus) & account_prefix=1
for pair in "telecom:,0,20260001@telecom" "unicom:,0,20260001@unicom" "campus:,0,20260001"; do
	op=${pair%%:*}; expect_acct=${pair#*:}
	printf '{"account_prefix":"1","login_reply":{"result":"ok"}}' >"$tmp/state.json"
	: >"$tmp/requests.jsonl"
	out=$(MOCK_OPERATOR="$op" run_auth login wan eth0 192.0.2.10 '' wired)
	[ "$out" = accepted ] || { echo "op $op failed: $out"; exit 1; }
	python3 - "$tmp/requests.jsonl" "$expect_acct" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1], encoding='utf-8') if '/portal/login' in l]
assert reqs[0]['query']['user_account'] == sys.argv[2], reqs[0]['query']
PY
	printf 'operator_%s OK\n' "$op"
done

# 3. Bare portal-url (without query string)
printf 'http://172.25.255.6/a79.htm\n' >"$tmp/tmp/campus-autologin/wired/portal-url"
printf '{"login_reply":{"result":"0","ret_code":2,"msg":""}}' >"$tmp/state.json"
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = accepted ] || { echo "bare_url/ret_code2 failed: $out"; exit 1; }
printf 'bare_url_and_ret_code2 OK\n'

# Restore full wired portal-url
printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-01' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"

# 4. Response classification matrix
for tc in \
	'password:{"result":"0","msg":"密码错误"}' \
	'captcha:{"result":"0","msg":"请输入验证码"}' \
	'device_limit:{"result":"0","msg":"终端设备数量已达上限"}' \
	'operator:{"result":"0","msg":"运营商选择错误"}' \
	'account:{"result":"0","msg":"账号已欠费停机"}' \
	'temporary:{"result":"0","msg":"系统繁忙，请稍后再试"}' \
	'temporary:{"result":"0","ret_code":3,"msg":""}' \
	'temporary:{"result":"0","ret_code":6,"msg":""}' \
	'temporary:{"result":"0","ret_code":8,"msg":""}' \
	'temporary:{"result":"0","ret_code":11,"msg":""}' \
	'accepted:{"result":"0","msg":"您已经在线"}' \
	'uncertain:{"result":"0","msg":"未知响应"}'; do
	expect=${tc%%:*}; reply=${tc#*:}
	printf '{"login_reply":%s}' "$reply" >"$tmp/state.json"
	out=$(run_auth login wan eth0 192.0.2.10 '' wired)
	[ "$out" = "$expect" ] || { echo "reply $reply expected $expect got $out"; exit 1; }
	printf 'reply_%s OK\n' "$expect"
done

# 4b. err_code fallback when ret_code=1/4 has empty msg, and HTTP 503 temporary
printf '{"login_reply":{"result":"0","ret_code":1,"msg":""},"err_reply":{"result":1,"error_prompt_zh":"密码错误"}}' >"$tmp/state.json"
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = password ] || { echo "err_code password expected, got $out"; exit 1; }
printf 'err_code_password OK\n'

printf '{"login_reply":{"result":"0","ret_code":4,"msg":""},"err_reply":{"result":1,"error_prompt_zh":"AC认证失败"}}' >"$tmp/state.json"
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = temporary ] || { echo "err_code temporary expected, got $out"; exit 1; }
printf 'err_code_temporary OK\n'

printf '{"login_status":503}' >"$tmp/state.json"
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = temporary ] || { echo "http_503 temporary expected, got $out"; exit 1; }
printf 'http_503_temporary OK\n'

# 5. Wireless happy path
printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-02' \
	>"$tmp/tmp/campus-autologin/portal-url"
printf '{"login_reply":{"result":"1"}}' >"$tmp/state.json"
out=$(MOCK_DEV=apclii0 MOCK_ADDR=192.0.2.20 run_auth login wwan apclii0 192.0.2.20 xx-xxx-5G wireless)
[ "$out" = accepted ] || { echo "wireless failed: $out"; exit 1; }
printf 'wireless_happy_path OK\n'

# 5b. Zero-MAC fallback in redirect usermac (still sends verified local interface MAC)
printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.12&usermac=00-00-00-00-00-00' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"
printf '{"login_reply":{"result":"1"}}' >"$tmp/state.json"
: >"$tmp/requests.jsonl"
out=$(run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = accepted ] || { echo "zero_mac_fallback failed: $out"; exit 1; }
python3 - "$tmp/requests.jsonl" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1], encoding='utf-8') if '/portal/login' in l]
assert reqs[0]['query']['wlan_user_mac'] == '020000000001', reqs[0]['query']
PY
printf 'zero_mac_fallback OK\n'

# 5c. BusyBox applet safety check (stat and od are absent on target router)
if grep -Eq '\b(stat|od)\b' "$base/root/usr/libexec/campus-autologin/site-auth"; then
	echo "FORBIDDEN APPLET (stat/od) FOUND IN site-auth"
	exit 1
fi
printf 'busybox_applet_check OK\n'

# Restore wired portal-url for rejection checks
printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-01' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"

# 6. Security rejections (must all fail validate)
expect_fail() {
	label=$1; shift
	if "$@" >/dev/null 2>&1; then echo "SECURITY FAILURE: $label unexpectedly succeeded"; exit 1; fi
	printf 'reject_%s OK\n' "$label"
}

printf '{}' >"$tmp/state.json"
chmod 644 "$tmp/etc/campus-autologin/credentials.json"
expect_fail bad_cred_perm run_auth validate wan eth0 192.0.2.10 '' wired
chmod 600 "$tmp/etc/campus-autologin/credentials.json"

expect_fail basip_mismatch env MOCK_BASIP=172.25.255.99 "$tmp/site-auth" validate wan eth0 192.0.2.10 '' wired
expect_fail server_not_whitelisted env MOCK_SERVERS=10.0.0.1 "$tmp/site-auth" validate wan eth0 192.0.2.10 '' wired
expect_fail https_without_trust env MOCK_AUTH_MODE=https "$tmp/site-auth" validate wan eth0 192.0.2.10 '' wired
expect_fail ssid_not_whitelisted env MOCK_DEV=apclii0 MOCK_ADDR=192.0.2.20 MOCK_SSIDS=OtherSSID "$tmp/site-auth" validate wwan apclii0 192.0.2.20 xx-xxx-5G wireless

printf '{"encrypt":"1"}' >"$tmp/state.json"
expect_fail page_data_encrypt_drift run_auth validate wan eth0 192.0.2.10 '' wired

printf '{"en_md5":"1"}' >"$tmp/state.json"
expect_fail en_md5_drift run_auth validate wan eth0 192.0.2.10 '' wired

printf '{"enable_https":"1"}' >"$tmp/state.json"
expect_fail enable_https_drift run_auth validate wan eth0 192.0.2.10 '' wired

printf '{"login_method":"2"}' >"$tmp/state.json"
expect_fail login_method_drift run_auth validate wan eth0 192.0.2.10 '' wired

printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.99&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-01' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"
printf '{}' >"$tmp/state.json"
expect_fail ip_mismatch run_auth validate wan eth0 192.0.2.10 '' wired

printf '%s\n' 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.12&usermac=aa-bb-cc-dd-ee-ff' \
	>"$tmp/tmp/campus-autologin/wired/portal-url"
expect_fail mac_mismatch run_auth validate wan eth0 192.0.2.10 '' wired

# The guarded client rechecks quiet after validating the live portal, before curl submits.
printf '%s\n' 'http://172.25.255.6/a79.htm' >"$tmp/tmp/campus-autologin/wired/portal-url"
printf '{"login_reply":{"result":"1"}}' >"$tmp/state.json"
: >"$tmp/requests.jsonl"
out=$(MOCK_QUIET=1 CAMPUS_SCHEDULE_GUARD=1 run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = scheduled_blackout ] && ! grep -q '"/eportal/portal/login"' "$tmp/requests.jsonl" || exit 1
printf '{"id":"test","deadline":0}\n' >"$tmp/tmp/campus-autologin/learn.json"
out=$(MOCK_QUIET=1 CAMPUS_SCHEDULE_GUARD=1 CAMPUS_LEARN_ID=test run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = scheduled_blackout ] && ! grep -q '"/eportal/portal/login"' "$tmp/requests.jsonl" || exit 1
printf '{"id":"test","deadline":999999999}\n' >"$tmp/tmp/campus-autologin/learn.json"
out=$(MOCK_QUIET=1 CAMPUS_SCHEDULE_GUARD=1 CAMPUS_LEARN_ID=test run_auth login wan eth0 192.0.2.10 '' wired)
[ "$out" = accepted ] && grep -q '"/eportal/portal/login"' "$tmp/requests.jsonl" || exit 1
echo 'quiet_guard_at_portal_submit OK'

# 7. Wired NIC is auto-detected from the selected interface (override empty or "auto").
set_url() { printf '%s\n' "$1" >"$tmp/tmp/campus-autologin/wired/portal-url"; }
eth1_url='http://172.25.255.6/a79.htm?wlanuserip=192.0.2.11&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-03'
set_url "$eth1_url"; printf '{}' >"$tmp/state.json"
for override in auto ''; do
	MOCK_WIRED_DEV="$override" MOCK_DEV=eth1 MOCK_ADDR=192.0.2.11 run_auth validate wan eth1 192.0.2.11 '' wired ||
		{ echo "auto wired device failed for override '$override'"; exit 1; }
done
MOCK_WIRED_DEV=auto MOCK_NO_L3=1 MOCK_DEV=eth1 MOCK_ADDR=192.0.2.11 run_auth validate wan eth1 192.0.2.11 '' wired ||
	{ echo "device fallback failed"; exit 1; }
printf 'wired_device_auto OK\n'
expect_fail wired_pinned_mismatch env MOCK_WIRED_DEV=eth0 MOCK_DEV=eth1 MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan eth1 192.0.2.11 '' wired
expect_fail wired_requested_dev_differs env MOCK_WIRED_DEV=auto MOCK_DEV=eth1 MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan eth0 192.0.2.11 '' wired
expect_fail wired_auto_rejects_wireless_name env MOCK_WIRED_DEV=auto MOCK_DEV=apclii0 MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan apclii0 192.0.2.11 '' wired
expect_fail wired_auto_rejects_wireless_sysfs env MOCK_WIRED_DEV=auto MOCK_DEV=eth2 MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan eth2 192.0.2.11 '' wired
expect_fail wired_auto_rejects_loopback env MOCK_WIRED_DEV=auto MOCK_DEV=lo MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan lo 192.0.2.11 '' wired
expect_fail wired_other_interface env MOCK_WIRED_IFACE=lan MOCK_WIRED_DEV=auto MOCK_DEV=eth1 MOCK_ADDR=192.0.2.11 "$tmp/site-auth" validate wan eth1 192.0.2.11 '' wired

# 8. basip is read from the portal redirect when the setting is empty or "auto".
set_url 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=172.25.255.14&usermac=02-00-00-00-00-01'
for setting in auto ''; do
	rm -f "$tmp/tmp/campus-autologin/wired/basip"
	MOCK_BASIP="$setting" run_auth validate wan eth0 192.0.2.10 '' wired || { echo "basip auto failed for '$setting'"; exit 1; }
	[ "$(cat "$tmp/tmp/campus-autologin/wired/basip")" = 172.25.255.14 ] || { echo "basip not recorded for '$setting'"; exit 1; }
done
printf 'basip_auto_from_portal OK\n'
expect_fail basip_explicit_mismatch env MOCK_BASIP=172.25.255.12 "$tmp/site-auth" validate wan eth0 192.0.2.10 '' wired
for bad in evil 300.1.1.1 1.2.3; do
	set_url "http://172.25.255.6/a79.htm?wlanuserip=192.0.2.10&wlanacname=&basip=$bad&usermac=02-00-00-00-00-01"
	expect_fail "basip_malformed_$bad" env MOCK_BASIP=auto "$tmp/site-auth" validate wan eth0 192.0.2.10 '' wired
done

echo "ALL site-auth FIXTURES PASSED"
