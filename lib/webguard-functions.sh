# webguard-functions.sh — shared state/sinkhole helpers
# Installed to /usr/lib/webguard/functions.sh
# Sourced by both /usr/sbin/webguard (daemon) and /usr/sbin/webguard-ctl (manual
# overrides from the LuCI UI / CLI) so both agree on state-file format, sinkhole
# port assignment, and iptables rule shape.
#
# Callers must source this AFTER defining nothing — it sets up its own paths,
# loads /etc/webguard/config, and derives ALLOW_SECONDS/BLOCK_SECONDS.

# ── Paths ────────────────────────────────────────────────────────────────────
CONFIG_FILE="/etc/webguard/config"
DOMAINS_FILE="/etc/webguard/domains"
IP_BLOCK_EXCLUDE_FILE="/etc/webguard/ip_block_exclude"
STATE_DIR="/tmp/webguard/state"
SINKHOLE_DIR="/tmp/webguard/sinkhole"
IP_CACHE_DIR="/tmp/webguard/ipcache"
RUN_DIR="/tmp/webguard"
LOG_FILE="/var/log/webguard.log"

# ── Defaults (overridden by /etc/webguard/config) ────────────────────────────
ALLOW_MINUTES=20
BLOCK_HOURS=4
# Per-device sinkholes run on port (SINKHOLE_BASE_PORT + last IP octet).
# e.g. 192.168.10.100 -> port 6100. Ensure this range is free on your router.
SINKHOLE_BASE_PORT=6000
IP_BLOCK_ENABLED=1

[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

ALLOW_SECONDS=$(( ALLOW_MINUTES * 60 ))
BLOCK_SECONDS=$(( BLOCK_HOURS * 3600 ))

mkdir -p "$STATE_DIR" "$SINKHOLE_DIR" "$IP_CACHE_DIR" "$RUN_DIR" "$(dirname "$LOG_FILE")"

# ── Logging ───────────────────────────────────────────────────────────────────
log() {
    printf '%s [%-7s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" | tee -a "$LOG_FILE"
}

# ── State file helpers ────────────────────────────────────────────────────────
# One file per (IP, domain group): /tmp/webguard/state/192_168_10_100@facebook_com
# Fields: IP, GROUP, MAC, STATE, FIRST_SEEN, BLOCK_START

_sf() {
    local safe_ip safe_grp
    safe_ip=$(printf '%s' "$1" | tr '.' '_')
    safe_grp=$(printf '%s' "$2" | tr '.' '_')
    printf '%s/%s@%s' "$STATE_DIR" "$safe_ip" "$safe_grp"
}

sf_get() {
    # sf_get <ip> <group> <field>
    local sf; sf=$(_sf "$1" "$2")
    [ -f "$sf" ] || { printf ''; return; }
    grep "^${3}=" "$sf" | cut -d= -f2-
}

sf_set() {
    # sf_set <ip> <group> <field> <value>
    local sf tmp; sf=$(_sf "$1" "$2"); tmp="${sf}.tmp"
    if [ -f "$sf" ] && grep -q "^${3}=" "$sf"; then
        grep -v "^${3}=" "$sf" > "$tmp"
        printf '%s=%s\n' "$3" "$4" >> "$tmp"
        mv "$tmp" "$sf"
    else
        printf '%s=%s\n' "$3" "$4" >> "$sf"
    fi
}

sf_init() {
    # sf_init <ip> <group> <epoch_now>
    local ip="$1" group="$2" now="$3" mac sf
    sf=$(_sf "$ip" "$group")
    mac=$(awk -v ip="$ip" '$1==ip && $4!="00:00:00:00:00:00" {print $4; exit}' \
        /proc/net/arp 2>/dev/null)
    printf 'IP=%s\nGROUP=%s\nMAC=%s\nSTATE=ALLOWED\nFIRST_SEEN=%s\nBLOCK_START=0\n' \
        "$ip" "$group" "${mac:-unknown}" "$now" > "$sf"
    log INFO "Client $ip — allow window for '$group': ${ALLOW_MINUTES}min"
}

# ── Domain matching ───────────────────────────────────────────────────────────

get_domain_group() {
    # Print the matching root domain pattern from DOMAINS_FILE, or return 1
    local domain="$1" pattern
    while IFS= read -r pattern; do
        case "$pattern" in ''|\#*) continue;; esac
        pattern=$(printf '%s' "$pattern" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$pattern" ] && continue
        case "$domain" in
            "$pattern"|*."$pattern")
                printf '%s' "$pattern"
                return 0
                ;;
        esac
    done < "$DOMAINS_FILE"
    return 1
}

is_ip_block_excluded() {
    # is_ip_block_excluded <domain> — true if this domain must never get the
    # IP-layer block (see IP_BLOCK_EXCLUDE_FILE), only the DNS sinkhole.
    local domain="$1" pattern
    [ -f "$IP_BLOCK_EXCLUDE_FILE" ] || return 1
    while IFS= read -r pattern; do
        case "$pattern" in ''|\#*) continue;; esac
        pattern=$(printf '%s' "$pattern" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$pattern" ] && continue
        case "$domain" in
            "$pattern"|*."$pattern") return 0 ;;
        esac
    done < "$IP_BLOCK_EXCLUDE_FILE"
    return 1
}

# ── Per-IP sinkhole management ────────────────────────────────────────────────
# Each device that has one or more sites blocked gets its own dnsmasq instance
# blocking only those specific sites. Other sites remain accessible.

_sinkhole_port() {
    # Fixed port per IP: SINKHOLE_BASE_PORT + last octet
    local last; last=$(printf '%s' "$1" | awk -F. '{print $4}')
    printf '%d' $(( SINKHOLE_BASE_PORT + last ))
}

_sinkhole_conf() {
    printf '%s/%s.conf' "$SINKHOLE_DIR" "$(printf '%s' "$1" | tr '.' '_')"
}

_sinkhole_pid() {
    printf '%s/%s.pid' "$SINKHOLE_DIR" "$(printf '%s' "$1" | tr '.' '_')"
}

_apply_ip_redirect() {
    local ip="$1" port="$2"
    # Allow redirected DNS to reach the sinkhole through the router's INPUT firewall.
    # Without this, GL.iNet's fw3 INPUT chain drops packets to non-whitelisted ports.
    iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || \
        iptables -I INPUT 1 -p udp --dport "$port" -j ACCEPT
    iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || \
        iptables -I INPUT 1 -p tcp --dport "$port" -j ACCEPT

    # Redirect this client's DNS to the per-IP sinkhole.
    # INSERT at position 1 so these rules fire before dns_dispatcher and zone chains.
    iptables -t nat -C PREROUTING -s "$ip" -p udp --dport 53 \
        -j REDIRECT --to-port "$port" 2>/dev/null || \
    iptables -t nat -I PREROUTING 1 -s "$ip" -p udp --dport 53 \
        -j REDIRECT --to-port "$port"
    iptables -t nat -C PREROUTING -s "$ip" -p tcp --dport 53 \
        -j REDIRECT --to-port "$port" 2>/dev/null || \
    iptables -t nat -I PREROUTING 1 -s "$ip" -p tcp --dport 53 \
        -j REDIRECT --to-port "$port"

    log INFO "iptables: $ip DNS -> :$port (INPUT+PREROUTING rules added)"
}

_remove_ip_redirect() {
    local ip="$1" port="$2"
    iptables -t nat -D PREROUTING -s "$ip" -p udp --dport 53 \
        -j REDIRECT --to-port "$port" 2>/dev/null
    iptables -t nat -D PREROUTING -s "$ip" -p tcp --dport 53 \
        -j REDIRECT --to-port "$port" 2>/dev/null
    iptables -D INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null
    iptables -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null
    log INFO "iptables: $ip DNS rules removed (port $port)"
}

rebuild_ip_sinkhole() {
    # Regenerate and restart the per-IP sinkhole based on current BLOCKED state files.
    # Called whenever any (ip, domain) transitions to/from BLOCKED.
    local ip="$1" port conf pid safe_ip sf state group blocked_count
    port=$(_sinkhole_port "$ip")
    conf=$(_sinkhole_conf "$ip")
    pid=$(_sinkhole_pid "$ip")
    safe_ip=$(printf '%s' "$ip" | tr '.' '_')

    # Count how many domains are currently BLOCKED for this IP
    blocked_count=0
    for sf in "${STATE_DIR}/${safe_ip}@"*; do
        [ -f "$sf" ] || continue
        state=$(grep '^STATE=' "$sf" | cut -d= -f2-)
        [ "$state" = "BLOCKED" ] && blocked_count=$(( blocked_count + 1 ))
    done

    # Stop existing sinkhole for this IP (if any)
    if [ -f "$pid" ] && kill -0 "$(cat "$pid")" 2>/dev/null; then
        kill "$(cat "$pid")" 2>/dev/null
        sleep 1
    fi
    rm -f "$pid"

    if [ "$blocked_count" -gt 0 ]; then
        # Write sinkhole config: block only the BLOCKED domains for this IP
        printf 'port=%d\nno-resolv\nno-hosts\nserver=8.8.8.8\nserver=1.1.1.1\n' \
            "$port" > "$conf"
        for sf in "${STATE_DIR}/${safe_ip}@"*; do
            [ -f "$sf" ] || continue
            state=$(grep '^STATE=' "$sf" | cut -d= -f2-)
            [ "$state" = "BLOCKED" ] || continue
            group=$(grep '^GROUP=' "$sf" | cut -d= -f2-)
            [ -z "$group" ] && continue
            printf 'address=/%s/0.0.0.0\naddress=/%s/::\n' "$group" "$group" >> "$conf"
        done

        log INFO "Starting sinkhole for $ip on :$port (${blocked_count} site(s) blocked)..."
        dnsmasq --conf-file="$conf" --pid-file="$pid" 2>> "$LOG_FILE"
        sleep 1

        if [ -f "$pid" ] && kill -0 "$(cat "$pid")" 2>/dev/null; then
            log INFO "Sinkhole started OK (PID $(cat "$pid"))"
        else
            log ERROR "Sinkhole FAILED to start for $ip :$port — check config: $conf"
            return 1
        fi

        _apply_ip_redirect "$ip" "$port"
    else
        # No sites blocked — remove redirect so normal DNS is used
        _remove_ip_redirect "$ip" "$port"
        rm -f "$conf"
        log INFO "All sites unblocked for $ip — DNS redirect removed"
    fi
}

# ── Per-device IP-layer blocking ──────────────────────────────────────────────
# Supplements the DNS sinkhole: a device that already cached a BLOCKED
# domain's DNS answer, or resolves it via DNS-over-HTTPS (bypassing the
# router entirely), would otherwise keep reaching the site. Here we also
# block the domain's actually-observed IPs at the firewall, per device, for
# domains not listed in IP_BLOCK_EXCLUDE_FILE (e.g. youtube.com — Google
# shares front-end IPs across unrelated services, so IP-blocking it risks
# collateral damage to Search/Gmail/etc).

_domain_ip_cache_file() {
    printf '%s/%s' "$IP_CACHE_DIR" "$(printf '%s' "$1" | tr '.' '_')"
}

refresh_domain_ips() {
    # refresh_domain_ips <domain> — resolve via the router's own resolver
    # (same upstream every client's DNS effectively goes through) and merge
    # any newly-seen IPs into that domain's rolling cache. Never removes old
    # entries: CDN edges rotate, and a device may still hold a connection
    # open to an IP that no longer shows up in a fresh lookup.
    local domain="$1" cache tmp new_ips
    cache=$(_domain_ip_cache_file "$domain")
    new_ips=$(nslookup "$domain" 127.0.0.1 2>/dev/null | \
        grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | grep -v '^127\.0\.0\.1$')
    [ -z "$new_ips" ] && return 1
    tmp="${cache}.tmp"
    { [ -f "$cache" ] && cat "$cache"; printf '%s\n' "$new_ips"; } | \
        awk '!seen[$0]++' > "$tmp"
    mv "$tmp" "$cache"
}

_apply_domain_ip_block() {
    # _apply_domain_ip_block <ip> <domain> — block this device's traffic to
    # every IP currently cached for this domain. Idempotent (safe to re-run).
    local ip="$1" domain="$2" cache bip
    [ "$IP_BLOCK_ENABLED" = "1" ] || return 0
    is_ip_block_excluded "$domain" && return 0
    refresh_domain_ips "$domain"
    cache=$(_domain_ip_cache_file "$domain")
    [ -f "$cache" ] || return 0
    while IFS= read -r bip; do
        [ -z "$bip" ] && continue
        iptables -C FORWARD -s "$ip" -d "$bip" -p tcp --dport 443 -j REJECT 2>/dev/null || \
            iptables -I FORWARD 1 -s "$ip" -d "$bip" -p tcp --dport 443 -j REJECT
        iptables -C FORWARD -s "$ip" -d "$bip" -p tcp --dport 80 -j REJECT 2>/dev/null || \
            iptables -I FORWARD 1 -s "$ip" -d "$bip" -p tcp --dport 80 -j REJECT
        iptables -C FORWARD -s "$ip" -d "$bip" -p udp --dport 443 -j REJECT 2>/dev/null || \
            iptables -I FORWARD 1 -s "$ip" -d "$bip" -p udp --dport 443 -j REJECT
    done < "$cache"
    log INFO "IP-block: $ip -> '$domain' enforced at firewall ($(wc -l < "$cache" 2>/dev/null || echo '?') known IP(s))"
}

_remove_domain_ip_block() {
    # _remove_domain_ip_block <ip> <domain> — undo _apply_domain_ip_block.
    # Iterates the same cache file, so it cleans up everything that was ever
    # applied for this (ip, domain) pair (the cache only grows).
    local ip="$1" domain="$2" cache bip
    cache=$(_domain_ip_cache_file "$domain")
    [ -f "$cache" ] || return 0
    while IFS= read -r bip; do
        [ -z "$bip" ] && continue
        iptables -D FORWARD -s "$ip" -d "$bip" -p tcp --dport 443 -j REJECT 2>/dev/null
        iptables -D FORWARD -s "$ip" -d "$bip" -p tcp --dport 80 -j REJECT 2>/dev/null
        iptables -D FORWARD -s "$ip" -d "$bip" -p udp --dport 443 -j REJECT 2>/dev/null
    done < "$cache"
}

rebuild_ip_block() {
    # rebuild_ip_block <ip> — reconcile IP-layer block rules with this
    # device's current state files: enforced for BLOCKED domains, removed
    # for everything else. Call alongside rebuild_ip_sinkhole (see
    # rebuild_device_blocking) whenever a device's state changes.
    local ip="$1" safe_ip sf state group
    safe_ip=$(printf '%s' "$ip" | tr '.' '_')
    for sf in "${STATE_DIR}/${safe_ip}@"*; do
        [ -f "$sf" ] || continue
        state=$(grep '^STATE=' "$sf" | cut -d= -f2-)
        group=$(grep '^GROUP=' "$sf" | cut -d= -f2-)
        [ -z "$group" ] && continue
        if [ "$state" = "BLOCKED" ]; then
            _apply_domain_ip_block "$ip" "$group"
        else
            _remove_domain_ip_block "$ip" "$group"
        fi
    done
}

rebuild_device_blocking() {
    # rebuild_device_blocking <ip> — the single entry point callers should
    # use: reconciles both the DNS sinkhole and the IP-layer block for a
    # device from its current state files.
    local ip="$1"
    rebuild_ip_sinkhole "$ip"
    rebuild_ip_block "$ip"
}
