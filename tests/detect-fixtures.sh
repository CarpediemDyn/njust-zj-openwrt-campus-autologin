#!/bin/sh
# Verifies `control detect` (auto-detected values + read-only policy summary) and
# resolve_wired_device() with local shims only.
set -eu
cd "$(dirname "$0")/.."
base=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/libexec" "$tmp/run/wired" "$tmp/sys/class/net/eth1" \
	"$tmp/sys/class/net/eth2/wireless" "$tmp/sys/class/net/eth3"
printf '1\n' >"$tmp/sys/class/net/eth1/type"
printf '1\n' >"$tmp/sys/class/net/eth2/type"
printf '1\n' >"$tmp/sys/class/net/eth3/type"

# jshn shim with real JSON escaping
cat >"$tmp/jshn.sh" <<'EOF'
json_init() { JSON_FILE=$(mktemp); : >"$JSON_FILE"; }
json_add_string() { printf 's\t%s\t%s\n' "$1" "$2" >>"$JSON_FILE"; }
json_add_int() { printf 'i\t%s\t%s\n' "$1" "$2" >>"$JSON_FILE"; }
json_dump() {
	python3 - "$JSON_FILE" <<'PY'
import json, sys
out = {}
for line in open(sys.argv[1], encoding='utf-8'):
    kind, key, value = line.rstrip('\n').split('\t', 2)
    out[key] = int(value) if kind == 'i' else value
print(json.dumps(out, ensure_ascii=False))
PY
	rm -f "$JSON_FILE"
}
EOF

cat >"$tmp/bin/uci" <<'EOF'
#!/bin/sh
[ "${1:-}" = -q ] && shift
[ "${1:-}" = get ] && shift
key=${1#campus_autologin.main.}
var=MOCK_UCI_$key
if eval "[ \"\${$var+x}\" = x ]"; then eval "printf '%s\\n' \"\${$var}\""; else exit 1; fi
EOF

cat >"$tmp/bin/ubus" <<'EOF'
#!/bin/sh
[ "$1" = call ] || exit 1
default='{"up":true,"l3_device":"eth1","device":"eth1","ipv4-address":[{"address":"192.0.2.10"}]}'
case "$2" in
	network.interface.wan) printf '%s\n' "${MOCK_WAN_JSON:-$default}";;
	network.interface.wwan) printf '%s\n' '{"up":true,"l3_device":"apclii0","device":"apclii0","ipv4-address":[{"address":"192.0.2.20"}]}';;
	*) exit 1;;
esac
EOF
cat >"$tmp/bin/iw" <<'EOF'
#!/bin/sh
if [ "$1" = dev ] && [ "$#" = 1 ]; then
	printf 'phy#0\n\tInterface apclii0\n\t\ttype managed\n\tInterface ra0\n\t\ttype AP\n'
	exit 0
fi
case "$3" in
	info) case "$2" in apclii0|ra0) exit 0;; *) exit 1;; esac;;
	link)
		[ "$2" = apclii0 ] && [ "${MOCK_NO_LINK:-0}" != 1 ] || { echo 'Not connected.'; exit 0; }
		printf 'Connected to 00:11:22:33:44:55 (on apclii0)\n\tSSID: %s\n' "${MOCK_SSID:-Campus \"Net\" 5G}";;
esac
EOF

cat >"$tmp/bin/jsonfilter" <<'EOF'
#!/usr/bin/env python3
import json, sys
data = expr = None
i = 1
while i < len(sys.argv):
    a = sys.argv[i]
    if a == '-i': data = open(sys.argv[i+1], encoding='utf-8').read(); i += 2
    elif a == '-s': data = sys.argv[i+1]; i += 2
    elif a == '-e': expr = sys.argv[i+1]; i += 2
    else: i += 1
obj = json.loads(data)
if expr == '@["ipv4-address"][0].address':
    v = obj["ipv4-address"][0]["address"]
else:
    v = obj
    for p in expr.lstrip('@.').split('.'):
        if isinstance(v, dict) and p in v: v = v[p]
        else: sys.exit(1)
if v is None: sys.exit(1)
print(v)
EOF
chmod +x "$tmp/bin/"*

sed -e "s|/sys/class/net|$tmp/sys/class/net|g" \
	"$base/root/usr/libexec/campus-autologin/wired-device.sh" >"$tmp/libexec/wired-device.sh"
sed \
	-e "s|/usr/share/libubox/jshn.sh|$tmp/jshn.sh|g" \
	-e "s|/usr/libexec/campus-autologin|$tmp/libexec|g" \
	-e "s|^run=/tmp/campus-autologin|run=$tmp/run|" \
	"$base/root/usr/libexec/campus-autologin/control" >"$tmp/control"
export PATH="$tmp/bin:$PATH"

detect() { sh "$tmp/control" detect; }
check() {
	label=$1; shift
	detect | python3 -c '
import json, sys
d = json.load(sys.stdin)
for pair in sys.argv[1:]:
    key, want = pair.split("=", 1)
    got = d.get(key)
    if str(got) != want:
        sys.exit("%s: expected %s=%r, got %r (full: %r)" % (sys.argv[0], key, want, got, d))
' "$@" || { echo "detect case failed: $label"; exit 1; }
	printf 'detect_%s OK\n' "$label"
}

# 1. Fresh defaults: auto-detected NIC, connected hotspot name with quotes, built-in policy values.
MOCK_UCI_wired_interface=wan MOCK_UCI_wired_device=auto MOCK_UCI_interface=disabled MOCK_UCI_basip=auto \
	check defaults wired_interface=wan wired_device=eth1 wired_device_reason= wired_device_config=auto \
	wireless_interface=disabled wireless_device=apclii0 'wireless_ssid=Campus "Net" 5G' \
	basip=172.25.255.12 basip_source=default auth_mode=http_campus server=172.25.255.6 recover=1 \
	interval=60 quick=8 timeout=4 attempts=3 ceiling=900

# 2. Empty wired_device behaves like auto and a pinned value is reported as configured.
MOCK_UCI_wired_interface=wan MOCK_UCI_wired_device= check empty_wired_device wired_device=eth1 wired_device_config=
MOCK_UCI_wired_interface=wan MOCK_UCI_wired_device=eth0 check pinned_reported wired_device=eth1 wired_device_config=eth0

# 3. basip precedence: portal > explicit config > default.
MOCK_UCI_basip=172.25.255.20 check config_basip basip=172.25.255.20 basip_source=config basip_config=172.25.255.20
printf '172.25.255.14\n' >"$tmp/run/wired/basip"
MOCK_UCI_basip=172.25.255.20 check portal_basip basip=172.25.255.14 basip_source=portal
printf 'evil\n' >"$tmp/run/wired/basip"
MOCK_UCI_basip=auto check invalid_portal_basip_ignored basip=172.25.255.12 basip_source=default
rm -f "$tmp/run/wired/basip"

# 4. Disabled, invalid and unavailable wired interfaces never produce a device.
MOCK_UCI_wired_interface=disabled check wired_disabled wired_device= wired_device_reason=wired_disabled
MOCK_WAN_JSON='{"up":true,"l3_device":"apclii0","ipv4-address":[{"address":"192.0.2.10"}]}' \
	check wireless_netdev_rejected wired_device= wired_device_reason=wired_device_invalid
MOCK_WAN_JSON='{"up":true,"l3_device":"eth2","ipv4-address":[{"address":"192.0.2.10"}]}' \
	check sysfs_wireless_rejected wired_device= wired_device_reason=wired_device_invalid
MOCK_WAN_JSON='{"up":false}' check no_device wired_device= wired_device_reason=wired_device_unavailable
MOCK_WAN_JSON='{"up":true,"device":"eth3","ipv4-address":[{"address":"192.0.2.10"}]}' \
	check device_fallback wired_device=eth3

# 5. Wireless fallback: no relay interface configured and nothing associated gives an empty hotspot.
MOCK_NO_LINK=1 check not_associated wireless_ssid= wireless_device=

# 6. Policy values are clamped to the same limits as the monitor.
MOCK_UCI_interval=abc MOCK_UCI_quick=9999 MOCK_UCI_timeout=0 MOCK_UCI_attempts=11 MOCK_UCI_ceiling=5 MOCK_UCI_recover=7 \
	MOCK_UCI_auth_mode=bogus check clamped_policy interval=60 quick=8 timeout=4 attempts=3 ceiling=900 recover=1 auth_mode=http_campus
MOCK_UCI_interval=30 MOCK_UCI_quick=5 MOCK_UCI_recover=0 MOCK_UCI_auth_mode=https check custom_policy interval=30 quick=5 recover=0 auth_mode=https

echo "ALL detect FIXTURES PASSED"
