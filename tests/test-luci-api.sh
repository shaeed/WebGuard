#!/bin/sh
# webguard/tests/test-luci-api.sh — tests the LuCI web UI's HTTP API
# (luci/controller/webguard.lua): login, status_json, config_get/config_set
# (including validation of bad input), domains_get/domains_set, override
# (force block/unblock), reset_ip, restart.
#
# Can run ON THE ROUTER (curl to 127.0.0.1, the default) or from another
# machine on the LAN (set BASE_URL). Requires LuCI admin credentials via
# environment variables — this file NEVER hardcodes a password:
#
#   WEBGUARD_TEST_LUCI_PASS=<password> sh test-luci-api.sh
#   WEBGUARD_TEST_LUCI_USER   defaults to "root"
#   BASE_URL                  defaults to "http://127.0.0.1"
#
# Usage (run ON the router):
#   scp tests/test-luci-api.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "WEBGUARD_TEST_LUCI_PASS='yourpassword' sh /tmp/test-luci-api.sh"
#
# Usage (run from another machine on the LAN):
#   WEBGUARD_TEST_LUCI_PASS='yourpassword' BASE_URL=http://<router-ip> sh tests/test-luci-api.sh
#
# config_set/domains_set are only exercised (and restored afterward) when
# /etc/webguard/config and /etc/webguard/domains are locally readable — i.e.
# when actually running on the router. Run from a remote machine and those
# two sections are skipped with a note; everything else still runs.
#
# Uses a dedicated test IP (.246 by default) for override/reset_ip. Real
# devices are never touched. Exits 0 if everything passed.

set -u

BASE_URL="${BASE_URL:-http://127.0.0.1}"
LUCI_USER="${WEBGUARD_TEST_LUCI_USER:-root}"
LUCI_PASS="${WEBGUARD_TEST_LUCI_PASS:-}"
TEST_IP="192.168.10.246"
TEST_DOMAIN="facebook.com"

API="${BASE_URL}/cgi-bin/luci/admin/services/webguard"
COOKIE_JAR="/tmp/webguard-luci-test-cookies.$$"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
section() { printf '\n== %s ==\n' "$1"; }

_get() { curl -s -b "$COOKIE_JAR" "${API}/$1"; }
_post() { ep="$1"; shift; curl -s -b "$COOKIE_JAR" "$@" "${API}/${ep}"; }
_post_code() { ep="$1"; shift; curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE_JAR" "$@" "${API}/${ep}"; }

# _json_field <json> <key> — extract a bare (unquoted) value: number or
# true/false. Not for string fields (would include the surrounding quotes).
_json_field() {
    printf '%s' "$1" | sed -n 's/.*"'"$2"'":\([^,}]*\).*/\1/p'
}

# ── Pre-flight ─────────────────────────────────────────────────────────────
section "Pre-flight"

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl not found."; exit 1; }

if [ -z "$LUCI_PASS" ]; then
    echo "ERROR: set WEBGUARD_TEST_LUCI_PASS to the router's LuCI admin password."
    echo "       Never hardcode it in this file — pass it as an env var."
    exit 1
fi

LOCAL_FILES=0
[ -f /etc/webguard/config ] && [ -f /etc/webguard/domains ] && LOCAL_FILES=1
if [ "$LOCAL_FILES" -eq 1 ]; then
    pass "running with local file access — config_set/domains_set will be tested + restored"
else
    echo "  (note: /etc/webguard/config or /etc/webguard/domains not locally readable —"
    echo "   assuming a remote run; config_set/domains_set sections will be skipped)"
fi

login_code=$(curl -s -o /dev/null -w '%{http_code}' -c "$COOKIE_JAR" \
    --data-urlencode "luci_username=${LUCI_USER}" \
    --data-urlencode "luci_password=${LUCI_PASS}" \
    "${BASE_URL}/cgi-bin/luci/")
if [ "$login_code" = "302" ]; then
    pass "logged into LuCI"
else
    fail "logged into LuCI (http $login_code — check WEBGUARD_TEST_LUCI_PASS / BASE_URL)"
    echo "Aborting — remaining tests need an authenticated session."
    rm -f "$COOKIE_JAR"
    exit 1
fi

cleanup() {
    _post "reset_ip" -d "ip=${TEST_IP}" >/dev/null 2>&1
    if [ "$LOCAL_FILES" -eq 1 ]; then
        rm -f "${STATE_DIR:-/tmp/webguard/state}/$(printf '%s' "$TEST_IP" | tr '.' '_')@"* 2>/dev/null
        [ -f /tmp/webguard-luci-test-config.bak ] && {
            cp /tmp/webguard-luci-test-config.bak /etc/webguard/config
            rm -f /tmp/webguard-luci-test-config.bak
            /etc/init.d/webguard restart >/dev/null 2>&1
        }
        [ -f /tmp/webguard-luci-test-domains.bak ] && {
            cp /tmp/webguard-luci-test-domains.bak /etc/webguard/domains
            rm -f /tmp/webguard-luci-test-domains.bak
        }
    fi
    rm -f "$COOKIE_JAR"
}
trap cleanup EXIT INT TERM

# ── 1. status_json ───────────────────────────────────────────────────────────
section "status_json"

body=$(_get "status_json")
echo "$body" | grep -q '"devices"' \
    && pass "response contains 'devices'" \
    || fail "response contains 'devices' (got: $body)"
echo "$body" | grep -q '"allow_minutes"' \
    && pass "response contains current config summary" \
    || fail "response contains current config summary"

# ── 2. config_get / config_set ──────────────────────────────────────────────
section "config_get"

body=$(_get "config_get")
orig_allow=$(_json_field "$body" allow_minutes)
orig_block=$(_json_field "$body" block_hours)
orig_port=$(_json_field "$body" sinkhole_base_port)
if [ -n "$orig_allow" ] && [ -n "$orig_block" ] && [ -n "$orig_port" ]; then
    pass "config_get returns allow_minutes/block_hours/sinkhole_base_port"
else
    fail "config_get returns allow_minutes/block_hours/sinkhole_base_port (got: $body)"
fi

if [ "$LOCAL_FILES" -eq 1 ]; then
    section "config_set"
    cp /etc/webguard/config /tmp/webguard-luci-test-config.bak

    code=$(_post_code "config_set" -d "allow_minutes=99999" -d "block_hours=${orig_block}" -d "sinkhole_base_port=${orig_port}")
    [ "$code" = "400" ] \
        && pass "rejects an out-of-range allow_minutes (400)" \
        || fail "rejects an out-of-range allow_minutes (got http $code)"

    resp=$(_post "config_set" -d "allow_minutes=15" -d "block_hours=${orig_block}" -d "sinkhole_base_port=${orig_port}")
    echo "$resp" | grep -q '"ok":true' \
        && pass "accepts valid config values" \
        || fail "accepts valid config values (got: $resp)"

    i=0
    while [ "$i" -lt 10 ]; do
        grep -q "ALLOW_MINUTES=15" /etc/webguard/config 2>/dev/null && break
        i=$((i + 1)); sleep 1
    done
    grep -q "ALLOW_MINUTES=15" /etc/webguard/config 2>/dev/null \
        && pass "new value actually persisted to /etc/webguard/config" \
        || fail "new value actually persisted to /etc/webguard/config"

    cp /tmp/webguard-luci-test-config.bak /etc/webguard/config
    rm -f /tmp/webguard-luci-test-config.bak
    /etc/init.d/webguard restart >/dev/null 2>&1
    i=0
    while [ "$i" -lt 20 ]; do
        tail -n 1 /var/log/webguard.log 2>/dev/null | grep -q "Monitoring syslog" && break
        i=$((i + 1)); sleep 1
    done
fi

# ── 3. domains_get / domains_set ────────────────────────────────────────────
section "domains_get"

body=$(_get "domains_get")
echo "$body" | grep -q '"content"' \
    && pass "domains_get returns a content field" \
    || fail "domains_get returns a content field"
echo "$body" | grep -q "$TEST_DOMAIN" \
    && pass "content includes an expected tracked domain" \
    || fail "content includes an expected tracked domain"

if [ "$LOCAL_FILES" -eq 1 ]; then
    section "domains_set"
    cp /etc/webguard/domains /tmp/webguard-luci-test-domains.bak

    marker="webguard-luci-selftest-marker-domain.example"
    resp=$(_post "domains_set" --data-urlencode "content=# test
${TEST_DOMAIN}
${marker}
")
    echo "$resp" | grep -q '"ok":true' \
        && pass "domains_set accepts a new list" \
        || fail "domains_set accepts a new list (got: $resp)"

    grep -qx "$marker" /etc/webguard/domains 2>/dev/null \
        && pass "new domain list actually persisted to /etc/webguard/domains" \
        || fail "new domain list actually persisted to /etc/webguard/domains"

    cp /tmp/webguard-luci-test-domains.bak /etc/webguard/domains
    rm -f /tmp/webguard-luci-test-domains.bak
fi

# ── 4. override (force block/unblock) ───────────────────────────────────────
section "override"

resp=$(_post "override" -d "ip=${TEST_IP}" -d "group=${TEST_DOMAIN}" -d "action=block")
echo "$resp" | grep -q '"ok":true' \
    && pass "override block accepted" \
    || fail "override block accepted (got: $resp)"

body=$(_get "status_json")
echo "$body" | grep -q "\"ip\":\"${TEST_IP}\"" \
    && pass "blocked device appears in status_json" \
    || fail "blocked device appears in status_json"

code=$(_post_code "override" -d "ip=999.1.1.1" -d "group=${TEST_DOMAIN}" -d "action=block")
[ "$code" = "400" ] \
    && pass "rejects an invalid IP (400)" \
    || fail "rejects an invalid IP (got http $code)"

code=$(_post_code "override" -d "ip=${TEST_IP};rm -rf /" -d "group=${TEST_DOMAIN}" -d "action=block")
[ "$code" = "400" ] \
    && pass "rejects a shell-metacharacter injection attempt in ip (400)" \
    || fail "rejects a shell-metacharacter injection attempt in ip (got http $code)"

resp=$(_post "override" -d "ip=${TEST_IP}" -d "group=${TEST_DOMAIN}" -d "action=unblock")
echo "$resp" | grep -q '"ok":true' \
    && pass "override unblock accepted" \
    || fail "override unblock accepted (got: $resp)"

# ── 5. reset_ip ──────────────────────────────────────────────────────────────
section "reset_ip"

_post "override" -d "ip=${TEST_IP}" -d "group=${TEST_DOMAIN}" -d "action=block" >/dev/null
resp=$(_post "reset_ip" -d "ip=${TEST_IP}")
echo "$resp" | grep -q '"ok":true' \
    && pass "reset_ip accepted" \
    || fail "reset_ip accepted (got: $resp)"

code=$(_post_code "reset_ip" -d "ip=not-an-ip")
[ "$code" = "400" ] \
    && pass "reset_ip rejects an invalid IP (400)" \
    || fail "reset_ip rejects an invalid IP (got http $code)"

# ── 6. restart ────────────────────────────────────────────────────────────────
section "restart"

resp=$(_post "restart" -d "x=1")
echo "$resp" | grep -q '"ok":true' \
    && pass "restart accepted" \
    || fail "restart accepted (got: $resp)"

i=0
while [ "$i" -lt 20 ]; do
    tail -n 1 /var/log/webguard.log 2>/dev/null | grep -q "Monitoring syslog" && break
    i=$((i + 1)); sleep 1
done
[ "$i" -lt 20 ] \
    && pass "daemon came back up after the restart" \
    || fail "daemon came back up after the restart (didn't see it settle within 20s)"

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
