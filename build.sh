#!/bin/sh
# Run on Linux with apk-tools 3.x (including mkpkg) and OpenSSL.
set -eu
cd "$(dirname "$0")"
base=$PWD
version=0.1.0-r10
apk=${APK:-apk}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/root" dist/keys
cp -R root/. "$tmp/root/"
find "$tmp/root" -type d -exec chmod 755 {} +
find "$tmp/root" -type f -exec chmod 644 {} +
chmod 755 "$tmp/root/etc/init.d/campus-autologin" "$tmp/root/etc/hotplug.d/iface/96-campus-autologin" \
	"$tmp/root/usr/libexec/campus-autologin/monitor" "$tmp/root/usr/libexec/campus-autologin/control" \
	"$tmp/root/usr/libexec/campus-autologin/site-auth" "$tmp/root/usr/libexec/rpcd/campus"
key=${SIGN_KEY:-$tmp/campus.pem}
[ -f "$key" ] || openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$key" 2>/dev/null
openssl pkey -in "$key" -pubout -out dist/keys/campus.pem.pub
"$apk" mkpkg --sign-key "$key" --info "name:luci-app-campus-autologin" --info "version:$version" \
	--info "description:Campus uplink monitor, guarded Dr.COM client and LuCI view" \
	--info "arch:noarch" --info "license:MIT" \
	--info "depends:curl bind-dig jsonfilter iw flock openssl-util luci-base rpcd ca-bundle" \
	--files "$tmp/root" --output "$base/dist/luci-app-campus-autologin-$version.apk"
(cd dist && sha256sum "luci-app-campus-autologin-$version.apk" keys/campus.pem.pub >SHA256SUMS)

