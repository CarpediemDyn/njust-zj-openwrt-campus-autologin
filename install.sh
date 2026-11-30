#!/bin/sh
set -eu
[ "$(id -u)" = 0 ] || exit 1
cd "$(dirname "$0")"; base=$PWD; pkg=luci-app-campus-autologin
(cd dist && sha256sum -c SHA256SUMS)
package="$base/dist/$pkg-0.1.0-r9.apk"
local_apk() { apk --no-network --repositories-file /dev/null --keys-dir "$base/dist/keys" "$@"; }
local_apk verify "$package"
local_apk add --simulate "$package"
if apk info -e "$pkg" >/dev/null 2>&1; then
	true
else
for path in /etc/init.d/campus-autologin /etc/config/campus_autologin /usr/libexec/campus-autologin /usr/libexec/rpcd/campus /www/luci-static/resources/view/campus-autologin.js /usr/share/luci/menu.d/luci-app-campus-autologin.json /usr/share/rpcd/acl.d/luci-app-campus-autologin.json /etc/hotplug.d/iface/96-campus-autologin; do
	[ ! -e "$path" ] || { echo "Existing file: $path"; exit 1; }
done
fi
umask 077; mkdir -p /root/campus-backups
backup="/root/campus-backups/before-campus-$(date +%Y%m%d-%H%M%S).tar.gz"
sysupgrade -b "$backup"; gzip -t "$backup"
local_apk add "$package"
uci -q get campus_autologin.main.auth_mode >/dev/null 2>&1 || uci set campus_autologin.main.auth_mode='http_campus'
uci -q get campus_autologin.main.basip >/dev/null 2>&1 || uci set campus_autologin.main.basip='172.25.255.12'
uci commit campus_autologin
/etc/init.d/campus-autologin enable
/etc/init.d/campus-autologin restart
/etc/init.d/rpcd reload || :
echo "Backup: $backup"

