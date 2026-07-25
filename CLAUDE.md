# WebGuard — GL.iNet Router Extension

Time-based, per-device, per-site social media blocker for GL.iNet/OpenWrt routers.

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
- **SSH**: `root@192.168.10.1`, password: `Shaeed@12`
- **SSH key type**: legacy `ssh-rsa` (requires `-o HostKeyAlgorithms=+ssh-rsa`)

## Project Structure

```
webguard/
├── CLAUDE.md                  — this file
├── install.sh                 — installer (run on router after SCP)
├── daemon/
│   └── webguard               — main daemon (/usr/sbin/webguard on router)
├── init.d/
│   └── webguard               — OpenWrt procd init script (/etc/init.d/webguard)
├── tools/
│   └── webguard-status        — CLI status viewer (/usr/bin/webguard-status)
└── config/
    ├── config                 — timing config (/etc/webguard/config)
    └── domains                — tracked domain list (/etc/webguard/domains)
```

## Router-Side File Layout

| Path | Purpose |
|------|---------|
| `/usr/sbin/webguard` | Main daemon |
| `/etc/init.d/webguard` | Init script (auto-start on boot) |
| `/usr/bin/webguard-status` | Status tool |
| `/etc/webguard/config` | Timing settings |
| `/etc/webguard/domains` | Tracked domains list |
| `/tmp/webguard/state/` | Per-device per-site state files |
| `/tmp/webguard/sinkhole/` | Per-device sinkhole dnsmasq configs + PIDs |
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

### Key Implementation Notes

- **UCI for dnsmasq logging**: GL.iNet generates dnsmasq config at `/var/etc/dnsmasq.conf.*` from UCI. Writing to `/etc/dnsmasq.d/` is **ignored**. Always use `uci set dhcp.@dnsmasq[0].logqueries=1` + `uci commit dhcp` + `/etc/init.d/dnsmasq restart`.
- **INPUT chain is critical**: GL.iNet's `fw3` INPUT chain drops packets to unknown ports. Must add `iptables -I INPUT 1 -p udp --dport <port> -j ACCEPT` for each sinkhole port.
- **REDIRECT vs DROP for bypass prevention**: Use `iptables -t nat -A PREROUTING ... -j REDIRECT --to-port 53` instead of `FORWARD DROP`. DROP breaks internet for devices using custom DNS (e.g. 8.8.8.8).
- **FORWARD DROP was a bug**: Earlier version used `FORWARD DROP` for external DNS which killed internet on the dev laptop (which had a custom DNS configured).
- **Sinkhole port assignment**: `port = 6000 + last_octet`. Safe range for a /24 network (6001–6254). No conflict with standard services.
- **ssh-rsa legacy**: Router uses old Dropbear SSH. Need `-o HostKeyAlgorithms=+ssh-rsa`. Paramiko 3.x dropped ssh-rsa; use `paramiko<3.0` for scripted connections.
- **busybox limitations**: No `install` command (use `cp` + `chmod`). No `sed -i` (use temp file). `local` works in functions. `mkfifo` + `tail -F` used for log following.
- **dns_dispatcher chain**: GL.iNet-specific chain at positions 5–10 in PREROUTING. Handles encrypted DNS routing. Our per-device rules at position 1 fire before it.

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
tail -f /var/log/webguard.log
logread | grep -i webguard
/etc/init.d/webguard restart
iptables -t nat -L PREROUTING -n   # verify redirect rules
iptables -L INPUT -n | grep 6      # verify sinkhole INPUT rules
ls /tmp/webguard/state/            # state files
ls /tmp/webguard/sinkhole/         # active sinkholes
```

## Configuration

Edit on router, then restart:

**`/etc/webguard/config`**
```sh
ALLOW_MINUTES=20     # how long to allow before blocking
BLOCK_HOURS=4        # how long to block before resetting
SINKHOLE_BASE_PORT=6000
```

**`/etc/webguard/domains`** — one domain per line, subdomains matched automatically.
