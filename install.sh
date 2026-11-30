#!/bin/sh
set -eu
[ "$(id -u)" = 0 ] || exit 1
cd "$(dirname "$0")"; base=$PWD; pkg=luci-app-campus-autologin
(cd dist && sha256sum -c SHA256SUMS)
package="$base/dist/$pkg-0.1.0-r10.apk"
local_apk() { apk --no-network --repositories-file /dev/null --keys-dir "$base/dist/keys" "$@"; }
local_apk verify "$package"
local_apk add --simulate "$package"
upgrading=0
if apk info -e "$pkg" >/dev/null 2>&1; then
	upgrading=1
else
	for path in /etc/init.d/campus-autologin /etc/config/campus_autologin /usr/libexec/campus-autologin /usr/libexec/rpcd/campus /www/luci-static/resources/view/campus-autologin.js /usr/share/luci/menu.d/luci-app-campus-autologin.json /usr/share/rpcd/acl.d/luci-app-campus-autologin.json /etc/hotplug.d/iface/96-campus-autologin; do
		[ ! -e "$path" ] || { echo "Existing file: $path"; exit 1; }
	done
fi
umask 077; mkdir -p /root/campus-backups
backup=$(mktemp -d "/root/campus-backups/before-campus-$(date +%Y%m%d-%H%M%S).XXXXXX")
echo "Backup: $backup"
sysupgrade -b "$backup/system-config.tar.gz"
gzip -t "$backup/system-config.tar.gz"
config=/etc/config/campus_autologin
[ ! -f "$config" ] || cp -p "$config" "$backup/campus_autologin"
[ ! -d /etc/campus-autologin ] || cp -pR /etc/campus-autologin "$backup/data"
boot=0
if [ "$upgrading" = 0 ] || /etc/init.d/campus-autologin enabled; then boot=1; fi
local_apk add "$package"
if [ -f "$backup/campus_autologin" ] && ! cmp -s "$backup/campus_autologin" "$config"; then
	cp -p "$backup/campus_autologin" "$config"
fi
# Older releases pinned the NIC name and gateway; switch only those old fixed defaults
# to auto-detection and keep every other saved value untouched.
if [ -f "$config" ]; then
	migrated=0
	if [ "$(uci -q get campus_autologin.main.wired_device || :)" = eth0 ]; then
		uci -q set campus_autologin.main.wired_device=auto && migrated=1
	fi
	if [ "$(uci -q get campus_autologin.main.basip || :)" = 172.25.255.12 ]; then
		uci -q set campus_autologin.main.basip=auto && migrated=1
	fi
	[ "$migrated" = 0 ] || uci -q commit campus_autologin || :
fi
if [ "$boot" = 1 ]; then /etc/init.d/campus-autologin enable; else /etc/init.d/campus-autologin disable; fi
/etc/init.d/campus-autologin restart
/etc/init.d/rpcd reload || :

