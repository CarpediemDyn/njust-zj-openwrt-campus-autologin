#!/bin/sh
set -eu
if [ -x /etc/init.d/campus-autologin ]; then
	/etc/init.d/campus-autologin stop
	/etc/init.d/campus-autologin disable
fi
if apk info -e luci-app-campus-autologin >/dev/null 2>&1; then
	apk --no-network --repositories-file /dev/null del luci-app-campus-autologin
fi
/etc/init.d/rpcd reload
echo 'Saved credentials and protected trust files are retained in /etc/campus-autologin.'

