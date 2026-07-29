-- luci/controller/webguard.lua
-- Installed to /usr/lib/lua/luci/controller/webguard.lua
--
-- Menu entry + JSON API backing the WebGuard dashboard. Reads/writes the same
-- files the daemon (daemon/webguard) uses, and shells out to webguard-ctl for
-- anything that needs to touch a live sinkhole (block/unblock/reset) so this
-- controller never duplicates iptables/dnsmasq logic.

module("luci.controller.webguard", package.seeall)

local fs = require("nixio").fs

local CONFIG_FILE  = "/etc/webguard/config"
local DOMAINS_FILE = "/etc/webguard/domains"
local STATE_DIR    = "/tmp/webguard/state"
local LEASES_FILE  = "/tmp/dhcp.leases"
local CTL          = "/usr/sbin/webguard-ctl"

function index()
    -- IMPORTANT: index() must not reference any local upvalue (fs, CONFIG_FILE,
    -- etc). LuCI's dispatcher caches index() functions to /tmp/luci-indexcache
    -- via string.dump(), which preserves bytecode but silently drops upvalue
    -- VALUES — a reloaded index() sees any captured local as nil. Globals
    -- (looked up through the function's environment, not upvalues) survive
    -- the dump/reload cycle fine, so use the bare `nixio` global here instead
    -- of the module-scope `fs`/`CONFIG_FILE` locals used everywhere else.
    if not nixio.fs.access("/etc/webguard/config") then
        return
    end
    entry({"admin", "services", "webguard"}, template("webguard/status"), _("WebGuard"), 60)
    entry({"admin", "services", "webguard", "status_json"}, call("action_status")).leaf = true
    entry({"admin", "services", "webguard", "config_get"}, call("action_config_get")).leaf = true
    entry({"admin", "services", "webguard", "config_set"}, call("action_config_set")).leaf = true
    entry({"admin", "services", "webguard", "domains_get"}, call("action_domains_get")).leaf = true
    entry({"admin", "services", "webguard", "domains_set"}, call("action_domains_set")).leaf = true
    entry({"admin", "services", "webguard", "override"}, call("action_override")).leaf = true
    entry({"admin", "services", "webguard", "reset_ip"}, call("action_reset_ip")).leaf = true
    entry({"admin", "services", "webguard", "restart"}, call("action_restart")).leaf = true
end

-- ── tiny JSON encoder (avoids depending on a specific luci.json* module) ─────

local function json_string(s)
    s = tostring(s)
    s = s:gsub('[%z\1-\31\\"]', function(c)
        if c == '\\' then return '\\\\' end
        if c == '"' then return '\\"' end
        if c == '\n' then return '\\n' end
        if c == '\r' then return '\\r' end
        if c == '\t' then return '\\t' end
        return string.format('\\u%04x', c:byte())
    end)
    return '"' .. s .. '"'
end

local function json_encode(v)
    local t = type(v)
    if t == "nil" then return "null" end
    if t == "boolean" then return v and "true" or "false" end
    if t == "number" then return tostring(v) end
    if t == "string" then return json_string(v) end
    if t == "table" then
        local n = 0
        for _ in pairs(v) do n = n + 1 end
        local is_array = true
        for i = 1, n do
            if v[i] == nil then is_array = false; break end
        end
        if n == 0 then is_array = (v.__obj ~= true) end
        if is_array then
            local parts = {}
            for i = 1, n do parts[#parts + 1] = json_encode(v[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        else
            local parts = {}
            for k, val in pairs(v) do
                if k ~= "__obj" then
                    parts[#parts + 1] = json_string(tostring(k)) .. ":" .. json_encode(val)
                end
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
    end
    return "null"
end

local function write_json(v)
    luci.http.prepare_content("application/json")
    luci.http.write(json_encode(v))
end

local function bad_request(msg)
    luci.http.status(400, "Bad Request")
    write_json({ __obj = true, ok = false, error = msg or "invalid parameters" })
end

-- ── file helpers ──────────────────────────────────────────────────────────────

local function read_file(path)
    return fs.readfile(path)
end

local function write_file(path, content)
    return fs.writefile(path, content)
end

local function parse_kv(content)
    local t = {}
    for line in content:gmatch("[^\r\n]+") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then t[k] = v end
    end
    return t
end

-- ── validation ────────────────────────────────────────────────────────────────

local function valid_ip(ip)
    local a, b, c, d = tostring(ip or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return false end
    for _, o in ipairs({ a, b, c, d }) do
        local n = tonumber(o)
        if not n or n < 0 or n > 255 then return false end
    end
    return true
end

local function valid_group(g)
    g = tostring(g or "")
    return g ~= "" and g:match("^[%w][%w.%-]*$") ~= nil
end

-- ── config ────────────────────────────────────────────────────────────────────

local function get_config()
    local cfg = { __obj = true, allow_minutes = 20, block_hours = 4, sinkhole_base_port = 6000 }
    local content = read_file(CONFIG_FILE)
    if content then
        local kv = parse_kv(content)
        if kv.ALLOW_MINUTES then cfg.allow_minutes = tonumber(kv.ALLOW_MINUTES) end
        if kv.BLOCK_HOURS then cfg.block_hours = tonumber(kv.BLOCK_HOURS) end
        if kv.SINKHOLE_BASE_PORT then cfg.sinkhole_base_port = tonumber(kv.SINKHOLE_BASE_PORT) end
    end
    return cfg
end

function action_config_get()
    write_json(get_config())
end

function action_config_set()
    local am = tonumber(luci.http.formvalue("allow_minutes"))
    local bh = tonumber(luci.http.formvalue("block_hours"))
    local sp = tonumber(luci.http.formvalue("sinkhole_base_port"))

    if not am or am < 1 or am > 1440
        or not bh or bh < 1 or bh > 168
        or not sp or sp < 1024 or sp > 65280
    then
        return bad_request("allow_minutes 1-1440, block_hours 1-168, sinkhole_base_port 1024-65280")
    end

    local content = string.format(
        "# WebGuard Configuration\n" ..
        "# Changes require restarting the daemon: /etc/init.d/webguard restart\n\n" ..
        "# How long to allow access before blocking (minutes)\n" ..
        "ALLOW_MINUTES=%d\n\n" ..
        "# How long to block after the allow window expires (hours)\n" ..
        "BLOCK_HOURS=%d\n\n" ..
        "# Base port for per-device sinkhole DNS instances (actual port = this + last IP octet)\n" ..
        "SINKHOLE_BASE_PORT=%d\n",
        am, bh, sp)

    if not write_file(CONFIG_FILE, content) then
        return bad_request("failed to write config file")
    end

    -- New timers only take effect once the daemon re-sources the config.
    os.execute("/etc/init.d/webguard restart >/dev/null 2>&1 &")
    write_json({ __obj = true, ok = true, restarted = true })
end

-- ── domains ───────────────────────────────────────────────────────────────────

function action_domains_get()
    write_json({ __obj = true, content = read_file(DOMAINS_FILE) or "" })
end

function action_domains_set()
    local content = luci.http.formvalue("content")
    if not content then
        return bad_request("missing content")
    end
    content = content:gsub("\r\n", "\n")
    if not write_file(DOMAINS_FILE, content) then
        return bad_request("failed to write domains file")
    end
    -- Domains are read live by the daemon on every query — no restart needed.
    write_json({ __obj = true, ok = true })
end

-- ── status ────────────────────────────────────────────────────────────────────

local function load_leases()
    local leases = {}
    local content = read_file(LEASES_FILE)
    if content then
        for line in content:gmatch("[^\r\n]+") do
            local _, _, ip, host = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
            if ip and host and host ~= "*" then leases[ip] = host end
        end
    end
    return leases
end

function action_status()
    local cfg = get_config()
    local allow_seconds = cfg.allow_minutes * 60
    local block_seconds = cfg.block_hours * 3600
    local now = os.time()
    local leases = load_leases()

    local devices = {}
    local entries = fs.dir(STATE_DIR) or function() return nil end
    for name in entries do
        if name:find("@", 1, true) then
            local content = read_file(STATE_DIR .. "/" .. name)
            if content then
                local row = parse_kv(content)
                if row.IP and row.GROUP and row.STATE then
                    local deadline = 0
                    if row.STATE == "ALLOWED" then
                        deadline = (tonumber(row.FIRST_SEEN) or now) + allow_seconds
                    elseif row.STATE == "BLOCKED" then
                        deadline = (tonumber(row.BLOCK_START) or now) + block_seconds
                    end
                    devices[#devices + 1] = {
                        __obj = true,
                        ip = row.IP,
                        mac = row.MAC or "unknown",
                        hostname = leases[row.IP] or "",
                        group = row.GROUP,
                        state = row.STATE,
                        deadline = deadline,
                    }
                end
            end
        end
    end

    write_json({
        __obj = true,
        now = now,
        allow_minutes = cfg.allow_minutes,
        block_hours = cfg.block_hours,
        sinkhole_base_port = cfg.sinkhole_base_port,
        devices = devices,
    })
end

-- ── overrides ─────────────────────────────────────────────────────────────────

function action_override()
    local ip = luci.http.formvalue("ip")
    local group = luci.http.formvalue("group")
    local act = luci.http.formvalue("action")

    if not valid_ip(ip) or not valid_group(group) or (act ~= "block" and act ~= "unblock") then
        return bad_request()
    end

    os.execute(string.format("%s %s %s %s >/dev/null 2>&1", CTL, act, ip, group))
    write_json({ __obj = true, ok = true })
end

function action_reset_ip()
    local ip = luci.http.formvalue("ip")
    if not valid_ip(ip) then
        return bad_request()
    end
    os.execute(string.format("%s reset %s >/dev/null 2>&1", CTL, ip))
    write_json({ __obj = true, ok = true })
end

function action_restart()
    os.execute("/etc/init.d/webguard restart >/dev/null 2>&1 &")
    write_json({ __obj = true, ok = true })
end
