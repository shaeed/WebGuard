# WebGuard — GL.iNet Router Extension

Time-based, per-device, per-site social media blocker for GL.iNet/OpenWrt routers.

> This file is dev/agent-facing (router credentials, implementation gotchas,
> deployment scratch notes). For the user-facing overview, install steps, and
> CLI/UI usage, see [README.md](./README.md).

## What It Does

- Monitors DNS queries on the router
- Allows access to configured social media sites for a set time window (default 20 min)
- After the window expires, blocks that specific site for that specific device for a cooldown period (default 4 hours)
- Each site has an independent timer per device — blocking YouTube doesn't affect Instagram for the same device
- After the cooldown, the cycle resets automatically

## Router Details

- **Model**: GL-SFT1200 (GL.iNet Slate)
- **OS**: OpenWrt LEDE, kernel 4.14.90, MIPS architecture
- **IP**: 192.168.10.1

## Project Structure

```
webguard/
├── README.md                  — user-facing overview, install & usage
├── CLAUDE.md                  — this file
├── install.sh                 — installer (run on router after SCP)
├── daemon/
│   └── webguard               — main daemon (/usr/sbin/webguard on router)
├── lib/
│   └── webguard-functions.sh  — shared state/sinkhole helpers (/usr/lib/webguard/functions.sh)
│                                 sourced by both the daemon and webguard-ctl
├── init.d/
│   └── webguard               — OpenWrt procd init script (/etc/init.d/webguard)
├── tools/
│   ├── webguard-status        — CLI status viewer (/usr/bin/webguard-status)
│   └── webguard-ctl           — CLI/LuCI backend for manual overrides (/usr/sbin/webguard-ctl)
├── luci/                      — LuCI web UI (installed only if LuCI is present)
│   ├── controller/
│   │   └── webguard.lua       — menu entry + JSON API (/usr/lib/lua/luci/controller/webguard.lua)
│   └── view/webguard/
│       └── status.htm         — dashboard page (/usr/lib/lua/luci/view/webguard/status.htm)
├── config/
│   ├── config                 — timing config (/etc/webguard/config)
│   ├── domains                — tracked domain list (/etc/webguard/domains)
│   └── ip_block_exclude       — domains exempt from IP-layer blocking (/etc/webguard/ip_block_exclude)
└── tests/                      — router-side test suite (not installed; scp + run manually)
    ├── run-all.sh              — runs every file below in sequence, aggregate summary
    ├── selftest.sh             — webguard-ctl overrides + IP-layer blocking + kill switch
    ├── test-dns-detection.sh   — real on_query()/get_domain_group() pipeline (injected syslog lines)
    ├── test-timers.sh          — automatic check_timers() engine (real 30s transitions)
    ├── test-webguard-status.sh — webguard-status CLI output
    └── test-luci-api.sh        — LuCI HTTP API (needs WEBGUARD_TEST_LUCI_PASS env var)
```

## Web UI

A LuCI app under **Services → WebGuard**
(`http://192.168.10.1/cgi-bin/luci/admin/services/webguard`), auth'd by the
router's existing LuCI admin login. Separate from GL.iNet's own admin UI
(`/www` — a Vue app with its own build pipeline) so it isn't at risk of being
overwritten by a GL.iNet firmware/UI update.

- **Status tab**: live per-device × per-site table (state, remaining time),
  polls `status_json` every 5s, ticks countdowns client-side between polls.
  Per-site "Block now" / "Unblock" and per-device "Reset device" buttons.
- **Timing**: edits `/etc/webguard/config` (`ALLOW_MINUTES`, `BLOCK_HOURS`,
  `SINKHOLE_BASE_PORT`); saving restarts the daemon since those values are only
  sourced at daemon startup.
- **Tracked Domains**: raw editor over `/etc/webguard/domains`; no restart
  needed since the daemon reads that file live on every query.

The controller only reads/writes files and shells out to `webguard-ctl` for
anything that touches a live sinkhole — it does not duplicate iptables/dnsmasq
logic itself.

If LuCI isn't installed on the router, `install.sh` skips this section and
everything else (daemon, `webguard-status`, `webguard-ctl`) still installs and
works from the CLI.

## Router-Side File Layout

| Path | Purpose |
|------|---------|
| `/usr/sbin/webguard` | Main daemon |
| `/usr/lib/webguard/functions.sh` | Shared state/sinkhole helpers (sourced by daemon + webguard-ctl) |
| `/usr/sbin/webguard-ctl` | Manual override CLI (block/unblock/reset/rebuild), also used by the LuCI backend |
| `/etc/init.d/webguard` | Init script (auto-start on boot) |
| `/usr/bin/webguard-status` | Status tool |
| `/usr/lib/lua/luci/controller/webguard.lua` | LuCI menu entry + JSON API |
| `/usr/lib/lua/luci/view/webguard/status.htm` | LuCI dashboard page |
| `/etc/webguard/config` | Timing settings |
| `/etc/webguard/domains` | Tracked domains list |
| `/etc/webguard/ip_block_exclude` | Domains exempt from IP-layer blocking (default: youtube.com, youtu.be) |
| `/tmp/webguard/state/` | Per-device per-site state files |
| `/tmp/webguard/sinkhole/` | Per-device sinkhole dnsmasq configs + PIDs |
| `/tmp/webguard/ipcache/` | Per-domain rolling cache of observed IPs, used for IP-layer blocking |
| `/var/log/webguard.log` | Daemon log |

## Architecture

### State Machine (per device IP × per domain group)

```
IDLE → (first DNS query for tracked domain) → ALLOWED (20-min timer)
ALLOWED → (timer expires) → BLOCKED (per-device sinkhole applied)
BLOCKED → (4-hour cooldown expires) → IDLE (sinkhole removed, reset)
```

State files are named: `/tmp/webguard/state/<safe_ip>@<safe_domain>`
Example: `192_168_10_100@facebook_com`

### DNS Blocking Pipeline

1. **dnsmasq query logging** — enabled via UCI (`dhcp.@dnsmasq[0].logqueries=1`)
2. **logread -f** — daemon watches syslog for `query[A]` lines
3. **Per-device sinkhole** — when a device has ≥1 site blocked, a dedicated dnsmasq instance starts on port `6000 + last_IP_octet` (e.g. `.144` → port `6144`)
4. **iptables PREROUTING REDIRECT** — client's port-53 traffic redirected to their sinkhole port (INSERTED at position 1, before `dns_dispatcher` and fw3 chains)
5. **iptables INPUT ACCEPT** — explicitly allows traffic to sinkhole ports (critical — fw3 blocks non-whitelisted ports by default)
6. **Catch-all redirect** — all external DNS (e.g. 8.8.8.8) redirected to router port 53 (APPENDED, so per-device rules fire first)

### IP-Layer Blocking (supplements the DNS sinkhole)

**Why it exists**: DNS-based blocking only stops *new* resolutions. A device
that already cached a domain's DNS answer, has a live/pooled connection open,
or uses DNS-over-HTTPS (bypassing the router's DNS entirely — increasingly
the default in Chrome/Edge/Firefox) keeps reaching a "blocked" site until
that cache/connection naturally expires — observed directly during testing
(a browser stayed reachable across multiple block cycles after resolving
once via what was likely DoH).

**How it works**: when a domain goes `BLOCKED` for a device, in addition to
the sinkhole, WebGuard also blocks that device's traffic to the domain's
actually-observed IPs at the firewall (`iptables FORWARD ... REJECT`,
scoped to that one device's source IP so it never affects other devices):

1. `refresh_domain_ips()` resolves the domain via the router's own resolver
   (`nslookup <domain> 127.0.0.1`) and merges any new IPs into a rolling,
   never-pruned per-domain cache at `/tmp/webguard/ipcache/<safe_domain>`
   (CDN edges rotate; old IPs are kept since a device may still hold a
   connection open to one no longer returned by a fresh lookup).
2. `_apply_domain_ip_block()` / `_remove_domain_ip_block()` add/remove
   `iptables -I FORWARD 1 -s <device_ip> -d <cached_ip> -p {tcp --dport
   443,tcp --dport 80,udp --dport 443} -j REJECT` for every IP in that
   domain's cache. Idempotent (`-C` check first), and inserted at position 1
   for the same reason as everywhere else in this codebase — GL.iNet's fw3
   FORWARD rules would otherwise ACCEPT the packet first.
3. `rebuild_ip_block()` reconciles all of a device's IP-block rules against
   its current state files (enforced for `BLOCKED` domains, removed
   otherwise); `rebuild_device_blocking()` is the single entry point every
   caller (daemon, `webguard-ctl`) uses — it calls both `rebuild_ip_sinkhole`
   and `rebuild_ip_block` together, so nothing needed to change at the call
   sites beyond swapping the function name.

**Exclusions** (`/etc/webguard/ip_block_exclude`, one domain per line, same
matching semantics as `domains`): a domain listed here still gets the normal
DNS sinkhole, just never the IP-layer block. **YouTube/`youtu.be` are
excluded by default** — Google fronts YouTube, Search, Gmail, Drive etc.
behind shared edge IPs (GFE) and browsers do TLS-cert-based connection
coalescing across Google properties, so IP-blocking a YouTube IP risks
collateral-blocking unrelated Google services on the same device. Meta,
Twitter/X, TikTok, etc. don't share infrastructure this way, which is why
they're not excluded. Global kill switch: `IP_BLOCK_ENABLED=0` in
`/etc/webguard/config` disables IP-layer blocking entirely, sinkhole-only.

**Known residual gap**: IP-blocking only covers IPs this router has actually
observed (via its own periodic `nslookup`, called every time a domain
transitions to `BLOCKED`). A domain's very first-ever resolution for a brand
new device/site pair, or a CDN edge IP that never got looked up, won't be in
the cache yet — the DNS sinkhole is still the first line of defense; IP
blocking narrows the caching/DoH bypass window, it doesn't eliminate it.

### Key Implementation Notes

- **UCI for dnsmasq logging**: GL.iNet generates dnsmasq config at `/var/etc/dnsmasq.conf.*` from UCI. Writing to `/etc/dnsmasq.d/` is **ignored**. Always use `uci set dhcp.@dnsmasq[0].logqueries=1` + `uci commit dhcp` + `/etc/init.d/dnsmasq restart`.
- **INPUT chain is critical**: GL.iNet's `fw3` INPUT chain drops packets to unknown ports. Must add `iptables -I INPUT 1 -p udp --dport <port> -j ACCEPT` for each sinkhole port.
- **REDIRECT vs DROP for bypass prevention**: Use `iptables -t nat -A PREROUTING ... -j REDIRECT --to-port 53` instead of `FORWARD DROP`. DROP breaks internet for devices using custom DNS (e.g. 8.8.8.8).
- **FORWARD DROP was a bug**: Earlier version used `FORWARD DROP` for external DNS which killed internet on the dev laptop (which had a custom DNS configured).
- **Sinkhole port assignment**: `port = SINKHOLE_BASE_PORT + last_octet` (default base `6000`). Safe range for a /24 network (`base+1`–`base+254`). No conflict with standard services.
- **ssh-rsa legacy**: Router uses old Dropbear SSH. Need `-o HostKeyAlgorithms=+ssh-rsa`. Paramiko 3.x dropped ssh-rsa; use `paramiko<3.0` for scripted connections.
- **busybox limitations**: No `install` command (use `cp` + `chmod`). No `sed -i` (use temp file). `local` works in functions. `mkfifo` + `tail -F` used for log following.
- **dns_dispatcher chain**: GL.iNet-specific chain at positions 5–10 in PREROUTING. Handles encrypted DNS routing. Our per-device rules at position 1 fire before it.
- **LuCI `index()` must not close over any local upvalue** (confirmed on this router's LuCI — `luci-base` git-18.228, classic Lua/CBI LuCI, not JS-LuCI): the dispatcher extracts every controller's `index()` function and bytecode-dumps it (`string.dump`, via `luci.util.get_bytecode`) to `/tmp/luci-indexcache` for fast reload. `string.dump` preserves bytecode but **silently drops upvalue values** — a reloaded `index()` sees any captured local (a `require`'d module, a `local CONFIG_FILE = ...`, anything) as `nil`. Symptom: the page works on the very first request after a cache clear, then 500s on every request after with `attempt to index upvalue 'X' (a nil value)`. Fix: `index()` may only reference literals and **bare globals** (e.g. `nixio.fs.access(...)`, not a `local fs = require(...)` upvalue) — global lookups go through the function's environment, not upvalues, so they survive the dump/reload cycle. Action handlers (`call("action_x")` targets) are NOT affected — they're resolved via a fresh `require(modname)` at real dispatch time, so `local` upvalues are fine there. See `luci/controller/webguard.lua`'s `index()` for the working pattern, and its comment for the full explanation.
- **Redeploying LuCI changes needs a full cache clear**, not just copying the new file: `rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache` (both — `install.sh` does this automatically).

## Deployment

```python
# Python deploy script at:
# C:/Users/shaeed/AppData/Local/Temp/claude/.../scratchpad/deploy.py
# Uses paramiko<3.0 + scp library (both installed)
```

```bash
# Manual deploy:
# 1. SCP files to router
scp -r -o HostKeyAlgorithms=+ssh-rsa webguard/ root@192.168.10.1:/tmp/webguard-src

# 2. SSH and install
ssh -o HostKeyAlgorithms=+ssh-rsa root@192.168.10.1 "cd /tmp/webguard-src && sh install.sh"
```

## Useful Router Commands

```bash
webguard-status              # snapshot of all tracked devices/sites
webguard-status --watch      # live view, refreshes every 5s
webguard-ctl block <ip> <domain>    # force-block one site for one device now
webguard-ctl unblock <ip> <domain>  # force-unblock one site for one device
webguard-ctl reset <ip>             # reset ALL sites to IDLE for one device
tail -f /var/log/webguard.log
logread | grep -i webguard
/etc/init.d/webguard restart
iptables -t nat -L PREROUTING -n   # verify redirect rules
iptables -L INPUT -n | grep 6      # verify sinkhole INPUT rules
iptables -L FORWARD -n             # verify IP-layer block rules
ls /tmp/webguard/state/            # state files
ls /tmp/webguard/sinkhole/         # active sinkholes
ls /tmp/webguard/ipcache/          # per-domain observed-IP caches
cat /tmp/webguard/ipcache/facebook_com   # IPs currently blocked when facebook.com is BLOCKED
```

## Configuration

Via the [web UI](#web-ui) (Services → WebGuard), or on the router directly:

**`/etc/webguard/config`** — requires `/etc/init.d/webguard restart` to take effect
(values are only sourced once at daemon startup; daemon `setup()` reapplies any
already-BLOCKED device's sinkhole on restart, so an in-progress block isn't lost):
```sh
ALLOW_MINUTES=20     # how long to allow before blocking
BLOCK_HOURS=4        # how long to block before resetting
SINKHOLE_BASE_PORT=6000
IP_BLOCK_ENABLED=1   # 0 disables IP-layer blocking (DNS sinkhole only)
```

**`/etc/webguard/domains`** — one domain per line, subdomains matched automatically.
Read live on every query — no restart needed.

**`/etc/webguard/ip_block_exclude`** — domains that should never get the
IP-layer block (see [IP-Layer Blocking](#ip-layer-blocking-supplements-the-dns-sinkhole)
above). Same format as `domains`. Read live — no restart needed. Defaults to
`youtube.com` + `youtu.be`.

## Verification Status

`tests/` (see Project Structure above) automates every check in this
section and more — run `sh run-all.sh` (with `WEBGUARD_TEST_LUCI_PASS` set,
to include the LuCI suite) after any change to the daemon, `lib/`,
`webguard-ctl`, or the LuCI controller, rather than re-deriving these checks
manually. All 5 suites / 71 checks confirmed passing on the live router as
of 2026-07-26; each cleans up fully after itself (verified: config restored,
domains restored, no leftover state files or iptables rules, real devices
never touched). Notably `test-dns-detection.sh` and `test-timers.sh` drive
the daemon's *real* `logread -f`-watching and `check_timers()` code paths
(via injected syslog lines shaped exactly like dnsmasq's own query log
lines, and backdated state-file timestamps) rather than only testing
through `webguard-ctl`'s manual-override path — the two are genuinely
different code paths in `daemon/webguard` and both needed direct coverage.

Full stack (daemon, `webguard-ctl`, LuCI controller/view) installed and tested
end-to-end against the live router on 2026-07-25: LuCI page load + auth,
`status_json`/`config_get`/`domains_get` reads, force block/unblock (verified
actual iptables + sinkhole dnsmasq state, not just the HTTP response), the
daemon-restart-while-blocked sinkhole-reapply fix, `config_set` validation
(valid + invalid input), `domains_set`, and shell-injection resistance on the
override endpoint. See conversation history for the LuCI `index()` upvalue bug
found and fixed during this pass (documented above).

**IP-layer blocking verified end-to-end on 2026-07-26**: confirmed the
router's actual `nslookup <domain> 127.0.0.1` output format matches the
parser (`Server:`/`Address:` header lines correctly filtered by excluding
`127.0.0.1` rather than by position — robust to the `Address 1:`-style
numbering busybox uses). Verified: `ipcache/` populated with the real
resolved IP on block, `iptables FORWARD` REJECT rules added for exactly that
IP (tcp 443, tcp 80, udp 443) scoped to the one device, removed cleanly on
unblock/reset; `youtube.com` blocked alongside `facebook.com` for the same
device produced a sinkhole entry for both but an IP-block rule for only
`facebook.com` — exclusion confirmed working, not just DNS-sinkhole scoped;
`IP_BLOCK_ENABLED=0` fully suppresses IP-block rules (sinkhole still applies)
and re-enabling immediately resumes normal behavior on the next block.

**Found during this pass**: `webguard-ctl` and the daemon's own
teardown/setup (triggered by `/etc/init.d/webguard restart`, e.g. from the
LuCI config-save action) aren't mutually exclusive — `/etc/init.d/webguard
restart` returns as soon as it's told procd to restart, well before
teardown/setup actually finish, so a `webguard-ctl` command fired immediately
after can race the daemon's own sinkhole start/stop for the same device
(observed as a transient "Sinkhole FAILED to start" log line). The daemon's
own restart-time reapply loop (see the startup-reapply fix above)
self-corrects moments later since it reconciles from state files regardless
of what caused the failure, so this has been benign in practice, but don't
assume a restart has finished just because the `restart` command returned —
poll the log for `Monitoring syslog for DNS queries` (as `install.sh` and the
LuCI controller's background restart both implicitly rely on) before treating
the daemon as settled. Not fixed with locking — out of scope for this pass.
