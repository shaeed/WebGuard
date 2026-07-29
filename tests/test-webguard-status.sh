#!/bin/sh
# webguard/tests/test-webguard-status.sh — tests the webguard-status CLI
# tool's output against known, directly-seeded state (doesn't need the
# daemon running — webguard-status only reads state files).
#
# Runs ON THE ROUTER, as root.
#
# Usage:
#   scp tests/test-webguard-status.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "sh /tmp/test-webguard-status.sh"
#
# Uses a dedicated test IP (.248 by default). Real devices are never
# touched (their state files are never moved or modified). Exits 0 if
# everything passed.

set -u

TEST_IP="192.168.10.248"
TEST_DOMAIN="facebook.com"    # must be in /etc/webguard/domains

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
section() { printf '\n== %s ==\n' "$1"; }

# ── Pre-flight ─────────────────────────────────────────────────────────────
section "Pre-flight"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root, on the router."
    exit 1
fi

command -v webguard-status >/dev/null 2>&1 || { echo "ERROR: webguard-status not found on PATH."; exit 1; }

. /usr/lib/webguard/functions.sh

grep -qx "$TEST_DOMAIN" "$DOMAINS_FILE" 2>/dev/null \
    || { echo "ERROR: $TEST_DOMAIN must be in $DOMAINS_FILE — edit TEST_DOMAIN or add it, then re-run."; exit 1; }
pass "$TEST_DOMAIN is tracked"

cleanup() {
    rm -f "${STATE_DIR}/$(printf '%s' "$TEST_IP" | tr '.' '_')@"* 2>/dev/null
}
trap cleanup EXIT INT TERM
cleanup >/dev/null 2>&1

# ── 1. ALLOWED entry renders correctly ──────────────────────────────────────
section "ALLOWED entry"

sf_init "$TEST_IP" "$TEST_DOMAIN" "$(date +%s)"
out=$(webguard-status)

echo "$out" | grep -q "$TEST_IP" \
    && pass "output contains the test IP" \
    || fail "output contains the test IP"

echo "$out" | grep "$TEST_IP" | grep -q "$TEST_DOMAIN" \
    && pass "row contains the tracked domain" \
    || fail "row contains the tracked domain"

echo "$out" | grep "$TEST_IP" | grep -q "ALLOWED" \
    && pass "row shows ALLOWED state" \
    || fail "row shows ALLOWED state"

echo "$out" | grep "$TEST_IP" | grep -q "block in" \
    && pass "REMAINING column shows 'block in ...' for an ALLOWED site" \
    || fail "REMAINING column shows 'block in ...' for an ALLOWED site"

echo "$out" | grep "$TEST_IP" | grep -q "unknown" \
    && pass "MAC falls back to 'unknown' when not resolvable via ARP" \
    || fail "MAC falls back to 'unknown' when not resolvable via ARP"

# ── 2. BLOCKED entry renders correctly ──────────────────────────────────────
section "BLOCKED entry"

sf_set "$TEST_IP" "$TEST_DOMAIN" STATE BLOCKED
sf_set "$TEST_IP" "$TEST_DOMAIN" BLOCK_START "$(date +%s)"
out=$(webguard-status)

echo "$out" | grep "$TEST_IP" | grep -q "BLOCKED" \
    && pass "row shows BLOCKED state" \
    || fail "row shows BLOCKED state"

echo "$out" | grep "$TEST_IP" | grep -q "unblock in" \
    && pass "REMAINING column shows 'unblock in ...' for a BLOCKED site" \
    || fail "REMAINING column shows 'unblock in ...' for a BLOCKED site"

# ── 3. Table header is well-formed ──────────────────────────────────────────
section "Table structure"

echo "$out" | grep -q "IP" && echo "$out" | grep -q "STATE" && echo "$out" | grep -q "REMAINING" \
    && pass "header row contains expected column names" \
    || fail "header row contains expected column names"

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
