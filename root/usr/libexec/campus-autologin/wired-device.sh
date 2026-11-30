# Resolve only the selected netifd interface. Never guess a device from routes.
wired_netdev_ok() (
	local name="${1:-}" path lower
	case "$name" in
		''|.|..|lo|*[!a-zA-Z0-9_.-]*|????????????????*|apcli*|wlan*|ra[0-9]*|rai[0-9]*|rax[0-9]*) return 1;;
	esac
	path="/sys/class/net/$name"
	[ -d "$path" ] && [ "$(cat "$path/type" 2>/dev/null)" != 772 ] || return 1
	[ ! -d "$path/wireless" ] && [ ! -e "$path/phy80211" ] || return 1
	if iw dev "$name" info >/dev/null 2>&1; then return 1; fi
	# VLANs and bridges can have a wireless lower device even with a wired-looking name.
	set +f
	for lower in "$path"/lower_*; do
		[ -e "$lower" ] || continue
		wired_netdev_ok "${lower##*/lower_}" || return 1
	done
	return 0
)

# The caller supplies the live ubus snapshot, configured override, and logical interface.
# Empty or "auto" override means: trust the netifd-reported device (after safety checks).
# Clear dev on every failure so status and later requests cannot reuse a rejected name.
resolve_wired_device() {
	local net_status="${1:-}" override="${2:-}" logical="${3:-}" actual
	dev=; reason=wired_device_invalid
	case "$logical" in ''|disabled|loopback|*[!a-zA-Z0-9_]*) return 1;; esac
	actual=$(jsonfilter -s "$net_status" -e '@.l3_device' 2>/dev/null) || actual=
	[ -n "$actual" ] || actual=$(jsonfilter -s "$net_status" -e '@.device' 2>/dev/null) || actual=
	[ -n "$actual" ] || { reason=wired_device_unavailable; return 1; }
	wired_netdev_ok "$actual" || return 1
	case "$override" in
		''|auto) ;;
		*) [ "$override" = "$actual" ] || { reason=wired_device_mismatch; return 1; };;
	esac
	dev=$actual; reason=
}
