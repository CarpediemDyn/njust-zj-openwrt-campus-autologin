#!/bin/sh
# Run on a workstation. Synthetic responses use only local files.
set -eu
cd "$(dirname "$0")/.."
. root/usr/libexec/campus-autologin/probe.sh
run=$(mktemp -d)
trap 'rm -f "$run/headers" "$run/body" "$run/portal-url" "$run/basip"; rmdir "$run"' EXIT
resolve_host() { [ "$fixture" != dns ] && printf '%s\n' 192.0.2.7; }
listed() { [ "$1/$2" = server/172.25.255.6 ]; }
http() {
	local path= head= body=
	while [ "$#" -gt 0 ]; do
		case "$1" in
			-D) head=$2; shift;;
			-o) body=$2; shift;;
			http://*|https://*) path=$1;;
		esac
		shift
	done
	if [ "$path" = http://172.25.255.6/a79.htm ]; then
		[ "$fixture" != unavailable ] || return 1
		printf 'Dr.COMWebLoginID_0.htm'; return
	fi
	case "$fixture/$path" in
		online/*|degraded/https://connect.rom.miui.com/*|degraded/http://connectivitycheck.platform.hicloud.com/*) printf '204';;
		portal/http://*|unavailable/http://*) printf 'Location: http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-02\r\n' >"$head"; printf '302';;
		foreign/http://*) printf 'Location: http://172.25.255.6.example.com/a79.htm\r\n' >"$head"; printf '302';;
		body/http://*) printf "<script>location.href='http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-02'</script>" >"$body"; printf '200';;
		body_bare/http://*) printf '<script>location.replace("http://172.25.255.6/a79.htm")</script>' >"$body"; printf '200';;
		meta/http://*) printf '<meta http-equiv="refresh" content="0;url=http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20">' >"$body"; printf '200';;
		body_evil/http://*) printf '<script>location.href="http://172.25.255.6/a79.htm.evil"</script>' >"$body"; printf '200';;
		*) return 1;;
	esac
}
for item in online:0 degraded:0 portal:1 body:1 body_bare:1 meta:1 body_evil:2 foreign:2 dns:2 unavailable:2; do
	fixture=${item%:*}; expected=${item#*:}; got=0; rm -f "$run/basip"; detected_basip=
	connectivity || got=$?
	[ "$got" = "$expected" ] || { echo "$fixture expected $expected got $got"; exit 1; }
	case "$fixture" in
		portal|body)
			[ "$(cat "$run/basip")" = 172.25.255.12 ] && [ "$detected_basip" = 172.25.255.12 ] || { echo "$fixture basip not recorded"; exit 1; }
			[ "$(cat "$run/portal-url")" = 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20&wlanacname=&basip=172.25.255.12&usermac=02-00-00-00-00-02' ] || { echo "$fixture bad portal-url: $(cat "$run/portal-url")"; exit 1; };;
		body_bare)
			[ ! -e "$run/basip" ] || { echo "$fixture unexpected basip"; exit 1; }
			[ "$(cat "$run/portal-url")" = 'http://172.25.255.6/a79.htm' ] || { echo "$fixture bad portal-url"; exit 1; };;
		meta)
			[ "$(cat "$run/portal-url")" = 'http://172.25.255.6/a79.htm?wlanuserip=192.0.2.20' ] || { echo "$fixture bad portal-url"; exit 1; };;
	esac
	printf '%s OK\n' "$fixture"
done
