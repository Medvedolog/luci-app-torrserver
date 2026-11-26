#!/bin/sh
# Universal TorrServer + LuCI installer for OpenWrt (opkg/IPK and apk/APK).
set -eu

REPO="Medvedolog/luci-app-torrserver"
API="https://api.github.com/repos/$REPO/releases/latest"
TMP=""
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }
cleanup() { [ -z "$TMP" ] || rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

[ "$(id -u)" -eq 0 ] || fail "Run as root on OpenWrt."
[ -r /etc/openwrt_release ] || fail "OpenWrt release information not found."
command -v uci >/dev/null 2>&1 || fail "UCI is required."
if command -v apk >/dev/null 2>&1 && apk --version >/dev/null 2>&1; then
    MANAGER=apk
    EXT=apk
    UI_ARCH=noarch
elif command -v opkg >/dev/null 2>&1; then
    MANAGER=opkg
    EXT=ipk
    UI_ARCH=all
else
    fail "Neither OpenWrt apk nor opkg was found."
fi

# /etc/openwrt_release provides the exact OpenWrt package architecture.
ARCH=$(sed -n "s/^DISTRIB_ARCH=['\"]\{0,1\}\([^'\"]*\).*/\1/p" /etc/openwrt_release | head -n 1)
[ -n "$ARCH" ] || fail "Cannot detect DISTRIB_ARCH."
case "$ARCH" in
    aarch64_generic|aarch64_cortex-a53|x86_64) ;;
    *) fail "Unsupported package architecture: $ARCH (supported: aarch64_generic, aarch64_cortex-a53, x86_64)." ;;
esac

if command -v curl >/dev/null 2>&1; then
    download() { curl -fLsS --retry 2 --connect-timeout 15 "$1" -o "$2"; }
elif command -v wget >/dev/null 2>&1; then
    download() { wget -q -O "$2" "$1"; }
else
    fail "curl or wget is required for HTTPS downloads."
fi
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required."

TMP=$(mktemp -d /tmp/torrserver-install.XXXXXX) || fail "Cannot create temporary directory."
info "OpenWrt architecture: $ARCH; package manager: $MANAGER"
download "$API" "$TMP/release.json" || fail "Cannot download release metadata from GitHub."
# GitHub returns one browser_download_url per asset. Match exact package names,
# avoiding UPX/official alternatives and cross-architecture packages.
asset_url() {
    grep '"browser_download_url"' "$TMP/release.json" |
        sed -n 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
        grep -E "/$1_[^/]+_$2\\.$EXT$" | head -n 1 || :
}
DAEMON_URL=$(asset_url torrserver "$ARCH")
LUCI_URL=$(asset_url luci-app-torrserver "$UI_ARCH")
SUMS_URL=$(grep '"browser_download_url"' "$TMP/release.json" |
    sed -n 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
    grep '/SHA256SUMS.txt$' | head -n 1 || :)
[ -n "$DAEMON_URL" ] || fail "Latest release does not include torrserver for $ARCH ($EXT)."
[ -n "$LUCI_URL" ] || fail "Latest release does not include LuCI for $UI_ARCH ($EXT)."
[ -n "$SUMS_URL" ] || fail "Latest release has no SHA256SUMS.txt; refusing unverified installation."
DAEMON_FILE=${DAEMON_URL##*/}
LUCI_FILE=${LUCI_URL##*/}
info "Downloading $DAEMON_FILE"
download "$DAEMON_URL" "$TMP/$DAEMON_FILE" || fail "Daemon package download failed."
info "Downloading $LUCI_FILE"
download "$LUCI_URL" "$TMP/$LUCI_FILE" || fail "LuCI package download failed."
download "$SUMS_URL" "$TMP/SHA256SUMS.txt" || fail "Checksum download failed."

verify() {
    NAME=$1
    # Accept standard sha256sum lines: HASH [*]FILENAME (possibly ./FILENAME).
    LINE=$(grep -E "^[[:xdigit:]]{64}[[:space:]]+\\*?(\\./)?$NAME$" "$TMP/SHA256SUMS.txt" | head -n 1 || :)
    [ -n "$LINE" ] || fail "SHA256 checksum missing for $NAME."
    EXPECTED=$(printf '%s\n' "$LINE" | cut -c 1-64)
    ACTUAL=$(sha256sum "$TMP/$NAME" | cut -c 1-64)
    [ "$EXPECTED" = "$ACTUAL" ] || fail "SHA256 mismatch for $NAME."
}
verify "$DAEMON_FILE"
verify "$LUCI_FILE"
info "SHA256 verified for both packages."

if [ -f /etc/config/torrserver ]; then
    cp -p /etc/config/torrserver "$TMP/torrserver.config.backup"
    BACKUP="/etc/config/torrserver.backup-$(date +%Y%m%d-%H%M%S)"
    cp -p /etc/config/torrserver "$BACKUP" || fail "Cannot back up UCI configuration."
    info "Configuration backed up to $BACKUP"
fi

info "Installing TorrServer and LuCI..."
if [ "$MANAGER" = apk ]; then
    # OpenWrt 25.12 uses APK v3. These release packages are unsigned.
    apk add --allow-untrusted "$TMP/$DAEMON_FILE" "$TMP/$LUCI_FILE" ||
        fail "APK install failed (ensure packages use the OpenWrt APK v3 format)."
else
    opkg install "$TMP/$DAEMON_FILE" "$TMP/$LUCI_FILE" ||
        fail "IPK install failed."
fi

[ -x /etc/init.d/torrserver ] || fail "Installed package is missing TorrServer init script."
/etc/init.d/torrserver enable
/etc/init.d/torrserver restart || /etc/init.d/torrserver start ||
    fail "Packages installed but TorrServer could not be started."
if [ -x /etc/init.d/rpcd ]; then /etc/init.d/rpcd restart || :; fi
info "Installation complete. LuCI: Services > TorrServer"
info "TorrServer Web UI: http://<router-ip>:8090/"
/etc/init.d/torrserver status || :
