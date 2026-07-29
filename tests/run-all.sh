#!/bin/sh
# webguard/tests/run-all.sh — runs every test suite in this directory in
# sequence and prints an aggregate summary at the end.
#
# Runs ON THE ROUTER, as root, after install.sh.
#
# Usage:
#   scp -r tests root@<router-ip>:/tmp/webguard-tests
#   ssh root@<router-ip> "cd /tmp/webguard-tests && sh run-all.sh"
#
# The LuCI HTTP API suite only runs if WEBGUARD_TEST_LUCI_PASS is set (it
# needs admin credentials — never hardcode a password in any of these
# files):
#   ssh root@<router-ip> "cd /tmp/webguard-tests && WEBGUARD_TEST_LUCI_PASS='...' sh run-all.sh"
#
# Takes a few minutes total — test-timers.sh alone takes ~60-90s since it
# waits on the daemon's real 30-second timer engine rather than faking it.

set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

SUITES_RUN=0
SUITES_FAILED=0

run_suite() {
    name="$1"
    file="$2"
    if [ ! -f "$file" ]; then
        printf '\n########## SKIP: %s (%s not found) ##########\n' "$name" "$file"
        return
    fi
    printf '\n########## %s ##########\n' "$name"
    sh "$file"
    rc=$?
    SUITES_RUN=$((SUITES_RUN + 1))
    [ "$rc" -ne 0 ] && SUITES_FAILED=$((SUITES_FAILED + 1))
}

run_suite "Core: manual overrides + IP-layer blocking" "selftest.sh"
run_suite "DNS query auto-detection" "test-dns-detection.sh"
run_suite "Automatic timer engine" "test-timers.sh"
run_suite "webguard-status CLI" "test-webguard-status.sh"

if [ -n "${WEBGUARD_TEST_LUCI_PASS:-}" ]; then
    run_suite "LuCI HTTP API" "test-luci-api.sh"
else
    printf '\n########## SKIP: LuCI HTTP API (set WEBGUARD_TEST_LUCI_PASS to include it) ##########\n'
fi

printf '\n============================================================\n'
printf 'Suites run: %d, suites with failures: %d\n' "$SUITES_RUN" "$SUITES_FAILED"

if [ "$SUITES_FAILED" -eq 0 ]; then
    echo "ALL SUITES PASSED"
    exit 0
else
    echo "SOME SUITES FAILED — scroll up for details"
    exit 1
fi
