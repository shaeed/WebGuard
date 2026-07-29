#!/bin/sh
# webguard/tests/selftest.sh — automated smoke test for WebGuard.
#
# Runs ON THE ROUTER, as root, AFTER install.sh. Verifies the DNS sinkhole
# (block/unblock/reset), the IP-layer block (including the YouTube/Google
# exclusion and the IP_BLOCK_ENABLED kill switch), input validation, and
# that both survive a daemon restart while a device is blocked.
#
# Usage:
#   scp tests/selftest.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "sh /tmp/selftest.sh"
#
# Uses two dedicated test IPs (TEST_IP_A/B below, .250/.251 by default) —
# these are just labels for state files / iptables rules, no real device
# needs to exist there. Real devices are never touched. If those addresses
# happen to be in active use on your LAN, change them below first.
#
# Exits 0 if everything passed, 1 if anything failed.

set -u

TEST_IP_A="192.168.10.250"
TEST_IP_B="192.168.10.251"
TEST_DOMAIN_TRACKED="facebook.com"    # must be in /etc/webguard/domains
TEST_DOMAIN_EXCLUDED="youtube.com"    # must be in /etc/webguard/ip_block_exclude

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
section() { printf '\n== %s ==\n' "$1"; }

_wait_for_restart() {
    # Polls the log rather than sleeping a fixed duration: `/etc/init.d/webguard
    # restart` returns as soon as procd is told to restart, well before
    # teardown/setup actually finish (see CLAUDE.md — a race here was found
    # and documented during development).
    i=0
    while [ "$i" -lt 20 ]; do
        tail -n 1 "$LOG_FILE" 2>/dev/null | grep -q "Monitoring syslog" && return 0
        i=$((i + 1))
        sleep 1
    done
    return 1
}

# ── Pre-flight ─────────────────────────────────────────────────────────────
section "Pre-flight"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root, on the router."
    exit 1
fi

if ! command -v webguard-ctl >/dev/null 2>&1; then
    echo "ERROR: webguard-ctl not found on PATH — run install.sh first."
    exit 1
fi

. /usr/lib/webguard/functions.sh

if [ -f "${RUN_DIR}/webguard.pid" ] && kill -0 "$(cat "${RUN_DIR}/webguard.pid")" 2>/dev/null; then
    pass "webguard daemon is running"
else
    fail "webguard daemon is running"
fi

if grep -qx "$TEST_DOMAIN_TRACKED" "$DOMAINS_FILE" 2>/dev/null; then
    pass "$TEST_DOMAIN_TRACKED is tracked (in $DOMAINS_FILE)"
else
    echo "ERROR: $TEST_DOMAIN_TRACKED must be in $DOMAINS_FILE — edit TEST_DOMAIN_TRACKED or add it, then re-run."
    exit 1
fi

if is_ip_block_excluded "$TEST_DOMAIN_EXCLUDED"; then
    pass "$TEST_DOMAIN_EXCLUDED is IP-block-excluded (in $IP_BLOCK_EXCLUDE_FILE)"
else
    echo "ERROR: $TEST_DOMAIN_EXCLUDED must be in $IP_BLOCK_EXCLUDE_FILE — edit TEST_DOMAIN_EXCLUDED or add it, then re-run."
    exit 1
fi

SAVED_CONFIG=""
cleanup() {
    webguard-ctl reset "$TEST_IP_A" >/dev/null 2>&1
    webguard-ctl reset "$TEST_IP_B" >/dev/null 2>&1
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP_A" | tr '.' '_')@"* 2>/dev/null
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP_B" | tr '.' '_')@"* 2>/dev/null
    if [ -n "$SAVED_CONFIG" ] && [ -f "$SAVED_CONFIG" ]; then
        cp "$SAVED_CONFIG" "$CONFIG_FILE"
        rm -f "$SAVED_CONFIG"
        /etc/init.d/webguard restart >/dev/null 2>&1
        _wait_for_restart >/dev/null 2>&1
    fi
}
trap cleanup EXIT INT TERM

# ── 1. DNS sinkhole: force-block / unblock (core feature) ──────────────────
section "DNS sinkhole: force-block / unblock"

webguard-ctl block "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null

state=$(sf_get "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" STATE)
[ "$state" = "BLOCKED" ] \
    && pass "state file shows BLOCKED after webguard-ctl block" \
    || fail "state file shows BLOCKED after webguard-ctl block (got: '$state')"

port=$(_sinkhole_port "$TEST_IP_A")
conf=$(_sinkhole_conf "$TEST_IP_A")
[ -f "$conf" ] && grep -q "$TEST_DOMAIN_TRACKED" "$conf" \
    && pass "sinkhole conf written for $TEST_IP_A (port $port)" \
    || fail "sinkhole conf written for $TEST_IP_A"

iptables -t nat -C PREROUTING -s "$TEST_IP_A" -p udp --dport 53 -j REDIRECT --to-port "$port" 2>/dev/null \
    && pass "PREROUTING DNS redirect rule present" \
    || fail "PREROUTING DNS redirect rule present"

iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null \
    && pass "INPUT accept rule present for sinkhole port $port" \
    || fail "INPUT accept rule present for sinkhole port $port"

webguard-ctl unblock "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null

state=$(sf_get "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" STATE)
[ "$state" = "IDLE" ] \
    && pass "state file shows IDLE after webguard-ctl unblock" \
    || fail "state file shows IDLE after webguard-ctl unblock (got: '$state')"

iptables -t nat -C PREROUTING -s "$TEST_IP_A" -p udp --dport 53 -j REDIRECT --to-port "$port" 2>/dev/null \
    && fail "PREROUTING redirect rule removed after unblock (still present)" \
    || pass "PREROUTING redirect rule removed after unblock"

# ── 2. IP-layer block: tracked, non-excluded domain ─────────────────────────
section "IP-layer block: tracked domain ($TEST_DOMAIN_TRACKED)"

webguard-ctl block "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null
sleep 1

cache=$(_domain_ip_cache_file "$TEST_DOMAIN_TRACKED")
if [ -s "$cache" ]; then
    pass "ipcache populated for $TEST_DOMAIN_TRACKED ($(wc -l < "$cache") IP(s))"
else
    fail "ipcache populated for $TEST_DOMAIN_TRACKED"
fi

blocked_ip=$(head -n1 "$cache" 2>/dev/null)
if [ -n "$blocked_ip" ]; then
    iptables -C FORWARD -s "$TEST_IP_A" -d "$blocked_ip" -p tcp --dport 443 -j REJECT 2>/dev/null \
        && pass "FORWARD REJECT rule present for $TEST_IP_A -> $blocked_ip (tcp/443)" \
        || fail "FORWARD REJECT rule present for $TEST_IP_A -> $blocked_ip (tcp/443)"
else
    fail "had an IP to check the FORWARD rule against (ipcache empty)"
fi

webguard-ctl unblock "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null
sleep 1

if [ -n "$blocked_ip" ]; then
    iptables -C FORWARD -s "$TEST_IP_A" -d "$blocked_ip" -p tcp --dport 443 -j REJECT 2>/dev/null \
        && fail "FORWARD rule removed after unblock (still present)" \
        || pass "FORWARD rule removed after unblock"
fi

# ── 3. IP-block exclusion (YouTube / Google) ────────────────────────────────
section "IP-layer block exclusion: $TEST_DOMAIN_EXCLUDED"

webguard-ctl block "$TEST_IP_B" "$TEST_DOMAIN_EXCLUDED" >/dev/null
sleep 1

excl_cache=$(_domain_ip_cache_file "$TEST_DOMAIN_EXCLUDED")
[ -f "$excl_cache" ] \
    && fail "ipcache NOT created for excluded domain (file exists — should not)" \
    || pass "ipcache NOT created for excluded domain $TEST_DOMAIN_EXCLUDED"

fwd_count=$(iptables -L FORWARD -n | grep -c "$TEST_IP_B")
[ "$fwd_count" -eq 0 ] \
    && pass "no FORWARD rules for $TEST_IP_B (excluded domain never IP-blocked)" \
    || fail "no FORWARD rules for $TEST_IP_B (found $fwd_count)"

conf_b=$(_sinkhole_conf "$TEST_IP_B")
[ -f "$conf_b" ] && grep -q "$TEST_DOMAIN_EXCLUDED" "$conf_b" \
    && pass "DNS sinkhole still applies to the excluded domain (defense in depth intact)" \
    || fail "DNS sinkhole still applies to the excluded domain"

webguard-ctl unblock "$TEST_IP_B" "$TEST_DOMAIN_EXCLUDED" >/dev/null

# ── 4. IP_BLOCK_ENABLED kill switch ─────────────────────────────────────────
section "IP_BLOCK_ENABLED kill switch"

SAVED_CONFIG="/tmp/webguard-selftest-config.bak"
cp "$CONFIG_FILE" "$SAVED_CONFIG"

{
    grep -v '^IP_BLOCK_ENABLED=' "$CONFIG_FILE" 2>/dev/null
    echo "IP_BLOCK_ENABLED=0"
} > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"

/etc/init.d/webguard restart >/dev/null 2>&1
_wait_for_restart || echo "  (warning: restart taking longer than expected — results below may be unreliable)"

webguard-ctl block "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null
sleep 1

fwd_count=$(iptables -L FORWARD -n | grep -c "$TEST_IP_A")
[ "$fwd_count" -eq 0 ] \
    && pass "IP_BLOCK_ENABLED=0 suppresses IP-block rules" \
    || fail "IP_BLOCK_ENABLED=0 suppresses IP-block rules (found $fwd_count)"

webguard-ctl unblock "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null

cp "$SAVED_CONFIG" "$CONFIG_FILE"
rm -f "$SAVED_CONFIG"
SAVED_CONFIG=""
/etc/init.d/webguard restart >/dev/null 2>&1
_wait_for_restart || echo "  (warning: restart taking longer than expected)"

# ── 5. Survives a daemon restart while blocked ──────────────────────────────
section "Sinkhole + IP-block survive a daemon restart"

webguard-ctl block "$TEST_IP_A" "$TEST_DOMAIN_TRACKED" >/dev/null
sleep 1

/etc/init.d/webguard restart >/dev/null 2>&1
_wait_for_restart || echo "  (warning: restart taking longer than expected)"

port=$(_sinkhole_port "$TEST_IP_A")
iptables -t nat -C PREROUTING -s "$TEST_IP_A" -p udp --dport 53 -j REDIRECT --to-port "$port" 2>/dev/null \
    && pass "DNS redirect rule survived the restart" \
    || fail "DNS redirect rule survived the restart"

cache=$(_domain_ip_cache_file "$TEST_DOMAIN_TRACKED")
blocked_ip=$(head -n1 "$cache" 2>/dev/null)
if [ -n "$blocked_ip" ]; then
    iptables -C FORWARD -s "$TEST_IP_A" -d "$blocked_ip" -p tcp --dport 443 -j REJECT 2>/dev/null \
        && pass "IP-block rule survived the restart" \
        || fail "IP-block rule survived the restart"
fi

webguard-ctl reset "$TEST_IP_A" >/dev/null

# ── 6. Input validation (webguard-ctl rejects bad input) ───────────────────
section "Input validation"

webguard-ctl block "999.1.1.1" "$TEST_DOMAIN_TRACKED" >/dev/null 2>&1 \
    && fail "rejects an invalid IP" \
    || pass "rejects an invalid IP"

webguard-ctl block "$TEST_IP_A" 'bad;domain' >/dev/null 2>&1 \
    && fail "rejects a domain with shell metacharacters" \
    || pass "rejects a domain with shell metacharacters"

# ── Summary ──────────────────────────────────────────────────────────────
section "Summary"
printf '%d passed, %d failed\n' "$PASS" "$FAIL"

if [ "$FAIL" -eq 0 ]; then
    echo "ALL TESTS PASSED"
    exit 0
else
    echo "SOME TESTS FAILED"
    exit 1
fi
