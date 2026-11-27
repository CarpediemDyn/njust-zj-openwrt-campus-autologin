#!/bin/sh
# Unit & state-machine harness for monitor (2-step login, unverified backoff, halt cleanup).
set -eu
cd "$(dirname "$0")/.."
base=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/lib" "$tmp/share/libubox" "$tmp/libexec/campus-autologin" "$tmp/etc/campus-autologin" "$tmp/tmp/campus-autologin/wired"

# Minimal shims
cat >"$tmp/lib/functions.sh" <<'EOF'
config_load() { :; }
config_list_foreach() { :; }
EOF

cat >"$tmp/share/libubox/jshn.sh" <<'EOF'
json_init() { JSON_BUF="{"; }
json_add_string() { JSON_BUF="$JSON_BUF\"$1\":\"$2\","; }
json_add_int() { JSON_BUF="$JSON_BUF\"$1\":$2,"; }
json_dump() { printf '%s"ok":true}\n' "$JSON_BUF"; }
EOF

cat >"$tmp/bin/uci" <<'EOF'
#!/bin/sh
[ "${1:-}" = -q ] && shift
[ "${1:-}" = get ] && shift
case "$1" in
	campus_autologin.main.enabled) printf '1\n';;
	campus_autologin.main.recover) printf '1\n';;
	campus_autologin.main.auth_mode) printf 'http_campus\n';;
	campus_autologin.main.wired_interface) printf 'wan\n';;
	campus_autologin.main.wired_device) printf 'eth0\n';;
	campus_autologin.main.interface) printf 'disabled\n';;
	campus_autologin.main.interval) printf '60\n';;
	campus_autologin.main.quick) printf '2\n';;
	campus_autologin.main.timeout) printf '1\n';;
	campus_autologin.main.attempts) printf '%s\n' "${MOCK_ATTEMPTS:-2}";;
	campus_autologin.main.ceiling) printf '60\n';;
	*) exit 1;;
esac
EOF

cat >"$tmp/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF

# Mock site-auth controlled by sequence files
cat >"$tmp/libexec/campus-autologin/site-auth" <<EOF
#!/bin/sh
action=\$1
printf '%s\n' "\$action" >>"$tmp/site_auth.calls"
if [ "\$action" = validate ]; then
	[ "\${MOCK_VALIDATE_OK:-1}" = 1 ]
	exit \$?
fi
if [ "\$action" = login ]; then
	n=0
	[ -s "$tmp/login.count" ] && read -r n <"$tmp/login.count"
	n=\$((n+1))
	printf '%s\n' "\$n" >"$tmp/login.count"
	sed -n "\${n}p" "$tmp/login.seq"
	exit 0
fi
exit 2
EOF

cp "$base/root/usr/libexec/campus-autologin/probe.sh" "$tmp/libexec/campus-autologin/probe.sh"
chmod +x "$tmp/bin/"* "$tmp/libexec/campus-autologin/site-auth"

cat >"$tmp/etc/campus-autologin/credentials.json" <<'EOF'
{"account":"20260001","password":"pw"}
EOF

# Build a sourceable version of monitor (stop before main daemon loop)
sed \
	-e "s|^lib=.*|lib=$tmp/libexec/campus-autologin|" \
	-e "s|/lib/functions.sh|$tmp/lib/functions.sh|g" \
	-e "s|/usr/share/libubox/jshn.sh|$tmp/share/libubox/jshn.sh|g" \
	-e "s|/etc/campus-autologin|$tmp/etc/campus-autologin|g" \
	-e "s|^base=/tmp/campus-autologin|base=$tmp/tmp/campus-autologin|" \
	-e "s|^flock -n 9|# flock disabled for unit harness|" \
	-e '/^echo "\$\$" >"\$run\/owner"/,$d' \
	"$base/root/usr/libexec/campus-autologin/monitor" >"$tmp/monitor.lib.sh"

# Append mock link_info and connectivity driven by sequence file
cat >>"$tmp/monitor.lib.sh" <<EOF
link_info() {
	dev=eth0; addr=192.0.2.10; ssid=; wireless=wired; dns=ok; public=unknown
	return 0
}
connectivity() {
	local n=0 rc=0
	[ -s "$tmp/conn.count" ] && read -r n <"$tmp/conn.count"
	n=\$((n+1))
	printf '%s\n' "\$n" >"$tmp/conn.count"
	rc=\$(sed -n "\${n}p" "$tmp/conn.seq")
	[ -n "\$rc" ] || rc=1
	[ "\$rc" = 0 ] && public=online || public=unverified
	return "\$rc"
}
EOF

export PATH="$tmp/bin:$PATH"

run_case() {
	name=$1
	rm -f "$tmp/etc/campus-autologin/halt" "$tmp/site_auth.calls" "$tmp/login.count" "$tmp/conn.count" "$tmp/tmp/campus-autologin/wired/log" "$tmp/tmp/campus-autologin/wired/status.json"
	printf '0\n' >"$tmp/login.count"
	printf '0\n' >"$tmp/conn.count"
}

# Case 1: 2-step login after eviction (login #1 accepted -> verify=1 -> second_login accepted -> verify=0 -> ONLINE)
run_case two_step_eviction
printf 'accepted\naccepted\n' >"$tmp/login.seq"
printf '1\n1\n0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	manual=1
	cycle
	[ "$state/$reason" = "ONLINE/public_verified" ] || { echo "case1 state=$state/$reason"; exit 1; }
	[ "$last_result" = verified ] || { echo "case1 last_result=$last_result"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case1 halt still exists"; exit 1; }
	logins=$(grep -c '^login$' "$tmp/site_auth.calls")
	[ "$logins" = 2 ] || { echo "case1 expected 2 logins, got $logins"; exit 1; }
	grep -q 'AUTHENTICATING second_login' "$tmp/tmp/campus-autologin/wired/log" || { echo "case1 missing second_login log"; exit 1; }
)
printf 'two_step_eviction OK\n'

# Case 2: Repeated unverified backs off and stops at retry_limit (attempts=2)
run_case unverified_backoff_cap
printf 'accepted\naccepted\naccepted\naccepted\n' >"$tmp/login.seq"
printf '1\n1\n1\n1\n1\n1\n1\n1\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	confirm="eth0/192.0.2.10/"
	confirmed_after=0
	cycle
	[ "$state/$reason" = "COOLDOWN/backoff" ] || { echo "case2 step1 state=$state/$reason"; exit 1; }
	[ "$failures" = 1 ] || { echo "case2 step1 failures=$failures"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case2 step1 unexpected halt"; exit 1; }
	not_before=0
	cycle
	[ "$state/$reason" = "AUTH_FAILED/retry_limit" ] || { echo "case2 step2 state=$state/$reason"; exit 1; }
	[ "$(cat "$tmp/etc/campus-autologin/halt")" = retry_limit ] || { echo "case2 missing retry_limit halt"; exit 1; }
)
printf 'unverified_backoff_cap OK\n'

# Case 3: Stale halt is cleared when connectivity returns ONLINE
run_case stale_halt_cleared_on_online
printf 'unverified\n' >"$tmp/etc/campus-autologin/halt"
printf '0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	cycle
	[ "$state/$reason" = "ONLINE/public_verified" ] || { echo "case3 state=$state/$reason"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case3 stale halt not cleared"; exit 1; }
)
printf 'stale_halt_cleared_on_online OK\n'

# Case 4: Hard failure (password) halts immediately without 2nd login or backoff
run_case hard_failure_halts
printf 'password\n' >"$tmp/login.seq"
printf '1\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	manual=1
	cycle
	[ "$state/$reason" = "AUTH_FAILED/password" ] || { echo "case4 state=$state/$reason"; exit 1; }
	[ "$(cat "$tmp/etc/campus-autologin/halt")" = password ] || { echo "case4 missing password halt"; exit 1; }
	logins=$(grep -c '^login$' "$tmp/site_auth.calls")
	[ "$logins" = 1 ] || { echo "case4 expected 1 login, got $logins"; exit 1; }
)
printf 'hard_failure_halts OK\n'

echo "ALL monitor FIXTURES PASSED"
