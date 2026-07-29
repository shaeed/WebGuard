#!/bin/sh
# WebGuard installer — run this on the router after copying the webguard/ directory
# Usage:  sh install.sh
# Requires: root access, OpenWrt with dnsmasq and iptables


set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== WebGuard Installer ==="
echo ""

# ── Verify we are running on OpenWrt ─────────────────────────────────────────
if [ ! -f /etc/openwrt_release ]; then
    echo "ERROR: This script must be run on an OpenWrt router."
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run as root."
    exit 1
fi

# ── Check dependencies ────────────────────────────────────────────────────────
for cmd in dnsmasq iptables awk grep tail mkfifo uci nslookup; do
    if ! command -v "$cmd" > /dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd"
        exit 1
    fi
done
echo "[OK] Dependencies found"

# ── Install shared library ────────────────────────────────────────────────────
mkdir -p /usr/lib/webguard
cp "${SCRIPT_DIR}/lib/webguard-functions.sh" /usr/lib/webguard/functions.sh
chmod 0644 /usr/lib/webguard/functions.sh
echo "[OK] Installed /usr/lib/webguard/functions.sh"

# ── Install daemon ────────────────────────────────────────────────────────────
cp "${SCRIPT_DIR}/daemon/webguard" /usr/sbin/webguard
chmod 0755 /usr/sbin/webguard
echo "[OK] Installed /usr/sbin/webguard"

# ── Install control tool (manual overrides used by daemon + LuCI UI) ─────────
cp "${SCRIPT_DIR}/tools/webguard-ctl" /usr/sbin/webguard-ctl
chmod 0755 /usr/sbin/webguard-ctl
echo "[OK] Installed /usr/sbin/webguard-ctl"

# ── Install init script ───────────────────────────────────────────────────────
cp "${SCRIPT_DIR}/init.d/webguard" /etc/init.d/webguard
chmod 0755 /etc/init.d/webguard
echo "[OK] Installed /etc/init.d/webguard"

# ── Install status tool ───────────────────────────────────────────────────────
cp "${SCRIPT_DIR}/tools/webguard-status" /usr/bin/webguard-status
chmod 0755 /usr/bin/webguard-status
echo "[OK] Installed /usr/bin/webguard-status"

# ── Install LuCI web UI (skipped if LuCI isn't present) ───────────────────────
LUCI_ROOT=/usr/lib/lua/luci
if [ -d "$LUCI_ROOT" ]; then
    mkdir -p "${LUCI_ROOT}/controller" "${LUCI_ROOT}/view/webguard"
    cp "${SCRIPT_DIR}/luci/controller/webguard.lua" "${LUCI_ROOT}/controller/webguard.lua"
    cp "${SCRIPT_DIR}/luci/view/webguard/status.htm" "${LUCI_ROOT}/view/webguard/status.htm"
    chmod 0644 "${LUCI_ROOT}/controller/webguard.lua" "${LUCI_ROOT}/view/webguard/status.htm"
    echo "[OK] Installed LuCI app (controller + view)"

    # Clear LuCI's controller/index caches so the new menu entry shows up
    rm -f /tmp/luci-indexcache* 2>/dev/null
    rm -rf /tmp/luci-modulecache 2>/dev/null
    echo "[OK] Cleared LuCI cache"
else
    echo "[--] LuCI not found at ${LUCI_ROOT} — skipping web UI (daemon + CLI still installed)"
fi

# ── Install config files (preserve existing) ─────────────────────────────────
mkdir -p /etc/webguard

if [ -f /etc/webguard/config ]; then
    echo "[--] /etc/webguard/config already exists — skipping (your settings preserved)"
else
    cp "${SCRIPT_DIR}/config/config" /etc/webguard/config
    chmod 0644 /etc/webguard/config
    echo "[OK] Installed /etc/webguard/config"
fi

if [ -f /etc/webguard/domains ]; then
    echo "[--] /etc/webguard/domains already exists — skipping (your domains preserved)"
else
    cp "${SCRIPT_DIR}/config/domains" /etc/webguard/domains
    chmod 0644 /etc/webguard/domains
    echo "[OK] Installed /etc/webguard/domains"
fi

if [ -f /etc/webguard/ip_block_exclude ]; then
    echo "[--] /etc/webguard/ip_block_exclude already exists — skipping (your list preserved)"
else
    cp "${SCRIPT_DIR}/config/ip_block_exclude" /etc/webguard/ip_block_exclude
    chmod 0644 /etc/webguard/ip_block_exclude
    echo "[OK] Installed /etc/webguard/ip_block_exclude"
fi

# ── Enable and start ──────────────────────────────────────────────────────────
/etc/init.d/webguard enable
echo "[OK] WebGuard enabled (will start on boot)"

# Clean up any stale sinkhole processes from previous versions
pkill -f 'block-dnsmasq.conf' 2>/dev/null || true
rm -rf /tmp/webguard 2>/dev/null || true

echo ""
echo "Starting WebGuard..."
/etc/init.d/webguard restart
sleep 4

if [ -f /tmp/webguard/webguard.pid ] && kill -0 "$(cat /tmp/webguard/webguard.pid)" 2>/dev/null; then
    echo "[OK] WebGuard is running (PID $(cat /tmp/webguard/webguard.pid))"
else
    echo "[WARN] WebGuard may still be starting up. Check: logread | grep -i webguard"
fi

echo ""
echo "=== Done ==="
echo ""
echo "  Edit domains  : vi /etc/webguard/domains"
echo "  Edit timing   : vi /etc/webguard/config"
echo "  View status   : webguard-status"
echo "  Live status   : webguard-status --watch"
echo "  Manual block  : webguard-ctl block <ip> <domain>"
echo "  Manual reset  : webguard-ctl reset <ip>"
echo "  View logs     : logread | grep -i webguard"
echo "  Restart       : /etc/init.d/webguard restart"
if [ -d "$LUCI_ROOT" ]; then
    ROUTER_LAN_IP="$(uci get network.lan.ipaddr 2>/dev/null || echo '<router-ip>')"
    echo "  Web UI        : http://${ROUTER_LAN_IP}/cgi-bin/luci/admin/services/webguard"
fi
echo ""
