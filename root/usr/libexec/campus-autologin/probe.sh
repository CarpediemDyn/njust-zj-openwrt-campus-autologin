# BusyBox ash. All public HTTP sockets bind to the selected Linux device.
jval() { jsonfilter -s "$net" -e "$1" 2>/dev/null; }
valid_v4() {
	printf '%s\n' "$1" | awk -F. 'NF==4 {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i>255) exit 1; ok=1} END{if(!ok) exit 1}'
}
link_info() {
	dev=; addr=; ssid=; wireless=down; dns=unknown; public=unknown; reason=; seen_portal=0
	if [ "$mode" = wired ] && [ "$iface" = disabled ]; then
		wireless=wired; set_state DISCONNECTED wired_disabled; return 1
	fi
	if [ "$mode" = wireless ] && [ "$iface" = disabled ]; then
		set_state DISCONNECTED wireless_disabled; return 1
	fi
	net=$(ubus call "network.interface.$iface" status 2>/dev/null) || net='{}'
	addr=$(jval '@["ipv4-address"][0].address')
	if [ "$mode" != wired ]; then
		dev=$(jval '@.l3_device')
		case "$dev" in *[!a-zA-Z0-9_.-]*) dev=;; esac
	fi
	if [ "$mode" = probe ]; then wireless=wired
	elif [ "$mode" = wired ]; then
		wireless=wired
		if ! resolve_wired_device "$net" "$wired_device" "$iface"; then
			if [ "$reason" = wired_device_unavailable ]; then set_state DISCONNECTED "$reason"
			else set_state NETWORK_ERROR "$reason"; fi
			return 1
		fi
		if [ "$(cat "/sys/class/net/$dev/carrier" 2>/dev/null)" != 1 ]; then
			set_state DISCONNECTED no_carrier; return 1
		fi
	else
		station=$dev
		# netifd can lack l3_device while DHCP is outstanding.
		if [ -z "$station" ] && [ "$iface" = wwan ]; then
			for nic in $(iw dev | awk '/Interface /{d=$2} /type managed/{print d}'); do
				if iw dev "$nic" link 2>/dev/null | grep -q '^Connected to '; then station=$nic; break; fi
			done
		fi
		link=
		[ -z "$station" ] || link=$(iw dev "$station" link 2>/dev/null)
		case "$link" in 'Connected to '*)
			ssid=$(printf '%s\n' "$link" | sed -n 's/^[[:space:]]*SSID: //p' | head -1)
			wireless=associated;;
		*) if [ "$(jval '@.pending')" = true ]; then set_state CONNECTING associating
		   else set_state DISCONNECTED no_association; fi
		   return 1;;
		esac
		if ! listed ssid "$ssid"; then set_state NETWORK_ERROR ssid_not_allowed; return 1; fi
	fi
	if [ "$(jval '@.up')" != true ] || [ -z "$dev" ] || ! valid_v4 "$addr"; then
		set_state NO_IP awaiting_dhcp; return 1
	fi
	case "$addr" in 0.*|127.*|169.254.*) set_state NO_IP unusable_address; return 1;; esac
}
http() {
	curl -q --noproxy '*' --interface "if!$dev" --ipv4 --proto '=http,https' \
		--connect-timeout "$timeout" --max-time "$timeout" --max-filesize 49152 --silent "$@"
}
resolve_host() {
	local host="$1" ns ip result route
	for ns in $(jval '@["dns-server"][*]' | head -2); do
		valid_v4 "$ns" || continue
		route=$(ip -4 route get "$ns" from "$addr" 2>/dev/null)
		case " $route " in *" dev $dev "*) ;; *) continue;; esac
		result=$(dig -4 -b "$addr" @"$ns" "$host" A +short +tries=1 "+time=$timeout" 2>/dev/null)
		for ip in $result; do valid_v4 "$ip" && { printf '%s\n' "$ip"; return; }; done
	done
	# Secondary WANs may have no source-specific DNS route. Bind the HTTPS
	# resolver socket too, without changing dnsmasq, AdGuard or system routes.
	result=$(http --resolve dns.alidns.com:443:223.5.5.5 --fail \
		"https://dns.alidns.com/resolve?name=$host&type=A") || return 1
	for ip in $(jsonfilter -s "$result" -e '@.Answer[@.type=1].data' 2>/dev/null); do
		valid_v4 "$ip" && { printf '%s\n' "$ip"; return; }
	done
	return 1
}
# Remember the access gateway (basip) advertised by the portal redirect. It is only
# stored for display and for the auto-detect fallback; site-auth still re-validates it.
save_portal_basip() {
	local params b
	case "$1" in *\?*) ;; *) return 0;; esac
	params=${1#*\?}
	b=$(printf '%s' "$params" | tr '&' '\n' | sed -n 's/^basip=//p' | head -1)
	if [ -n "$b" ] && valid_v4 "$b"; then
		detected_basip=$b
		printf '%s\n' "$b" >"$run/basip"
	fi
	return 0
}
intercepted() {
	# Never navigate to a URL supplied by the hotspot. Match an exact authority,
	# an observed path, and the redirect form used by this deployment.
	local reference
	reference=$(tr -d '\r' <"$run/headers" | sed -n 's/^[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//p' | head -1)
	case "$reference" in
		http://172.25.255.6/a79.htm|http://172.25.255.6/a79.htm\?*) printf '%s\n' "$reference" >"$run/portal-url"; save_portal_basip "$reference"; return 0;;
	esac
	reference=$(tr -d '\r\n' <"$run/body" | sed -nE "s#.*(location(\\.href)?[[:space:]]*=|location\\.replace\\(|[Uu][Rr][Ll]=)[[:space:]]*['\"]?(http://172\\.25\\.255\\.6/a79\\.htm(\\?[^'\"<>[:space:]]*)?)['\"].*#\\3#p" | head -1)
	case "$reference" in
		http://172.25.255.6/a79.htm|http://172.25.255.6/a79.htm\?*) printf '%s\n' "$reference" >"$run/portal-url"; save_portal_basip "$reference"; return 0;;
	esac
	return 1
}
one_probe() {
	local scheme="$1" host="$2" port="$3" ip="$4" code
	: >"$run/headers"; : >"$run/body"
	code=$(http --resolve "$host:$port:$ip" -D "$run/headers" -o "$run/body" \
		-w '%{http_code}' "$scheme://$host/generate_204") || return 1
	[ "$code" = 204 ] && [ ! -s "$run/body" ] && return 0
	case "$scheme/$code" in http/30[12378]|http/200) intercepted && seen_portal=1;; esac
	return 1
}
connectivity() {
	local mi hw http_ok=0 tls_ok=0 marker
	seen_portal=0; rm -f "$run/portal-url"
	mi=$(resolve_host connect.rom.miui.com); hw=$(resolve_host connectivitycheck.platform.hicloud.com)
	dns=failed; [ -z "$mi$hw" ] || dns=ok
	# Known addresses are only for unauthenticated HTTP discovery during DNS failure.
	one_probe http connect.rom.miui.com 80 "${mi:-111.13.213.69}" && http_ok=1
	if [ -n "$hw" ] && one_probe https connectivitycheck.platform.hicloud.com 443 "$hw"; then
		tls_ok=1
		[ "$http_ok" = 1 ] && { public=online; return 0; }
	fi
	# If one provider's HTTP endpoint is unavailable, try the opposite pairing.
	if [ -n "$mi" ] && one_probe https connect.rom.miui.com 443 "$mi"; then
		if [ "$tls_ok" = 1 ] || one_probe http connectivitycheck.platform.hicloud.com 80 "${hw:-39.134.69.66}"; then public=online; return 0; fi
	elif [ "$seen_portal" = 0 ]; then
		one_probe http connectivitycheck.platform.hicloud.com 80 "${hw:-39.134.69.66}" || :
	fi
	public=unverified
	if [ "$seen_portal" = 1 ] && listed server 172.25.255.6; then
		marker=$(http 'http://172.25.255.6/a79.htm') || { reason=portal_unavailable; return 2; }
		case "$marker" in *Dr.COMWebLoginID_0.htm*) reason=observed_http_portal; return 1;; esac
		reason=portal_changed
	elif [ "$dns" = failed ]; then reason=dns_unavailable
	else reason=external_probes_inconclusive; fi
	return 2
}

