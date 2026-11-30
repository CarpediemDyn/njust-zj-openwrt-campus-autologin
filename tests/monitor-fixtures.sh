#!/bin/sh
# Unit & state-machine harness for monitor (2-step login, self-healing backoff, log dedup, halt cleanup).
set -eu
cd "$(dirname "$0")/.."
base=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/lib" "$tmp/share/libubox" "$tmp/libexec/campus-autologin" "$tmp/etc/campus-autologin" "$tmp/tmp/campus-autologin/wired"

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
config_list_foreach() { if [ "$1" = night ]; then "$3" 1; fi; }
EOF

cat >"$tmp/share/libubox/jshn.sh" <<'EOF'
json_init() { JSON_BUF="{"; }
json_add_string() { JSON_BUF="$JSON_BUF\"$1\":\"$2\","; }
json_add_int() { JSON_BUF="$JSON_BUF\"$1\":$2,"; }
json_dump() { printf '%s"ok":true}\n' "$JSON_BUF"; }
json_load_file() { JSON_FILE=$1; }
json_get_var() {
	local val
	val=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$JSON_FILE" "$2") || return
	eval "$1=\$val"
}
EOF

cat >"$tmp/bin/uci" <<'EOF'
#!/bin/sh
[ "${1:-}" = -q ] && shift
if [ "${1:-}" = changes ]; then printf '%s' "${MOCK_UCI_CHANGES:-}"; exit; fi
if [ "${1:-}" = -t ]; then
	staging=$2; shift 2
	exec python3 "$MOCK_UCI_SCRIPT" "$staging/campus_autologin" "$@"
fi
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

cat >"$tmp/mock_uci.py" <<'EOF'
import json, os, pathlib, sys
staged = pathlib.Path(sys.argv[1])
committed = pathlib.Path(os.environ['MOCK_UCI_STATE'])
source = staged if staged.exists() else committed
data = json.loads(source.read_text()) if source.exists() else {}
command, *args = sys.argv[2:]
if command == '-X':
    for key, value in data.items():
        if value == 'schedule':
            print(f'{key}={value}')
    sys.exit(0)
if command == 'get':
    if args[0] not in data:
        sys.exit(1)
    print(data[args[0]])
    sys.exit(0)
if command == 'add':
    section = 'cfg%04d' % (1 + sum(v == 'schedule' for v in data.values()))
    data[f'{args[0]}.{section}'] = args[1]
    print(section)
elif command == 'set':
    key, val = args[0].split('=', 1)
    data[key] = val
elif command == 'delete':
    del data[args[0]]
elif command == 'add_list':
    key, val = args[0].split('=', 1)
    if val == os.getenv('MOCK_UCI_FAIL_DAY'):
        sys.exit(1)
    data.setdefault(key, []).append(val)
elif command == 'commit':
    committed.write_text(json.dumps(data))
else:
    sys.exit(1)
staged.write_text(json.dumps(data))
EOF
export MOCK_UCI_SCRIPT="$tmp/mock_uci.py" MOCK_UCI_STATE="$tmp/uci-state.json"

cat >"$tmp/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF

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

for mod in wired-device.sh probe.sh schedule.sh learn.sh; do
	cp "$base/root/usr/libexec/campus-autologin/$mod" "$tmp/libexec/campus-autologin/$mod"
done
chmod +x "$tmp/bin/"* "$tmp/libexec/campus-autologin/site-auth"

cat >"$tmp/etc/campus-autologin/credentials.json" <<'EOF'
{"account":"20260001","password":"pw"}
EOF

sed \
	-e "s|^lib=.*|lib=$tmp/libexec/campus-autologin|" \
	-e "s|/lib/functions.sh|$tmp/lib/functions.sh|g" \
	-e "s|/usr/share/libubox/jshn.sh|$tmp/share/libubox/jshn.sh|g" \
	-e "s|/etc/campus-autologin|$tmp/etc/campus-autologin|g" \
	-e "s|^base=/tmp/campus-autologin|base=$tmp/tmp/campus-autologin|" \
	-e "s|^flock -n 9|# flock disabled for unit harness|" \
	-e '/^echo "\$\$" >"\$run\/owner"/,$d' \
	"$base/root/usr/libexec/campus-autologin/monitor" >"$tmp/monitor.lib.sh"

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
	rm -f "$tmp/etc/campus-autologin/halt" "$tmp/site_auth.calls" "$tmp/login.count" "$tmp/conn.count" "$tmp/tmp/campus-autologin/wired/log" "$tmp/tmp/campus-autologin/wired/status.json"
	printf '0\n' >"$tmp/login.count"
	printf '0\n' >"$tmp/conn.count"
}

# Case 1: 2-step login after eviction
run_case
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
	detected_basip=172.25.255.14; write_status
	grep -q '"basip":"172.25.255.14"' "$tmp/tmp/campus-autologin/wired/status.json" || { echo "case1 status.json missing basip"; exit 1; }
)
printf 'two_step_eviction OK\n'

# Case 2: unverified backoff reaches retry_cooldown ($ceiling), never permanently halts, and recovers
run_case
printf 'accepted\naccepted\naccepted\naccepted\naccepted\n' >"$tmp/login.seq"
printf '1\n1\n1\n1\n1\n1\n1\n1\n0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	confirm="eth0/192.0.2.10/"
	confirmed_after=0
	cycle
	[ "$state/$reason" = "COOLDOWN/backoff" ] || { echo "case2 step1 state=$state/$reason"; exit 1; }
	[ "$failures" = 1 ] && [ "$delay" = 2 ] || { echo "case2 step1 failures=$failures delay=$delay"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case2 step1 unexpected halt"; exit 1; }
	not_before=0
	cycle
	[ "$state/$reason" = "COOLDOWN/retry_cooldown" ] || { echo "case2 step2 state=$state/$reason"; exit 1; }
	[ "$delay" = 60 ] || { echo "case2 step2 expected ceiling delay 60, got $delay"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case2 step2 unexpected halt"; exit 1; }
	not_before=0
	cycle
	[ "$state/$reason" = "ONLINE/public_verified" ] || { echo "case2 step3 state=$state/$reason"; exit 1; }
)
printf 'unverified_backoff_to_ceiling OK\n'

# Case 3: uncertain does NOT permanently halt, retries and recovers to ONLINE
run_case
printf 'uncertain\naccepted\n' >"$tmp/login.seq"
printf '1\n1\n0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	confirm="eth0/192.0.2.10/"
	confirmed_after=0
	cycle
	[ "$state/$reason" = "COOLDOWN/backoff" ] || { echo "case3 step1 state=$state/$reason"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case3 unexpected halt on uncertain"; exit 1; }
	not_before=0
	cycle
	[ "$state/$reason" = "ONLINE/public_verified" ] || { echo "case3 step2 state=$state/$reason"; exit 1; }
)
printf 'uncertain_retries_and_recovers OK\n'

# Case 4: no log ping-pong during cooldown or halt
run_case
printf 'uncertain\n' >"$tmp/login.seq"
printf '1\n1\n1\n1\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	confirm="eth0/192.0.2.10/"
	confirmed_after=0
	cycle
	[ "$state/$reason" = "COOLDOWN/backoff" ] || { echo "case4 init state=$state/$reason"; exit 1; }
	before_lines=$(wc -l <"$tmp/tmp/campus-autologin/wired/log")
	not_before=$(($(now_mono) + 100))
	cycle
	cycle
	after_lines=$(wc -l <"$tmp/tmp/campus-autologin/wired/log")
	[ "$before_lines" = "$after_lines" ] || { echo "case4 cooldown log grew from $before_lines to $after_lines"; exit 1; }
)
printf 'no_log_pingpong_in_cooldown OK\n'

# Case 5: Stale halt is cleared when connectivity returns ONLINE
run_case
printf 'password\n' >"$tmp/etc/campus-autologin/halt"
printf '0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	cycle
	[ "$state/$reason" = "ONLINE/public_verified" ] || { echo "case5 state=$state/$reason"; exit 1; }
	[ ! -e "$tmp/etc/campus-autologin/halt" ] || { echo "case5 stale halt not cleared"; exit 1; }
)
printf 'stale_halt_cleared_on_online OK\n'

# Case 6: Hard failure (password) halts immediately without 2nd login or log ping-pong
run_case
printf 'password\n' >"$tmp/login.seq"
printf '1\n1\n1\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	config_read
	manual=1
	cycle
	[ "$state/$reason" = "AUTH_FAILED/password" ] || { echo "case6 state=$state/$reason"; exit 1; }
	[ "$(cat "$tmp/etc/campus-autologin/halt")" = password ] || { echo "case6 missing password halt"; exit 1; }
	logins=$(grep -c '^login$' "$tmp/site_auth.calls")
	[ "$logins" = 1 ] || { echo "case6 expected 1 login, got $logins"; exit 1; }
	manual=0
	before_lines=$(wc -l <"$tmp/tmp/campus-autologin/wired/log")
	cycle
	cycle
	after_lines=$(wc -l <"$tmp/tmp/campus-autologin/wired/log")
	[ "$before_lines" = "$after_lines" ] || { echo "case6 halt log grew from $before_lines to $after_lines"; exit 1; }
)
printf 'hard_failure_halts_without_pingpong OK\n'

# Test the same monitor entry point with an injected clock and real schedule/learning logic.
run_case
printf '1\n1\n0\n' >"$tmp/conn.seq"
printf 'accepted\n' >"$tmp/login.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	now_mono() { printf '%s\n' "$mono"; }
	schedule_clock() { printf '%s\n' "$clock"; }
	MOCK_QUIET=1; mono=1000; clock='2026 2 05:59 43'
	config_read; interval=3600; not_before=1900
	cycle
	[ "$state/$reason/$delay" = QUIET_WINDOW/scheduled_blackout/17 ] || exit 1
	mono=1005; clock='2026 2 05:59 48'
	cycle
	[ "$state/$reason/$delay" = QUIET_WINDOW/scheduled_blackout/12 ] || exit 1
	[ ! -e "$tmp/site_auth.calls" ] && [ "$(cat "$tmp/conn.count")" = 0 ] || exit 1
	[ "$(wc -l <"$run/log")" = 1 ] || exit 1
	mono=1017; clock='2026 2 06:00 00'
	cycle
	[ "$state/$reason/$not_before" = PORTAL_REQUIRED/observed_http_portal/0 ] || exit 1
	mono=1019
	cycle
	[ "$state/$reason" = ONLINE/public_verified ] && [ "$(cat "$tmp/login.count")" = 1 ] || exit 1
)
echo 'quiet_deduplicates_and_wakes_at_boundary OK'

run_case
printf '1\n0\n' >"$tmp/conn.seq"
printf 'accepted\n' >"$tmp/login.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	schedule_clock() { echo '2026 2 05:00 00'; }
	MOCK_QUIET=1; manual=1
	config_read
	cycle
	[ "$state/$reason" = ONLINE/public_verified ] && [ "$(cat "$tmp/login.count")" = 1 ] || exit 1
)
echo 'manual_bypasses_quiet OK'

run_case
printf '0\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	schedule_clock() { echo '1970 2 05:00 00'; }
	MOCK_QUIET=1
	config_read; interval=3600
	cycle
	[ "$state/$reason/$schedule_clock_state/$delay" = ONLINE/public_verified/unsynced/60 ] || exit 1
)
echo 'unsynced_clock_fails_open OK'

run_case
printf '0\n1\n0\n1\n1\n1\n1\n1\n0\n' >"$tmp/conn.seq"
printf 'temporary\ntemporary\ntemporary\naccepted\n' >"$tmp/login.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	now_mono() { printf '%s\n' "$mono"; }
	schedule_clock() { printf '%s\n' "$clock"; }
	MOCK_QUIET=1; mono=1000; clock='2026 1 23:30 00'
	config_read; quick=300; ceiling=900; not_before=1900
	learn_command start "$mono" wired || exit 1
	if learn_command start "$mono" wired; then exit 1; fi
	cycle
	[ "$state/$reason/$delay" = ONLINE/public_verified/60 ] || exit 1
	mono=1060; clock='2026 1 23:31 00'; cycle
	mono=1120; clock='2026 1 23:32 00'; cycle
	learn_read "$base/learn.json" && [ -z "$task_off" ] && [ "$task_offline" = -1 ] || exit 1
	mono=1180; clock='2026 1 23:33 00'; cycle
	mono=1240; clock='2026 1 23:34 00'; cycle
	[ "$state/$reason/$delay" = COOLDOWN/learn_retry/60 ] || exit 1
	mono=1245; cycle
	[ "$delay" = 55 ] && [ "$(cat "$tmp/conn.count")" = 5 ] || exit 1
	mono=1300; clock='2026 1 23:35 00'; cycle
	learn_read "$base/learn.json" && [ -z "$task_off" ] || exit 1
	mono=1360; clock='2026 1 23:36 00'; cycle
	learn_read "$base/learn.json" && [ "$task_off" = 23:33 ] || exit 1
	mono=1420; clock='2026 1 23:37 00'; cycle
	[ ! -e "$base/learn.json" ] || exit 1
	learn_read "$learn_dir/learn_result.json" || exit 1
	[ "$task_status/$task_off/$task_on" = completed/23:33/23:37 ] || exit 1
	[ "$(cat "$tmp/login.count")" = 4 ] || exit 1
	echo 'learning_ignores_quiet_retries_filters_blips_and_persists_pair OK'

	learn_command apply "$mono" "工作日 '夜间'" '1,3,7' "$task_id" || exit 1
	learn_command apply "$mono" "工作日 '夜间'" '2,5' "$task_id" || exit 1
	if learn_command apply "$mono" '无效' '1,1' "$task_id"; then exit 1; fi
	if learn_command apply "$mono" '   ' '1' "$task_id"; then exit 1; fi
	if learn_command apply "$mono" '过期' '1' wrong; then exit 1; fi
	if MOCK_UCI_CHANGES=pending learn_command apply "$mono" '暂存' '1' "$task_id"; then exit 1; fi
	if MOCK_UCI_FAIL_DAY=6 learn_command apply "$mono" "工作日 '夜间'" '2,6' "$task_id"; then exit 1; fi
	python3 - "$MOCK_UCI_STATE" <<'PY' || exit 1
import json, sys
assert json.load(open(sys.argv[1])) == {
    'campus_autologin.cfg0001': 'schedule',
    'campus_autologin.cfg0001.name': "工作日 '夜间'",
    'campus_autologin.cfg0001.enabled': '1',
    'campus_autologin.cfg0001.off_time': '23:33',
    'campus_autologin.cfg0001.on_time': '23:37',
    'campus_autologin.cfg0001.days': ['2', '5'],
}
PY
	echo 'learning_apply_creates_updates_and_commits_only_valid_rules OK'
)

run_case
printf '1\n' >"$tmp/conn.seq"
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	now_mono() { printf '%s\n' "$mono"; }
	schedule_clock() { echo '2026 2 12:00 00'; }
	config_read
	mono=2000
	learn_command start "$mono" wired || exit 1
	learn_read "$base/learn.json" || exit 1
	[ "$task_deadline" = 88400 ] || exit 1
	mono=88399
	cycle
	[ "$delay" = 1 ] || exit 1
	mono=88400; cycle
	[ ! -e "$base/learn.json" ] || exit 1
	learn_read "$learn_dir/learn_result.json" && [ "$task_status" = no_outage ] || exit 1
	mono=88500
	learn_command start "$mono" wired && learn_command stop "$mono" || exit 1
	learn_read "$learn_dir/learn_result.json" && [ "$task_status" = stopped ] || exit 1
)
echo 'learning_expires_at_24h_with_no_outage_and_supports_stop OK'

run_case
(
	set +e
	set -- wired
	. "$tmp/monitor.lib.sh"
	learn_command start 1000 wired || exit 1
	learn_read "$base/learn.json" || exit 1
	task=$task_id
	learn_command sample 1000 "$task" wired 1000 23:20 1 23:20 || exit 1
	learn_command sample 1060 "$task" wired 1060 23:21 0 '' || exit 1
	learn_command sample 1300 "$task" wired 1300 23:25 0 '' || exit 1
	learn_read "$base/learn.json" && [ "$task_offline/$task_online" = -1/0 ] || exit 1
	learn_command sample 1360 "$task" wired 1360 23:26 1 23:26 || exit 1
	for t in 1420 1480 1540 1600; do
		learn_command sample "$t" "$task" wired "$t" 23:27 0 '' || exit 1
	done
	learn_command tick 87400 "$task" || exit 1
	learn_read "$learn_dir/learn_result.json" &&
		[ "$task_status/$task_off/$task_on" = no_recovery/23:27/ ] || exit 1
	learn_status 87401 | grep -q '"status":"no_recovery"' || exit 1
)
echo 'learning_requires_continuous_samples_and_reports_no_recovery OK'

echo "ALL monitor FIXTURES PASSED"
