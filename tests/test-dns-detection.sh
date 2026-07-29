#!/bin/sh
# webguard/tests/test-dns-detection.sh — tests the REAL DNS-query detection
# pipeline (on_query() + get_domain_group() in the daemon), as opposed to
# selftest.sh which only exercises manual overrides via webguard-ctl.
#
# Runs ON THE ROUTER, as root, against the ALREADY-RUNNING daemon. Injects
# syslog lines via busybox `logger -t 'dnsmasq[PID]' 'query[A] <domain> from
# <ip>'` — confirmed to appear via `logread -f` in exactly the shape the
# daemon's own dnsmasq-log parser expects (case match + awk field
# extraction), so the daemon reacts to these exactly as it would a real
# device's DNS query, with no real client/device needed.
#
# Usage:
#   scp tests/test-dns-detection.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "sh /tmp/test-dns-detection.sh"
#
# Uses dedicated test IPs (.252/.253 by default — edit below if in use on
# your LAN). Real devices are never touched. Exits 0 if everything passed.

set -u

TEST_IP_C="192.168.10.252"
TEST_IP_D="192.168.10.253"
TEST_DOMAIN_A="facebook.com"     # must be in /etc/webguard/domains
TEST_DOMAIN_B="instagram.com"    # must be in /etc/webguard/domains, different from A
TEST_SUBDOMAIN="m.${TEST_DOMAIN_A}"
TEST_UNTRACKED="selftest-untracked-probe.example"

PASS=0
FAIL=0
_pid_counter=20000

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
section() { printf '\n== %s ==\n' "$1"; }

# inject_query <domain> <ip> — simulate a device's DNS query for <domain>
# by writing a syslog line shaped exactly like dnsmasq's own query log line.
inject_query() {
    _pid_counter=$((_pid_counter + 1))
    logger -t "dnsmasq[${_pid_counter}]" "query[A] $1 from $2"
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

if ! command -v logger >/dev/null 2>&1; then
    echo "ERROR: 'logger' not found — can't inject test log lines."
    exit 1
fi

for d in "$TEST_DOMAIN_A" "$TEST_DOMAIN_B"; do
    grep -qx "$d" "$DOMAINS_FILE" 2>/dev/null \
        || { echo "ERROR: $d must be in $DOMAINS_FILE — edit TEST_DOMAIN_A/B or add it, then re-run."; exit 1; }
done
pass "$TEST_DOMAIN_A and $TEST_DOMAIN_B are both tracked"

cleanup() {
    webguard-ctl reset "$TEST_IP_C" >/dev/null 2>&1
    webguard-ctl reset "$TEST_IP_D" >/dev/null 2>&1
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP_C" | tr '.' '_')@"* 2>/dev/null
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP_D" | tr '.' '_')@"* 2>/dev/null
}
trap cleanup EXIT INT TERM
cleanup >/dev/null 2>&1   # in case a previous run left something behind

# ── 1. Untracked domain is ignored ──────────────────────────────────────────
section "Untracked domain"

inject_query "$TEST_UNTRACKED" "$TEST_IP_C"
sleep 2

if [ ! -e "$(_sf "$TEST_IP_C" "$TEST_UNTRACKED")" ]; then
    pass "no state file created for an untracked domain"
else
    fail "no state file created for an untracked domain"
fi

# ── 2. Tracked domain (exact match) creates ALLOWED state ──────────────────
section "Tracked domain — exact match"

inject_query "$TEST_DOMAIN_A" "$TEST_IP_C"
sleep 2

state=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" STATE)
[ "$state" = "ALLOWED" ] \
    && pass "query for '$TEST_DOMAIN_A' creates ALLOWED state" \
    || fail "query for '$TEST_DOMAIN_A' creates ALLOWED state (got: '$state')"

first_seen_1=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" FIRST_SEEN)
[ -n "$first_seen_1" ] && [ "$first_seen_1" -gt 0 ] 2>/dev/null \
    && pass "FIRST_SEEN was recorded" \
    || fail "FIRST_SEEN was recorded (got: '$first_seen_1')"

# ── 3. Subdomain matches the parent group ───────────────────────────────────
section "Subdomain matching"

inject_query "$TEST_SUBDOMAIN" "$TEST_IP_D"
sleep 2

state=$(sf_get "$TEST_IP_D" "$TEST_DOMAIN_A" STATE)
[ "$state" = "ALLOWED" ] \
    && pass "query for subdomain '$TEST_SUBDOMAIN' matches group '$TEST_DOMAIN_A'" \
    || fail "query for subdomain '$TEST_SUBDOMAIN' matches group '$TEST_DOMAIN_A' (got: '$state')"

# ── 4. Re-querying an ALLOWED domain doesn't reset its timer ────────────────
section "Idempotency: re-query while ALLOWED"

sleep 1
inject_query "$TEST_DOMAIN_A" "$TEST_IP_C"
sleep 2

first_seen_2=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" FIRST_SEEN)
[ "$first_seen_1" = "$first_seen_2" ] \
    && pass "FIRST_SEEN unchanged by a second query while already ALLOWED" \
    || fail "FIRST_SEEN unchanged by a second query while already ALLOWED (was $first_seen_1, now $first_seen_2)"

# ── 5. Per-device isolation ──────────────────────────────────────────────────
section "Per-device isolation"

# TEST_IP_C and TEST_IP_D both queried TEST_DOMAIN_A above — confirm they
# got independent state files, not sharing one.
sf_c=$(_sf "$TEST_IP_C" "$TEST_DOMAIN_A")
sf_d=$(_sf "$TEST_IP_D" "$TEST_DOMAIN_A")
if [ -f "$sf_c" ] && [ -f "$sf_d" ] && [ "$sf_c" != "$sf_d" ]; then
    pass "two devices querying the same site get independent state files"
else
    fail "two devices querying the same site get independent state files"
fi

webguard-ctl block "$TEST_IP_C" "$TEST_DOMAIN_A" >/dev/null
state_c=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" STATE)
state_d=$(sf_get "$TEST_IP_D" "$TEST_DOMAIN_A" STATE)
[ "$state_c" = "BLOCKED" ] && [ "$state_d" = "ALLOWED" ] \
    && pass "blocking the site for one device leaves the other device's access untouched" \
    || fail "blocking the site for one device leaves the other device's access untouched (C=$state_c, D=$state_d)"
webguard-ctl unblock "$TEST_IP_C" "$TEST_DOMAIN_A" >/dev/null

# ── 6. Per-site isolation (same device, two different tracked sites) ───────
section "Per-site isolation"

# Section 5 unblocked TEST_DOMAIN_A for TEST_IP_C as part of its own test —
# re-establish ALLOWED for A before checking it's independent of B.
inject_query "$TEST_DOMAIN_A" "$TEST_IP_C"
inject_query "$TEST_DOMAIN_B" "$TEST_IP_C"
sleep 2

state_a=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" STATE)
state_b=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_B" STATE)
[ "$state_a" = "ALLOWED" ] && [ "$state_b" = "ALLOWED" ] \
    && pass "same device tracks two different sites independently" \
    || fail "same device tracks two different sites independently (A=$state_a, B=$state_b)"

webguard-ctl block "$TEST_IP_C" "$TEST_DOMAIN_A" >/dev/null
state_a=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_A" STATE)
state_b=$(sf_get "$TEST_IP_C" "$TEST_DOMAIN_B" STATE)
[ "$state_a" = "BLOCKED" ] && [ "$state_b" = "ALLOWED" ] \
    && pass "blocking site A for a device leaves site B unaffected for the same device" \
    || fail "blocking site A for a device leaves site B unaffected for the same device (A=$state_a, B=$state_b)"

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
