#!/bin/sh
# webguard/tests/test-timers.sh — tests the daemon's automatic timer engine
# (check_timers() in daemon/webguard): ALLOWED -> BLOCKED after the allow
# window, and BLOCKED -> IDLE after the cooldown, both happening on their
# own with no manual webguard-ctl call.
#
# check_timers() only runs when a new syslog line arrives AND >=30s have
# passed since it last ran, so this test backdates FIRST_SEEN/BLOCK_START
# (using the CURRENTLY CONFIGURED ALLOW_SECONDS/BLOCK_SECONDS, whatever they
# are) so the elapsed-time condition is already true, then repeatedly nudges
# the daemon with injected log lines while polling for the transition. This
# takes real wall-clock time (~30-60s per phase) — that's inherent to
# testing a real 30s-interval engine, not a bug in the test.
#
# Runs ON THE ROUTER, as root, against the ALREADY-RUNNING daemon.
#
# Usage:
#   scp tests/test-timers.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "sh /tmp/test-timers.sh"
#
# Uses a dedicated test IP (.254 by default). Real devices are never
# touched. Exits 0 if everything passed.

set -u

TEST_IP="192.168.10.254"
TEST_DOMAIN="facebook.com"    # must be in /etc/webguard/domains
POLL_TIMEOUT=60               # seconds to wait for an automatic transition
NUDGE_PID=40000

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
section() { printf '\n== %s ==\n' "$1"; }

# poll_until_state <expected_state> <timeout_seconds> — repeatedly nudges
# the daemon's log-watching loop (any line triggers its periodic timer
# check if >=30s have passed) while waiting for TEST_IP/TEST_DOMAIN to
# reach <expected_state>. Returns 0 as soon as it does, 1 on timeout.
poll_until_state() {
    local expected="$1" timeout="$2" waited st
    waited=0
    while [ "$waited" -lt "$timeout" ]; do
        NUDGE_PID=$((NUDGE_PID + 1))
        logger -t "dnsmasq[${NUDGE_PID}]" "query[A] selftest-timer-nudge.example from 192.168.10.249"
        sleep 4
        waited=$((waited + 4))
        st=$(sf_get "$TEST_IP" "$TEST_DOMAIN" STATE)
        [ "$st" = "$expected" ] && { printf '  (reached %s after ~%ss)\n' "$expected" "$waited"; return 0; }
    done
    return 1
}

# ── Pre-flight ─────────────────────────────────────────────────────────────
section "Pre-flight"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root, on the router."
    exit 1
fi

. /usr/lib/webguard/functions.sh

if [ -f "${RUN_DIR}/webguard.pid" ] && kill -0 "$(cat "${RUN_DIR}/webguard.pid")" 2>/dev/null; then
    pass "webguard daemon is running (required — this test needs it live)"
else
    echo "ERROR: webguard daemon is not running. Start it first: /etc/init.d/webguard restart"
    exit 1
fi

command -v logger >/dev/null 2>&1 || { echo "ERROR: 'logger' not found."; exit 1; }

grep -qx "$TEST_DOMAIN" "$DOMAINS_FILE" 2>/dev/null \
    || { echo "ERROR: $TEST_DOMAIN must be in $DOMAINS_FILE — edit TEST_DOMAIN or add it, then re-run."; exit 1; }

printf '  Current config: ALLOW_SECONDS=%s BLOCK_SECONDS=%s (test backdates timestamps using these, so it works at any config)\n' \
    "$ALLOW_SECONDS" "$BLOCK_SECONDS"
pass "$TEST_DOMAIN is tracked"

cleanup() {
    webguard-ctl reset "$TEST_IP" >/dev/null 2>&1
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP" | tr '.' '_')@"* 2>/dev/null
}
trap cleanup EXIT INT TERM
cleanup >/dev/null 2>&1

# ── 1. Automatic ALLOWED -> BLOCKED ─────────────────────────────────────────
section "Automatic ALLOWED -> BLOCKED (may take up to ${POLL_TIMEOUT}s)"

now=$(date +%s)
backdated_first_seen=$((now - ALLOW_SECONDS - 90))
sf_init "$TEST_IP" "$TEST_DOMAIN" "$backdated_first_seen"

state=$(sf_get "$TEST_IP" "$TEST_DOMAIN" STATE)
[ "$state" = "ALLOWED" ] \
    && pass "seeded ALLOWED state with a backdated FIRST_SEEN" \
    || { fail "seeded ALLOWED state with a backdated FIRST_SEEN (got: '$state')"; }

if poll_until_state "BLOCKED" "$POLL_TIMEOUT"; then
    pass "daemon's own timer engine transitioned ALLOWED -> BLOCKED automatically"
else
    fail "daemon's own timer engine transitioned ALLOWED -> BLOCKED automatically (timed out after ${POLL_TIMEOUT}s)"
fi

block_start=$(sf_get "$TEST_IP" "$TEST_DOMAIN" BLOCK_START)
[ -n "$block_start" ] && [ "$block_start" -gt 0 ] 2>/dev/null \
    && pass "BLOCK_START was recorded" \
    || fail "BLOCK_START was recorded (got: '$block_start')"

port=$(_sinkhole_port "$TEST_IP")
iptables -t nat -C PREROUTING -s "$TEST_IP" -p udp --dport 53 -j REDIRECT --to-port "$port" 2>/dev/null \
    && pass "sinkhole/iptables were applied as a side effect of the automatic transition" \
    || fail "sinkhole/iptables were applied as a side effect of the automatic transition"

# ── 2. Automatic BLOCKED -> IDLE ────────────────────────────────────────────
section "Automatic BLOCKED -> IDLE (may take up to ${POLL_TIMEOUT}s)"

now=$(date +%s)
backdated_block_start=$((now - BLOCK_SECONDS - 90))
sf_set "$TEST_IP" "$TEST_DOMAIN" BLOCK_START "$backdated_block_start"
sf_set "$TEST_IP" "$TEST_DOMAIN" STATE BLOCKED

state=$(sf_get "$TEST_IP" "$TEST_DOMAIN" STATE)
[ "$state" = "BLOCKED" ] \
    && pass "seeded BLOCKED state with a backdated BLOCK_START" \
    || fail "seeded BLOCKED state with a backdated BLOCK_START (got: '$state')"

if poll_until_state "IDLE" "$POLL_TIMEOUT"; then
    pass "daemon's own timer engine transitioned BLOCKED -> IDLE automatically"
else
    fail "daemon's own timer engine transitioned BLOCKED -> IDLE automatically (timed out after ${POLL_TIMEOUT}s)"
fi

first_seen=$(sf_get "$TEST_IP" "$TEST_DOMAIN" FIRST_SEEN)
block_start=$(sf_get "$TEST_IP" "$TEST_DOMAIN" BLOCK_START)
[ "$first_seen" = "0" ] && [ "$block_start" = "0" ] \
    && pass "FIRST_SEEN and BLOCK_START reset to 0 on returning to IDLE" \
    || fail "FIRST_SEEN and BLOCK_START reset to 0 on returning to IDLE (FIRST_SEEN='$first_seen', BLOCK_START='$block_start')"

port=$(_sinkhole_port "$TEST_IP")
iptables -t nat -C PREROUTING -s "$TEST_IP" -p udp --dport 53 -j REDIRECT --to-port "$port" 2>/dev/null \
    && fail "sinkhole/iptables removed once back to IDLE (rule still present)" \
    || pass "sinkhole/iptables removed once back to IDLE"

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
