# WebGuard

Time-based, per-device, per-site social media blocker for OpenWrt / GL.iNet
routers. Runs entirely on the router — no cloud service, no app, no
per-device software required.

## How it works

WebGuard watches DNS queries on the router. When a device looks up a
tracked site (e.g. `youtube.com`), that device gets an **allow window**
(default 20 minutes) to use the site. Once the window expires, WebGuard
blocks *just that site* for *just that device* for a **cooldown period**
(default 4 hours), then automatically resets back to allowed.

- Per-device, per-site — blocking YouTube on one phone doesn't touch
  Instagram, or touch any other device on the network.
- No client software — enforced entirely via DNS (plus an optional IP-layer
  backstop, see below) on the router.
- Doesn't break custom DNS setups (e.g. a device pointed at `8.8.8.8`) —
  traffic is redirected, not dropped.

### Beyond DNS: IP-layer blocking

DNS-based blocking alone has a known gap: a device that already cached a
site's DNS answer, or that resolves it via DNS-over-HTTPS (the default
"Secure DNS" setting in most modern browsers, which bypasses the router's
DNS entirely), can keep reaching a "blocked" site.

To close that gap, once a site goes into its cooldown period WebGuard also
blocks that device's traffic to the site's actually-observed IP addresses at
the firewall — not just its DNS. This is applied per domain and is
**off by default for YouTube** (`youtube.com`/`youtu.be`): Google fronts
YouTube, Search, Gmail, and Drive behind shared edge IPs, so IP-blocking a
YouTube IP risks incidentally affecting other Google services on the same
device. Meta, Twitter/X, TikTok, and the other tracked sites don't share
infrastructure this way, so they get the extra layer by default. You can
adjust which domains are exempt, or turn IP-layer blocking off entirely —
see Configuration below.

## Requirements

- An OpenWrt-based router (tested on a GL.iNet GL-SFT1200 running OpenWrt
  18.06 / LEDE, MIPS) with `dnsmasq`, `iptables`, and `uci`.
- Root/SSH access to the router.
- Optional: LuCI (`luci-mod-admin-full`) installed, for the web dashboard.
  Everything else works from the CLI without it.

## Installation

```bash
# From a machine that can reach the router:
scp -r webguard/ root@<router-ip>:/tmp/webguard-src
ssh root@<router-ip> "cd /tmp/webguard-src && sh install.sh"
```

`install.sh` installs the daemon, CLI tools, and (if LuCI is present) the
web UI, preserves any existing `/etc/webguard/config` or `/etc/webguard/domains`,
enables the daemon on boot, and starts it.

## Usage

**Web UI** (if LuCI is installed): `Services → WebGuard` in the router's
LuCI admin panel (`http://<router-ip>/cgi-bin/luci/admin/services/webguard`).
Live per-device status, force block/unblock, timing config, and the tracked
domains list, all from the browser.

**CLI**, from an SSH session on the router:

```bash
webguard-status                     # snapshot of every tracked device/site
webguard-status --watch             # live view, refreshes every 5s

webguard-ctl block <ip> <domain>    # force-block one site for one device now
webguard-ctl unblock <ip> <domain>  # force-unblock one site for one device
webguard-ctl reset <ip>             # reset ALL sites to IDLE for one device

/etc/init.d/webguard restart        # restart the daemon
logread | grep -i webguard          # daemon log via syslog
tail -f /var/log/webguard.log       # daemon log file
```

## Configuration

**`/etc/webguard/config`** — timing settings. Editable via the web UI, or
directly (requires `/etc/init.d/webguard restart` to take effect):

```sh
ALLOW_MINUTES=20      # how long a site is allowed before blocking
BLOCK_HOURS=4         # how long a site stays blocked before resetting
SINKHOLE_BASE_PORT=6000   # base port for per-device DNS sinkholes
IP_BLOCK_ENABLED=1    # set to 0 to disable IP-layer blocking (DNS-only)
```

**`/etc/webguard/domains`** — one tracked domain per line; subdomains are
matched automatically. Editable via the web UI, or directly — picked up
live, no restart needed:

```
facebook.com
youtube.com
tiktok.com
...
```

**`/etc/webguard/ip_block_exclude`** — domains that get DNS blocking as
normal but never the IP-layer block (same one-per-line format as
`domains`). Defaults to `youtube.com` and `youtu.be`. Add a domain here if
you'd rather it stay DNS-only — e.g. anything else that shares infrastructure
with services you don't want touched:

```
youtube.com
youtu.be
```

## Testing

`tests/` has an automated suite that runs on the router — five files, each
covering a different piece of the utility, plus a runner that executes all
of them and prints an aggregate result:

| File | Covers |
|------|--------|
| `selftest.sh` | Manual overrides (`webguard-ctl` block/unblock), IP-layer blocking + YouTube exclusion + the `IP_BLOCK_ENABLED` kill switch, surviving a daemon restart, input validation |
| `test-dns-detection.sh` | The real DNS-query auto-detection pipeline (not just manual overrides): untracked domains ignored, subdomain matching, per-device and per-site isolation |
| `test-timers.sh` | The daemon's automatic 30s timer engine — real ALLOWED→BLOCKED and BLOCKED→IDLE transitions with no manual trigger |
| `test-webguard-status.sh` | The `webguard-status` CLI's output formatting |
| `test-luci-api.sh` | The LuCI web UI's full HTTP API — login, status, config, domains, override, reset, restart, including validation and injection resistance |

All of them use dedicated test IPs (a different one or two per file, in the
`.246`–`.254` range by default — edit the top of a script if any of those
collide with a real device on your LAN) and clean up fully after
themselves; your real devices are never touched.

Run everything:

```bash
scp -r tests root@<router-ip>:/tmp/webguard-tests
ssh root@<router-ip> "cd /tmp/webguard-tests && sh run-all.sh"
```

The LuCI API suite needs admin credentials, passed as an environment
variable — **never hardcode a password in any of these files**:

```bash
ssh root@<router-ip> "cd /tmp/webguard-tests && WEBGUARD_TEST_LUCI_PASS='yourpassword' sh run-all.sh"
```

Without that variable set, `run-all.sh` skips the LuCI suite and runs
everything else. Any test file can also be run standalone (`scp` it up and
`sh` it directly) instead of through the runner. Expect the full run to take
a few minutes — `test-timers.sh` alone takes ~60-90s since it waits on the
daemon's real timer engine rather than faking it. Run the suite after
installing or after any change to the daemon, `lib/`, `webguard-ctl`, or the
LuCI controller. Each file prints `[PASS]`/`[FAIL]` per check and exits
non-zero if anything failed.

## Uninstalling

There's no uninstall script yet; to remove WebGuard manually:

```bash
/etc/init.d/webguard stop
/etc/init.d/webguard disable
rm -f /usr/sbin/webguard /usr/sbin/webguard-ctl /usr/bin/webguard-status
rm -f /etc/init.d/webguard
rm -rf /usr/lib/webguard /etc/webguard /tmp/webguard   # includes ip_block_exclude, ipcache/
rm -f /usr/lib/lua/luci/controller/webguard.lua
rm -rf /usr/lib/lua/luci/view/webguard
rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache
```

## Project layout & architecture

See [CLAUDE.md](./CLAUDE.md) for the full file layout, router-side install
paths, DNS blocking pipeline, and implementation notes.

## License

MIT — see [LICENSE](./LICENSE).
