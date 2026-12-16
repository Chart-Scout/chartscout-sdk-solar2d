--[[
ChartScout SDK for Solar2D (formerly Corona SDK), version 1.2.0

Usage counts, sessions, crash reports, remote settings and cross-promotion for your app, with nothing
that identifies a device or a person: no device ID, no advertising ID, no user ID, and no IP address
kept. Each session has a random ID that is thrown away with it.

    local chartscout = require("chartscout")
    chartscout.init("csa_k3v9q2m8x4w7r1t6p5z0")   -- your ChartScout ID from ChartScout

See README.md for the rest. Follows the ChartScout SDK protocol, version 1.
Lua 5.1. Every public call catches its own errors, so the SDK never breaks the app.

MIT License. Copyright (c) 2026 Eggroll Games, LLC.
]]

local M = {}

M.VERSION = "1.2.0"

-- Set to a function to hear when new remote settings arrive and differ from the stored ones:
--   chartscout.onSettingsChanged = function(settings) ... end
M.onSettingsChanged = nil

-- Set to a function to hear when new promos or links arrive (ChartScout's promoRev changed):
--   chartscout.onPromosChanged = function(promos, links) ... end
M.onPromosChanged = nil

local hasJson, json = pcall(require, "json")
if not hasJson then json = nil end

local SDK_NAME = "solar2d/" .. M.VERSION
local STATE_FILE = "chartscout_state.json"
local SETTINGS_FILE = "chartscout_settings.json"
-- The Simulator and development builds keep their own files, so a test run on a device never uses up the
-- real app's "new install" or "active today", nor leaves counts for its next real run to send.
local DEV_STATE_FILE = "chartscout_dev_state.json"
local DEV_SETTINGS_FILE = "chartscout_dev_settings.json"
local DEFAULT_BASE_URL = "https://chartscout.com"
local SEND_PATH = "/sdk/v1/send"

local DAY = 86400
local SESSION_GAP = 1800       -- 30 minutes or more in the background starts a new session
local SEND_GAP = 300           -- a background send needs 5 minutes since the last send (unless a crash waits)
local RETRY_GAP = 60           -- after a failed send, try again at most once a minute
local REQUEST_TIMEOUT = 15     -- seconds
local STALE_REQUEST = 120      -- a request with no answer after this long is forgotten
local DEDUPE_WINDOW = 10       -- the same crash type and stack within 10 seconds is counted once
local SAVE_DELAY = 5000        -- ms; tracked events are written to storage within this time

local MAX_USAGE_DAYS = 31
local MAX_USAGE_PER_REQUEST = 31
local MAX_CRASHES = 20
local MAX_CRASHES_PER_REQUEST = 10
local MAX_EVENT_NAMES = 50
local MAX_TRAIL = 20
local MAX_SESSIONS = 20        -- sessions waiting (the oldest go), and per request
local MAX_SESSION_EVENTS = 500 -- events listed per session; later ones only add to its total
local MAX_PROMO_IDS = 20       -- promo ids counted per usage entry; past that, extra ids are dropped
local MAX_PROMO_ID = 100       -- characters in a promo id
local MAX_BODY = 64000         -- bytes of JSON per request (the limit is 64 KB)
local DOWNLOAD_TIMEOUT = 30    -- seconds, for a promo image

local PLATFORMS = {            -- system.getInfo("platform") to the protocol's platform
    android = "android",
    ios = "ios",
    macos = "mac",
    win32 = "windows",
    html5 = "webgl",
    linux = "linux",
    tvos = "other",
    nx64 = "other",
    switch = "other",
}

local PLATFORM_NAMES = {       -- system.getInfo("platformName"), for older builds
    ["Android"] = "android",
    ["iPhone OS"] = "ios",
    ["Mac OS X"] = "mac",
    ["Win"] = "windows",
}

local STORES = {               -- where a build is sold: the store option and the request's store
    appstore = true, googleplay = true, amazon = true, samsung = true,
    meta = true, steam = true, other = true,
}

local TARGET_STORES = {        -- system.getInfo("targetAppStore") to the protocol's store
    amazon = "amazon",
    google = "googleplay",
    apple = "appstore",
    samsung = "samsung",
}

local IMAGE_TYPES = { png = true, jpg = true, jpeg = true }

local S = nil           -- the running SDK, set by init
local SETTINGS = nil    -- { rev, values, promoRev, promos, links }: the settings file, loaded on first use
local hooked = false    -- Runtime listeners added
local downloads = {}    -- promo image file name -> listeners waiting for its download
local idsMade = 0       -- session IDs made without the system's random bytes
local seed = nil        -- pickPromo's own random generator (math.random's sequence is the app's)

---------------------------------------------------------------------------------------------------
-- Small helpers

local function say(text)
    print("[ChartScout] " .. text)
end

local function log(text)
    if S and S.debug then say(text) end
end

local function warnOnce(key, text)
    if S then
        if S.warned[key] then return end
        S.warned[key] = true
    end
    say(text)
end

local function now()
    return os.time()
end

local function dayOf(t)
    return math.floor(t / DAY)
end

local function dayText(dn)
    return os.date("!%Y-%m-%d", dn * DAY)
end

local function isoTime(t)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", t)
end

-- The ISO week (Monday to Sunday, UTC) as the day number of its Monday.
-- Day 0, 1 January 1970, was a Thursday.
local function weekOf(dn)
    return dn - (dn + 3) % 7
end

local function monthOf(dn)
    local d = os.date("!*t", dn * DAY)
    return d.year * 12 + d.month - 1
end

local function copy(v)
    if type(v) ~= "table" then return v end
    local c = {}
    for k, x in pairs(v) do c[k] = copy(x) end
    local mt = getmetatable(v)
    if type(mt) == "table" then setmetatable(c, mt) end   -- keeps the json library's object/array marks
    return c
end

local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not same(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

local function countKeys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- At most n bytes, never ending in half a UTF-8 character.
local function cut(s, n)
    if type(s) ~= "string" then
        if s == nil then s = "" else s = tostring(s) end
    end
    if #s <= n then return s end
    s = string.sub(s, 1, n)
    local i = #s
    while i > 0 and i > #s - 4 do
        local b = string.byte(s, i)
        if b < 128 then return s end
        if b >= 192 then
            local need = 2
            if b >= 240 then need = 4 elseif b >= 224 then need = 3 end
            if #s - i + 1 >= need then return s end
            return string.sub(s, 1, i - 1)
        end
        i = i - 1
    end
    return s
end

-- Event names: 1 to 40 of A-Za-z0-9_.:- (other characters become "_").
local function cleanName(name)
    if name == nil then return nil end
    local s = string.gsub(tostring(name), "[^A-Za-z0-9_%.:%-]", "_")
    s = string.sub(s, 1, 40)
    if s == "" then return nil end
    return s
end

-- Frames separated by "\n", innermost first, without the "stack traceback:" line.
local function cleanStack(text)
    if type(text) ~= "string" then return "" end
    local lines = {}
    for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
        line = string.gsub(line, "^%s+", "")
        line = string.gsub(line, "%s+$", "")
        if line ~= "" and line ~= "stack traceback:" then lines[#lines + 1] = line end
    end
    local s = table.concat(lines, "\n")
    if #s > 8000 then
        s = cut(s, 8000)
        local lastBreak = string.match(s, ".*()\n")
        if lastBreak then s = string.sub(s, 1, lastBreak - 1) end
    end
    return s
end

-- Two 31-bit hashes of the text (plain arithmetic: Lua 5.1 has no bit operators).
local function hashPair(s)
    local a, b = 5381, 52711
    for i = 1, #s do
        local c = string.byte(s, i)
        a = (a * 33 + c) % 2147483647
        b = (b * 131 + c) % 2147483629
    end
    return a, b
end

---------------------------------------------------------------------------------------------------
-- Session IDs

local ID_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789"
local ID_LENGTH = 16

local function idChar(n)    -- n from 0 to 35
    return string.sub(ID_CHARS, n + 1, n + 1)
end

-- The system's own random bytes: Android, iOS, macOS and Linux have them, Windows doesn't.
local function systemRandom()
    local f = io.open("/dev/urandom", "rb")
    if not f then return nil end
    local bytes = f:read(64)
    f:close()
    return bytes
end

-- 16 random characters, made afresh for each session: nothing is carried over from the last ID, so
-- two can't be tied together. math.random is no use here: unless the app seeds it, Lua 5.1 gives the
-- same numbers on every start, and seeding it would change the app's own sequence.
local function newSessionId()
    local id = {}
    local ok, bytes = pcall(systemRandom)
    if ok and type(bytes) == "string" then
        for i = 1, #bytes do
            local b = string.byte(bytes, i)
            if b < 252 then id[#id + 1] = idChar(b % 36) end    -- 252 = 7 * 36: every character as likely
            if #id == ID_LENGTH then return table.concat(id) end
        end
    end
    -- Without them: the clock, the processor time used and where a new table landed in memory (which
    -- differs from run to run) start L'Ecuyer's combined generator.
    idsMade = idsMade + 1
    local a, b = hashPair(table.concat({
        tostring({}), string.format("%.6f", tonumber(os.clock()) or 0), string.format("%.0f", now()),
        tostring(idsMade), tostring({}),
    }, " "))
    a, b = a % 2147483562 + 1, b % 2147483398 + 1
    id = {}
    for i = -4, ID_LENGTH do
        a = (a * 40014) % 2147483563
        b = (b * 40692) % 2147483399
        if i > 0 then id[i] = idChar(math.floor((a - b) % 2147483562 / 2147483562 * 36)) end
    end
    return table.concat(id)
end

---------------------------------------------------------------------------------------------------
-- Promos and links as the answer and the settings file hold them (anything malformed is left out)

-- A promo id: 1 to 100 characters. A promo table stands for its id.
local function cleanPromoId(id)
    if type(id) == "table" then id = id.id end
    if type(id) == "number" then id = tostring(id) end
    if type(id) ~= "string" or id == "" then return nil end
    local _, chars = string.gsub(id, "[^\128-\191]", "")    -- UTF-8 characters, not bytes
    if chars > MAX_PROMO_ID then return nil end
    return id
end

local function cleanPromos(list)
    local out = {}
    if type(list) ~= "table" then return out end
    for _, p in ipairs(list) do
        local id = type(p) == "table" and cleanPromoId(p.id) or nil
        if id and type(p.url) == "string" and p.url ~= "" and type(p.images) == "table" then
            local images, any = {}, false
            for k, url in pairs(p.images) do
                local scale = tonumber(k)
                if scale and scale > 0 and type(url) == "string" and url ~= "" then
                    images[type(k) == "string" and k or tostring(k)] = url
                    any = true
                end
            end
            if any then     -- a promo with no image can't be shown
                local weight = tonumber(p.weight)
                if not weight or weight ~= weight then weight = 1 end
                out[#out + 1] = {
                    id = id, url = p.url, weight = weight,
                    width = tonumber(p.width), height = tonumber(p.height), images = images,
                }
            end
        end
    end
    return out
end

local function cleanLinks(links)
    local out = {}
    if type(links) ~= "table" then return out end
    for name, url in pairs(links) do
        if type(name) == "string" and type(url) == "string" then out[name] = url end
    end
    return out
end

local function cleanRev(rev)
    if type(rev) == "number" then return tostring(rev) end
    if type(rev) == "string" then return rev end
    return nil
end

---------------------------------------------------------------------------------------------------
-- JSON for the request (written here so the body's shape never depends on the json library)

local ESCAPES = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function escapeChar(c)
    return ESCAPES[c] or string.format("\\u%04x", string.byte(c))
end

local function jstr(s)
    local text = string.gsub(tostring(s), '[%c"\\]', escapeChar)
    return '"' .. text .. '"'
end

local function jnum(n)    -- whole numbers from 0
    n = tonumber(n)
    if not n or n ~= n or n <= 0 then return "0" end
    if n > 1e15 then n = 1e15 end
    return string.format("%.0f", math.floor(n))
end

local function encodeUsage(u)
    local p = {
        '{"day":', jstr(u.day), ',"version":', jstr(u.version),
        ',"active":', jnum(u.active), ',"week":', jnum(u.week),
        ',"month":', jnum(u.month), ',"new":', jnum(u.new),
    }
    if u.active == 1 then
        p[#p + 1] = ',"age":'
        p[#p + 1] = jnum(u.age)
    end
    p[#p + 1] = ',"sessions":'
    p[#p + 1] = jnum(u.sessions)
    p[#p + 1] = ',"seconds":'
    p[#p + 1] = jnum(u.seconds)
    local names = {}
    for name in pairs(u.events) do names[#names + 1] = name end
    if #names > 0 then
        table.sort(names)
        local ev = {}
        for i = 1, #names do ev[i] = jstr(names[i]) .. ":" .. jnum(u.events[names[i]]) end
        p[#p + 1] = ',"events":{' .. table.concat(ev, ",") .. "}"
    end
    local ids = {}
    for id in pairs(u.promos) do ids[#ids + 1] = id end
    if #ids > 0 then
        table.sort(ids)
        local pr = {}
        for i = 1, #ids do
            local c = u.promos[ids[i]]
            pr[i] = jstr(ids[i]) .. ':{"shown":' .. jnum(c.shown) .. ',"taps":' .. jnum(c.taps) .. "}"
        end
        p[#p + 1] = ',"promos":{' .. table.concat(pr, ",") .. "}"
    end
    p[#p + 1] = "}"
    return table.concat(p)
end

-- A session's entry, with the first events of those waiting (text: see "Sessions" below).
local function encodeSession(s, seconds, text)
    local events = string.gsub(text, "([^,;]+),(%d+);", '["%1",%2],')
    local p = { '{"id":', jstr(s.id), ',"start":', jstr(isoTime(s.at)), ',"version":', jstr(s.version) }
    if s.os then
        p[#p + 1] = ',"os":'
        p[#p + 1] = jstr(s.os)
    end
    p[#p + 1] = ',"seconds":' .. jnum(seconds) .. ',"total":' .. jnum(s.total) .. ',"from":' .. jnum(s.from)
    p[#p + 1] = ',"events":[' .. string.sub(events, 1, -2) .. "]}"
    return table.concat(p)
end

-- full: not kids-safe, so with the session and the trail.
local function encodeCrash(c, full)
    local p = { '{"at":', jstr(c.at) }
    if full and type(c.session) == "string" then
        p[#p + 1] = ',"session":'
        p[#p + 1] = jstr(c.session)
    end
    local rest = {
        ',"version":', jstr(c.version), ',"kind":', jstr(c.kind),
        ',"fatal":', c.fatal and "true" or "false", ',"type":', jstr(c.type),
        ',"message":', jstr(c.message), ',"stack":', jstr(c.stack),
    }
    p[#p + 1] = table.concat(rest)
    if full and type(c.trail) == "table" and #c.trail > 0 then
        local t = {}
        for i = 1, #c.trail do t[i] = jstr(c.trail[i]) end
        p[#p + 1] = ',"trail":[' .. table.concat(t, ",") .. "]"
    end
    p[#p + 1] = "}"
    return table.concat(p)
end

local function encodeHead(kidsSafe)
    local p = { '{"appId":', jstr(S.appId), ',"sdk":', jstr(SDK_NAME) }
    if S.dev then p[#p + 1] = ',"dev":true' end    -- Simulator or development build: not counted
    p[#p + 1] = ',"app":{"version":'
    p[#p + 1] = jstr(S.version)
    p[#p + 1] = '},"device":{"platform":'
    p[#p + 1] = jstr(S.platform)
    p[#p + 1] = ',"type":'
    p[#p + 1] = jstr(S.deviceType)
    if S.os then
        p[#p + 1] = ',"os":'
        p[#p + 1] = jstr(S.os)
    end
    if S.model and not kidsSafe then
        p[#p + 1] = ',"model":'
        p[#p + 1] = jstr(S.model)
    end
    p[#p + 1] = '},"store":'      -- asks for this store's promos and links
    p[#p + 1] = jstr(S.store)
    return table.concat(p)
end

local function assemble(head, usageText, nU, crashText, nC, sessionText)
    local p = { head }
    if nU > 0 then
        local items = {}
        for i = 1, nU do items[i] = usageText[i] end
        p[#p + 1] = ',"usage":[' .. table.concat(items, ",") .. "]"
    end
    if sessionText and #sessionText > 0 then
        p[#p + 1] = ',"sessions":[' .. table.concat(sessionText, ",") .. "]"
    end
    if nC > 0 then
        local items = {}
        for i = 1, nC do items[i] = crashText[i] end
        p[#p + 1] = ',"crashes":[' .. table.concat(items, ",") .. "]"
    end
    p[#p + 1] = "}"
    return table.concat(p)
end

---------------------------------------------------------------------------------------------------
-- Storage: one JSON file for the queue and state, one for the settings (Documents directory)

local function filePath(name)
    if not system or not system.pathForFile then return nil end
    local ok, path = pcall(system.pathForFile, name, system.DocumentsDirectory)
    if ok and type(path) == "string" then return path end
    return nil
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

local function readJson(name)
    local path = filePath(name)
    if not path or not json then return nil end
    -- The ".tmp" copy is only there if a save was cut short.
    local paths = { path, path .. ".tmp" }
    for i = 1, #paths do
        local text = readFile(paths[i])
        if type(text) == "string" and text ~= "" then
            local ok, value = pcall(json.decode, text)
            if ok and type(value) == "table" then return value end
        end
    end
    return nil
end

local function writeJson(name, value)
    local path = filePath(name)
    if not path or not json then return false end
    local ok, text = pcall(json.encode, value)
    if not ok or type(text) ~= "string" then return false end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    local wrote = f:write(text)
    f:close()
    if not wrote then return false end
    if not os.rename(tmp, path) then
        os.remove(path)                  -- some systems won't rename over a file
        if not os.rename(tmp, path) then return false end
    end
    return true
end

-- The settings file holds the remote settings and, next to them, the promos and links.
local function stateFile() return S and S.dev and DEV_STATE_FILE or STATE_FILE end
local function settingsFile() return S and S.dev and DEV_SETTINGS_FILE or SETTINGS_FILE end

local function loadSettings()
    if SETTINGS then return SETTINGS end
    local stored = readJson(settingsFile())
    SETTINGS = { values = {}, promos = {}, links = {} }
    if type(stored) == "table" then
        if type(stored.settings) == "table" then
            SETTINGS.values = stored.settings
            SETTINGS.rev = tonumber(stored.rev)
        end
        SETTINGS.promoRev = cleanRev(stored.promoRev)
        SETTINGS.promos = cleanPromos(stored.promos)
        SETTINGS.links = cleanLinks(stored.links)
    end
    return SETTINGS
end

local function saveSettings()
    local s = SETTINGS
    local ok = writeJson(settingsFile(), {
        rev = s.rev, settings = s.values, promoRev = s.promoRev, promos = s.promos, links = s.links,
    })
    if not ok then log("could not write " .. settingsFile()) end
end

local function num(v, fallback)
    v = tonumber(v)
    if not v or v ~= v then return fallback end
    return v
end

local function loadState()
    local st = readJson(stateFile())
    if type(st) ~= "table" then st = {} end
    local clean = {
        v = 1,
        firstDay = num(st.firstDay, nil),
        lastDay = num(st.lastDay, nil),
        lastWeek = num(st.lastWeek, nil),
        lastMonth = num(st.lastMonth, nil),
        newDone = st.newDone == true,
        nextId = num(st.nextId, 0),
        usage = {},
        sessions = {},
        crashes = {},
    }
    if st.kidsSafe == false then clean.kidsSafe = false elseif st.kidsSafe == true then clean.kidsSafe = true end
    if type(st.fg) == "table" then
        clean.fg = {
            version = cut(st.fg.version, 32),
            at = num(st.fg.at, nil),
            fatal = st.fg.fatal == true,
            session = type(st.fg.session) == "string" and st.fg.session or nil,
            trail = type(st.fg.trail) == "table" and st.fg.trail or nil,
        }
    end
    if type(st.usage) == "table" then
        for _, u in ipairs(st.usage) do
            if type(u) == "table" and type(u.day) == "string" and type(u.version) == "string" then
                local e = {
                    id = num(u.id, 0), day = u.day, version = u.version,
                    active = num(u.active, 0), week = num(u.week, 0), month = num(u.month, 0),
                    new = num(u.new, 0), age = num(u.age, nil),
                    sessions = num(u.sessions, 0), seconds = num(u.seconds, 0), events = {}, promos = {},
                }
                if type(u.events) == "table" then
                    for name, n in pairs(u.events) do
                        if type(name) == "string" and tonumber(n) then e.events[name] = tonumber(n) end
                    end
                end
                if type(u.promos) == "table" then
                    for id, c in pairs(u.promos) do
                        if type(id) == "string" and type(c) == "table" then
                            e.promos[id] = { shown = num(c.shown, 0), taps = num(c.taps, 0) }
                        end
                    end
                end
                clean.usage[#clean.usage + 1] = e
            end
        end
    end
    if type(st.sessions) == "table" then      -- none in a state saved before SDK 1.2.0
        for _, s in ipairs(st.sessions) do
            if type(s) == "table" and type(s.id) == "string" and num(s.at, nil) then
                local events = type(s.events) == "string" and s.events or ""
                local rest, n = string.gsub(events, "[A-Za-z0-9_%.:%-]+,%d+;", "")
                if rest ~= "" then events, n = "", 0 end
                clean.sessions[#clean.sessions + 1] = {
                    id = s.id, at = num(s.at, nil), version = cut(s.version, 32),
                    os = type(s.os) == "string" and s.os or nil,
                    seconds = math.max(num(s.seconds, 0), num(s.seen, 0)),
                    total = num(s.total, 0), from = num(s.from, 0), events = events, waiting = n,
                    sentSeconds = num(s.sentSeconds, nil), sentTotal = num(s.sentTotal, nil),
                }
            end
        end
    end
    if type(st.crashes) == "table" then
        for _, c in ipairs(st.crashes) do
            if type(c) == "table" and type(c.at) == "string" and type(c.kind) == "string" then
                clean.crashes[#clean.crashes + 1] = {
                    id = num(c.id, 0), at = c.at, version = cut(c.version, 32), kind = c.kind,
                    fatal = c.fatal == true, type = cut(c.type, 120), message = cut(c.message, 500),
                    stack = cut(c.stack, 8000), trail = type(c.trail) == "table" and c.trail or nil,
                    session = type(c.session) == "string" and c.session or nil,
                }
            end
        end
    end
    return clean
end

-- A session's foreground seconds at time t: never less than what was sent already.
local function sessionSeconds(s, t)
    local seconds = s.seconds
    if s == S.session and S.fgStart and t > S.fgStart then seconds = seconds + (t - S.fgStart) end
    return math.min(DAY, math.max(seconds, s.sentSeconds or 0))
end

local function saveState()
    if S.saveTimer then
        if timer and timer.cancel then pcall(timer.cancel, S.saveTimer) end
        S.saveTimer = nil
    end
    local st = S.state
    if st.fg then
        st.fg.at = now()     -- the last time the app was known to be running
        if st.kidsSafe == false then st.fg.trail = copy(S.trail) else st.fg.trail = nil end
    end
    -- Seconds up to now, for a run that never gets to add its own.
    if S.session then S.session.seen = sessionSeconds(S.session, now()) end
    if not writeJson(stateFile(), st) then log("could not write " .. stateFile()) end
end

-- Tracked events are written within a few seconds instead of on every call.
local function saveSoon()
    if S.saveTimer then return end
    if timer and timer.performWithDelay then
        local ok, handle = pcall(timer.performWithDelay, SAVE_DELAY, function()
            if not S then return end
            S.saveTimer = nil
            local saved, err = pcall(saveState)
            if not saved then log("save failed: " .. tostring(err)) end
        end)
        if ok and handle then
            S.saveTimer = handle
            return
        end
    end
    saveState()
end

---------------------------------------------------------------------------------------------------
-- Usage counts

local function trimUsage()
    local usage = S.state.usage
    local days, count = {}, 0
    for i = 1, #usage do
        local d = usage[i].day
        if not days[d] then
            days[d] = true
            count = count + 1
        end
    end
    while count > MAX_USAGE_DAYS do
        local oldest = nil
        for d in pairs(days) do
            if not oldest or d < oldest then oldest = d end
        end
        for i = #usage, 1, -1 do
            if usage[i].day == oldest then table.remove(usage, i) end
        end
        days[oldest] = nil
        count = count - 1
    end
end

-- The waiting entry for UTC day dn and the running version, with the day/week/month/new flags
-- set if this is the first entry for that day, week, month, or ever.
local function usageFor(dn)
    local st = S.state
    local day = dayText(dn)
    local e = nil
    for i = 1, #st.usage do
        local u = st.usage[i]
        if u.day == day and u.version == S.version then
            e = u
            break
        end
    end
    if not e then
        st.nextId = st.nextId + 1
        e = {
            id = st.nextId, day = day, version = S.version,
            active = 0, week = 0, month = 0, new = 0,
            sessions = 0, seconds = 0, events = {}, promos = {},
        }
        st.usage[#st.usage + 1] = e
    end
    if not st.lastDay or dn > st.lastDay then
        e.active = 1
        e.age = math.max(0, dn - (st.firstDay or dn))
        st.lastDay = dn
    end
    local week = weekOf(dn)
    if not st.lastWeek or week > st.lastWeek then
        e.week = 1
        st.lastWeek = week
    end
    local month = monthOf(dn)
    if not st.lastMonth or month > st.lastMonth then
        e.month = 1
        st.lastMonth = month
    end
    if not st.newDone then
        e.new = 1
        st.newDone = true
    end
    trimUsage()
    return e
end

local function countSession(t)
    local e = usageFor(dayOf(t))
    e.sessions = e.sessions + 1
end

-- Adds the foreground time since S.fgStart to the session and, split by UTC day, to the usage.
local function addForeground(t)
    local from = S.fgStart
    S.fgStart = nil
    if not from or t <= from then return end
    if S.session then S.session.seconds = math.min(DAY, S.session.seconds + (t - from)) end
    local first, last = dayOf(from), dayOf(t)
    if last - first >= MAX_USAGE_DAYS then
        first = last - MAX_USAGE_DAYS + 1
        from = first * DAY
    end
    for dn = first, last do
        local a = math.max(from, dn * DAY)
        local b = math.min(t, (dn + 1) * DAY)
        if b > a then
            local e = usageFor(dn)
            e.seconds = math.min(DAY, e.seconds + (b - a))
        end
    end
end

local function countEvent(e, name)
    local events = e.events
    if events[name] then
        events[name] = events[name] + 1
        return
    end
    -- At most 50 names per entry, "other" included; past that, names are counted under "other".
    local limit = MAX_EVENT_NAMES - 1
    if events.other then limit = MAX_EVENT_NAMES end
    if countKeys(events) < limit then
        events[name] = 1
    else
        events.other = (events.other or 0) + 1
    end
end

-- field: "shown" or "taps". At most 20 ids per entry; past that, extra ids are dropped.
local function countPromo(e, id, field)
    local c = e.promos[id]
    if not c then
        if countKeys(e.promos) >= MAX_PROMO_IDS then
            log('promo "' .. id .. '" not counted: at most ' .. MAX_PROMO_IDS .. " promos a day")
            return false
        end
        c = { shown = 0, taps = 0 }
        e.promos[id] = c
    end
    c[field] = c[field] + 1
    return true
end

---------------------------------------------------------------------------------------------------
-- Sessions: what happened in each one, sent in pieces. S.state.sessions holds those waiting, oldest
-- first; the last is the running one (S.session). In each:
--   from                    how many of its events ChartScout has (those are no longer kept here)
--   events, waiting         the events it doesn't have, as "name,seconds;name,seconds;", and how many.
--                           Text, because the whole state is written at every save: names never hold
--                           "," or ";", and one text is far quicker to encode than 500 small tables
--   total, seconds          so far; sentTotal and sentSeconds are what ChartScout has of them

local function hasNews(s, seconds)
    return s.waiting > 0 or not s.sentTotal or s.total > s.sentTotal or seconds > (s.sentSeconds or 0)
end

-- Forgets the sessions that are over and have nothing left to send.
local function dropFinished()
    local sessions = S.state.sessions
    for i = #sessions, 1, -1 do
        local s = sessions[i]
        if s ~= S.session and not hasNews(s, s.seconds) then table.remove(sessions, i) end
    end
end

local function startSession(t)
    local s = {
        id = newSessionId(), at = t, version = S.version, os = S.os,
        seconds = 0, total = 0, from = 0, events = "", waiting = 0,
    }
    S.session = s
    dropFinished()
    local sessions = S.state.sessions
    sessions[#sessions + 1] = s
    while #sessions > MAX_SESSIONS do table.remove(sessions, 1) end
end

-- Lists an event in the running session. The first 500 are listed; later ones only add to the total.
local function listEvent(name, t)
    local s = S.session
    s.total = s.total + 1
    if s.from + s.waiting >= MAX_SESSION_EVENTS then return end
    s.events = s.events .. name .. "," .. jnum(t - s.at) .. ";"
    s.waiting = s.waiting + 1
end

-- The waiting events of s that fit: at most max of them and at most room bytes as JSON.
-- Returns their part of s.events and how many they are.
local function firstEvents(s, max, room)
    local n, last = 0, 0
    while n < max and n < s.waiting do
        local stop = string.find(s.events, ";", last + 1, true)
        if not stop then break end
        room = room - (stop - last + 4)         -- name,12;  becomes  ["name",12],
        if room < 0 then break end
        n, last = n + 1, stop
    end
    return string.sub(s.events, 1, last), n
end

---------------------------------------------------------------------------------------------------
-- Crashes

local function newCrash(t, kind, fatal, typeName, message, stack)
    local c = {
        at = isoTime(t), version = S.version, kind = kind, fatal = fatal == true,
        type = cut(typeName or "LuaError", 120), message = cut(message, 500), stack = cut(stack, 8000),
    }
    if S.state.kidsSafe == false then
        if #S.trail > 0 then c.trail = copy(S.trail) end
        c.session = S.session and S.session.id
    end
    return c
end

-- Writes the crash to storage. Returns false when it repeats one from the last 10 seconds.
local function addCrash(c, t, noDedupe)
    if not noDedupe then
        local key = c.type .. "\n" .. (c.stack ~= "" and c.stack or c.message)
        for k, at in pairs(S.recent) do
            if t - at >= DEDUPE_WINDOW or t < at then S.recent[k] = nil end
        end
        if S.recent[key] then
            log("the same error within 10 seconds is counted once")
            return false
        end
        S.recent[key] = t
    end
    local st = S.state
    st.nextId = st.nextId + 1
    c.id = st.nextId
    st.crashes[#st.crashes + 1] = c
    while #st.crashes > MAX_CRASHES do table.remove(st.crashes, 1) end
    if c.fatal and st.fg then st.fg.fatal = true end
    saveState()
    return true
end

---------------------------------------------------------------------------------------------------
-- Sending

local send   -- defined below

local function oldestFirst(a, b)
    if a.day ~= b.day then return a.day < b.day end
    return a.id < b.id
end

local function snapshot(u)
    local events, promos = {}, {}
    for k, v in pairs(u.events) do events[k] = v end
    for id, c in pairs(u.promos) do promos[id] = { shown = c.shown, taps = c.taps } end
    return {
        id = u.id, day = u.day, version = u.version,
        active = u.active, week = u.week, month = u.month, new = u.new, age = u.age,
        sessions = u.sessions, seconds = math.min(DAY, u.seconds), events = events, promos = promos,
    }
end

-- The sessions with something new, oldest first: at most maxItems items and room bytes. Returns their
-- JSON, what they carry, the items used and whether some are left for the next request.
local function prepareSessions(t, maxItems, room)
    local texts, carried, items = {}, {}, 0
    local sessions = S.state.sessions
    room = room - #',"sessions":[]'
    for i = 1, #sessions do
        local s = sessions[i]
        local seconds = sessionSeconds(s, t)
        if hasNews(s, seconds) then
            if #texts >= MAX_SESSIONS or items >= maxItems then return texts, carried, items, true end
            local space = room - #encodeSession(s, seconds, "") - 1
            local events, n = firstEvents(s, maxItems - items, space)
            -- no room for the entry, or for even one of its events: in the next request
            if space < 0 or (n == 0 and s.waiting > 0) then return texts, carried, items, true end
            local text = encodeSession(s, seconds, events)
            room = room - #text - 1
            items = items + math.max(1, n)      -- each event counts, so that "half as many" halves them too
            texts[#texts + 1] = text
            carried[#carried + 1] = { id = s.id, events = n, total = s.total, seconds = seconds }
            if n < s.waiting then return texts, carried, items, true end
        end
    end
    return texts, carried, items, false
end

-- The request body (oldest first, within every limit) and what it carries: crashes, then usage, then
-- the sessions in the room that is left.
local function prepare(t)
    local st = S.state
    local kidsSafe = st.kidsSafe ~= false
    local maxItems = S.maxItems or math.huge

    local crashes = {}
    for i = 1, #st.crashes do
        if #crashes >= MAX_CRASHES_PER_REQUEST or #crashes >= maxItems then break end
        crashes[#crashes + 1] = st.crashes[i]
    end
    local sorted = {}
    for i = 1, #st.usage do sorted[i] = st.usage[i] end
    table.sort(sorted, oldestFirst)
    local usage = {}
    for i = 1, #sorted do
        if #usage >= MAX_USAGE_PER_REQUEST or #usage + #crashes >= maxItems then break end
        usage[#usage + 1] = snapshot(sorted[i])
    end

    local crashText, usageText = {}, {}
    for i = 1, #crashes do crashText[i] = encodeCrash(crashes[i], not kidsSafe) end
    for i = 1, #usage do usageText[i] = encodeUsage(usage[i]) end
    local head = encodeHead(kidsSafe)
    local nU, nC = #usage, #crashes
    local body = assemble(head, usageText, nU, crashText, nC)
    while #body > MAX_BODY and nU + nC > 1 do
        if nU >= nC then nU = math.floor(nU / 2) else nC = math.floor(nC / 2) end
        body = assemble(head, usageText, nU, crashText, nC)
    end
    local sessionText, sessions, items, more = prepareSessions(t, maxItems - nU - nC, MAX_BODY - #body)
    if #sessions > 0 then body = assemble(head, usageText, nU, crashText, nC, sessionText) end

    local req = {
        usage = {}, sessions = sessions, crashIds = {}, items = nU + nC + items,
        leftover = nU < #st.usage or nC < #st.crashes or more,
    }
    for i = 1, nU do req.usage[i] = usage[i] end
    for i = 1, nC do req.crashIds[i] = crashes[i].id end
    return body, req
end

-- Removes what a request carried: crashes by ID, usage by taking away the counts that were sent
-- (counts added while the request was on its way stay), and from sessions the events that were sent
-- (those tracked since stay, and the next piece starts after the sent ones).
local function removeSent(req)
    local st = S.state
    for i = 1, #req.usage do
        local s = req.usage[i]
        for j = #st.usage, 1, -1 do
            local e = st.usage[j]
            if e.id == s.id then
                e.sessions = math.max(0, e.sessions - s.sessions)
                e.seconds = math.max(0, e.seconds - s.seconds)
                for name, n in pairs(s.events) do
                    local left = (e.events[name] or 0) - n
                    if left > 0 then e.events[name] = left else e.events[name] = nil end
                end
                for id, c in pairs(s.promos) do
                    local left = e.promos[id]
                    if left then
                        left.shown = math.max(0, left.shown - c.shown)
                        left.taps = math.max(0, left.taps - c.taps)
                        if left.shown == 0 and left.taps == 0 then e.promos[id] = nil end
                    end
                end
                if s.active == 1 then
                    e.active = 0
                    e.age = nil
                end
                if s.week == 1 then e.week = 0 end
                if s.month == 1 then e.month = 0 end
                if s.new == 1 then e.new = 0 end
                if e.active == 0 and e.week == 0 and e.month == 0 and e.new == 0
                    and e.sessions == 0 and e.seconds == 0 and next(e.events) == nil
                    and next(e.promos) == nil then
                    table.remove(st.usage, j)
                end
                break
            end
        end
    end
    for i = 1, #req.sessions do
        local c = req.sessions[i]
        for j = 1, #st.sessions do
            local s = st.sessions[j]
            if s.id == c.id then
                local last = 0
                for _ = 1, c.events do last = string.find(s.events, ";", last + 1, true) end
                s.events = string.sub(s.events, last + 1)
                s.waiting = s.waiting - c.events
                s.from = s.from + c.events
                s.sentTotal = c.total
                s.sentSeconds = c.seconds
                break
            end
        end
    end
    dropFinished()
    local sent = {}
    for i = 1, #req.crashIds do sent[req.crashIds[i]] = true end
    for j = #st.crashes, 1, -1 do
        if sent[st.crashes[j].id] then table.remove(st.crashes, j) end
    end
end

local function notifySettings(values)
    local listener = M.onSettingsChanged
    if type(listener) ~= "function" then return end
    local ok, err = pcall(listener, copy(values))
    if not ok then say("onSettingsChanged failed: " .. tostring(err)) end
end

local function notifyPromos(promos, links)
    local listener = M.onPromosChanged
    if type(listener) ~= "function" then return end
    local ok, err = pcall(listener, copy(promos), copy(links))
    if not ok then say("onPromosChanged failed: " .. tostring(err)) end
end

local function decodeObject(text)
    if not json or type(text) ~= "string" then return nil end
    local ok, value = pcall(json.decode, text)
    if ok and type(value) == "table" then return value end
    return nil
end

local function readAnswer(answer)
    local st = S.state
    if type(answer.kidsSafe) == "boolean" then
        if st.kidsSafe ~= answer.kidsSafe then log("kids-safe: " .. tostring(answer.kidsSafe)) end
        st.kidsSafe = answer.kidsSafe
        if answer.kidsSafe then
            S.trail = {}
            for i = 1, #st.crashes do
                st.crashes[i].trail = nil
                st.crashes[i].session = nil
            end
        end
    end
    local stored = loadSettings()
    local dirty, settingsChanged, promosChanged = false, false, false
    if type(answer.settings) == "table" then
        local rev = tonumber(answer.settingsRev)
        settingsChanged = not same(answer.settings, stored.values)
        if settingsChanged or rev ~= stored.rev then
            stored.rev = rev
            stored.values = answer.settings
            dirty = true
        end
    end
    -- Promos and links: each replaces the stored one when the answer has it (an answer from before
    -- ChartScout had promos has none: they are kept). The app hears of it when promoRev changes.
    if type(answer.promos) == "table" then
        local promos = cleanPromos(answer.promos)
        if not same(promos, stored.promos) then
            stored.promos = promos
            dirty = true
        end
    end
    if type(answer.links) == "table" then
        local links = cleanLinks(answer.links)
        if not same(links, stored.links) then
            stored.links = links
            dirty = true
        end
    end
    local promoRev = cleanRev(answer.promoRev)
    if promoRev and promoRev ~= stored.promoRev then
        stored.promoRev = promoRev
        dirty = true
        promosChanged = true
    end
    if dirty then saveSettings() end
    if settingsChanged then
        log("new remote settings")
        notifySettings(stored.values)
    end
    if promosChanged then
        log("new promos: " .. #stored.promos)
        notifyPromos(stored.promos, stored.links)
    end
end

local function errorText(text)
    local answer = decodeObject(text)
    if answer and answer.error ~= nil then return tostring(answer.error) end
    return "no details"
end

local function onAnswer(req, event)
    if not S or S.inflight ~= req then return end      -- an answer no longer waited for
    if type(event) ~= "table" then event = {} end
    if event.phase and event.phase ~= "ended" then return end
    S.inflight = nil
    local status = 0
    if not event.isError then status = tonumber(event.status) or 0 end
    local t = now()
    local again = S.again
    S.again = false
    log("answer " .. status)

    local answer = nil
    if status == 200 then
        answer = decodeObject(event.response)
        if not answer or answer.ok == false then
            log("the answer was not ChartScout's; trying again later")
            status = 0     -- a Wi-Fi sign-in page, say: keep everything
        end
    end

    if status == 200 then
        removeSent(req)
        S.lastSent = t
        S.retryAt = nil
        readAnswer(answer)
        saveState()
        if req.leftover or again then send() end
    elseif status == 400 then
        warnOnce("400", "ChartScout did not accept what was sent (" .. errorText(event.response) ..
            "). It was dropped.")
        removeSent(req)
        S.lastSent = t
        saveState()
    elseif status == 404 then
        warnOnce("404", "No app in ChartScout has the ChartScout ID " .. S.appId ..
            ". Check it on the Usage & crashes page. Nothing is lost; it tries again on the next start.")
        S.blocked = true
    elseif status == 413 then
        if req.items > 1 then
            S.maxItems = math.max(1, math.floor(req.items / 2))
            send()
        else
            removeSent(req)      -- one item that is still too large can never be sent
            saveState()
        end
    else
        -- 429, 5xx, no network: keep everything, try again later
        S.retryAt = t + RETRY_GAP
    end
end

send = function()
    if not S or S.blocked then return end
    local t = now()
    if S.inflight then
        if t >= S.inflight.at and t - S.inflight.at < STALE_REQUEST then
            S.again = true
            return
        end
        S.inflight = nil
    end
    if S.retryAt and t < S.retryAt then
        log("waiting a minute after a failed send")
        return
    end
    if not network or not network.request then return end

    local body, req = prepare(t)
    req.at = t
    S.inflight = req
    S.again = false
    log("sending " .. #req.usage .. " usage, " .. #req.sessions .. " sessions, " .. #req.crashIds ..
        " crashes, " .. #body .. " bytes")
    local function listener(event)
        local ok, err = pcall(onAnswer, req, event)
        if not ok then log("answer failed: " .. tostring(err)) end
    end
    local ok, err = pcall(network.request, S.baseUrl .. SEND_PATH, "POST", listener, {
        headers = { ["Content-Type"] = "application/json" },
        body = body,
        timeout = REQUEST_TIMEOUT,
    })
    if not ok then
        if S.inflight == req then S.inflight = nil end
        S.retryAt = t + RETRY_GAP
        log("could not send: " .. tostring(err))
    end
end

local function somethingWaiting()
    if #S.state.usage > 0 or #S.state.crashes > 0 then return true end
    for _, s in ipairs(S.state.sessions) do
        if hasNews(s, s.seconds) then return true end
    end
    return false
end

---------------------------------------------------------------------------------------------------
-- App life

local function toBackground(t, quitting)
    if not S.fgStart then return end
    addForeground(t)
    S.state.fg = nil
    S.bgAt = t
    saveState()
    if quitting then return end    -- the app is closing: save only, no send
    if not somethingWaiting() then return end
    local crashWaiting = #S.state.crashes > 0
    if crashWaiting or not S.lastSent or t - S.lastSent >= SEND_GAP or t < S.lastSent then send() end
end

local function toForeground(t)
    if S.fgStart then return end
    local again = S.bgAt and t - S.bgAt >= SESSION_GAP     -- long enough away for a new session
    S.bgAt = nil
    if again then
        countSession(t)
        startSession(t)
    end
    S.fgStart = t
    S.state.fg = { version = S.version, at = t, session = S.session.id }
    saveState()
    if again then send() end
end

local function onSystem(event)
    local ok, err = pcall(function()
        if not S or type(event) ~= "table" then return end
        local t = now()
        if event.type == "applicationSuspend" then
            toBackground(t, false)
        elseif event.type == "applicationExit" then
            toBackground(t, true)
        elseif event.type == "applicationResume" then
            toForeground(t)
        end
    end)
    if not ok then log("system event failed: " .. tostring(err)) end
end

local function onUnhandledError(event)
    local ok, err = pcall(function()
        if not S then return end
        if type(event) ~= "table" then event = {} end
        local t = now()
        local c = newCrash(t, "exception", false, "LuaError", event.errorMessage, cleanStack(event.stackTrace))
        if addCrash(c, t) then send() end
    end)
    if not ok then log("error report failed: " .. tostring(err)) end
    return false    -- leave the app's own error handling as it was
end

-- An Android phone or tablet, by the shorter side of the app's window: a tablet from 600 dp (Android's
-- own line) or 3.5 inches (a 7 inch screen). inches and xDpi, yDpi give its pixels; dpi is the density
-- Android scales by (160 is 1 dp a pixel).
local function androidSize(info)
    local w, h = tonumber(info("androidDisplayWidthInInches")), tonumber(info("androidDisplayHeightInInches"))
    if not w or not h or w <= 0 or h <= 0 then return nil end
    if math.min(w, h) >= 3.5 then return "tablet" end
    local xDpi, yDpi = tonumber(info("androidDisplayXDpi")), tonumber(info("androidDisplayYDpi"))
    local dpi = tonumber(info("androidDisplayApproximateDpi"))
    if xDpi and yDpi and dpi and dpi > 0 and math.min(w * xDpi, h * yDpi) * 160 / dpi >= 600 then
        return "tablet"
    end
    return "phone"
end

-- The protocol's kind of device: phone, tablet, headset, tv, computer or other.
local function typeOf(raw, platform, model, info)
    model = model or ""
    if platform == "quest" then return "headset" end
    if platform == "windows" or platform == "mac" or platform == "linux" then return "computer" end
    if raw == "tvos" or string.find(model, "^Apple ?TV") then return "tv" end
    if platform == "ios" then
        if string.find(model, "^iPad") then return "tablet" end
        if string.find(model, "^iPhone") or string.find(model, "^iPod") then return "phone" end
        return "other"
    end
    if platform == "android" then
        -- Solar2D has no key for Android TV, so by model: Amazon's Fire TVs are AFT..., its tablets KF...
        if string.lower(info("manufacturer") or "") == "amazon" then
            if string.find(model, "^AFT") then return "tv" end
            if string.find(model, "^KF") then return "tablet" end
        end
        if string.find(model, "TV", 1, true) or string.find(model, "^BRAVIA")
            or string.find(model, "^Chromecast") then
            return "tv"
        end
        return androidSize(info) or "other"
    end
    return "other"      -- a browser (it could be on anything), a Switch, something new
end

local function readDevice()
    local function info(key)
        local ok, v = pcall(system.getInfo, key)
        if ok and (type(v) == "string" or type(v) == "number") then
            v = tostring(v)
            if v ~= "" then return v end
        end
        return nil
    end
    local raw = string.lower(info("platform") or "")
    local platform = PLATFORMS[raw] or PLATFORM_NAMES[info("platformName") or ""] or "other"
    local model = info("model")
    if raw == "ios" or raw == "tvos" or platform == "ios" then
        -- "model" is just "iPhone" or "iPad" there; architectureInfo has "iPhone15,2".
        local arch = info("architectureInfo")
        if arch and string.find(arch, "^%a+%d+,%d+$") then model = arch end
    end
    if platform == "android" and model and string.find(model, "Quest", 1, true) then
        platform = "quest"
    end
    local known, deviceType = pcall(typeOf, raw, platform, model, info)
    return platform, info("platformVersion"), model, info("appVersionString"), info("environment"),
        info("targetAppStore"), known and deviceType or "other"
end

-- Where the build is sold, unless the store option says otherwise: what Solar2D's targetAppStore
-- says, else by platform. On a Quest, targetAppStore is Android's build setting, not the Meta store.
local function defaultStore(platform, target)
    if platform == "quest" then return "meta" end
    local fromTarget = TARGET_STORES[string.lower(target or "")]
    if fromTarget then return fromTarget end
    if platform == "ios" or platform == "mac" then return "appstore" end
    if platform == "android" then return "googleplay" end
    return "other"
end

local function start(appId, options)
    if S then
        log("init was already called")
        return true
    end
    if type(options) ~= "table" then options = {} end
    if type(appId) ~= "string" or #appId ~= 24 or not string.find(appId, "^csa_[a-z0-9]+$") then
        say("init needs the ChartScout ID from the Usage & crashes page: csa_ and 20 lowercase letters " ..
            "and digits. ChartScout is off.")
        return false
    end
    if not json or not system or not system.getInfo then
        say("needs Solar2D (json and system). ChartScout is off.")
        return false
    end

    local t = now()
    local platform, osVersion, model, appVersion, environment, target, deviceType = readDevice()
    local baseUrl = DEFAULT_BASE_URL
    if type(options.baseUrl) == "string" and options.baseUrl ~= "" then
        baseUrl = string.gsub(options.baseUrl, "/+$", "")
    end
    if options.appVersion ~= nil then appVersion = tostring(options.appVersion) end
    if not appVersion or appVersion == "" then appVersion = "0" end
    local store = defaultStore(platform, target)
    local storeOption = type(options.store) == "string" and string.lower(options.store) or nil
    if storeOption and STORES[storeOption] then store = storeOption end
    if type(options.onSettingsChanged) == "function" then M.onSettingsChanged = options.onSettingsChanged end
    if type(options.onPromosChanged) == "function" then M.onPromosChanged = options.onPromosChanged end

    S = {
        appId = appId,
        baseUrl = baseUrl,
        debug = options.debug == true,
        version = cut(appVersion, 32),
        platform = platform,
        deviceType = deviceType,
        store = store,
        os = osVersion and cut(osVersion, 32) or nil,
        model = model and cut(model, 64) or nil,
        simulator = environment == "simulator",
        dev = environment == "simulator" or options.dev == true,
        warned = {},
        recent = {},
        trail = {},
    }
    if options.store ~= nil and store ~= storeOption then
        log('store "' .. tostring(options.store) .. '" is not one of appstore, googleplay, amazon, ' ..
            "samsung, meta, steam, other; sending " .. store)
    end
    S.state = loadState()
    if S.dev then SETTINGS = nil end   -- anything read before init came from the real app's file
    loadSettings()      -- settings, promos and links: readable at once, offline too
    local st = S.state

    -- The last run ended in the foreground without a fatal crash on record: the app was killed
    -- (native crash, out of memory, force quit). Not in the Simulator, where relaunching does the same.
    if st.fg and not st.fg.fatal and not S.simulator then
        local c = {
            at = isoTime(st.fg.at or t), version = st.fg.version ~= "" and st.fg.version or S.version,
            kind = "exit", fatal = true, type = "AppExit",
            message = "The app ended while in the foreground", stack = "",
        }
        if st.kidsSafe == false and type(st.fg.trail) == "table" and #st.fg.trail > 0 then
            c.trail = st.fg.trail
        end
        if st.kidsSafe == false then c.session = st.fg.session end
        addCrash(c, t, true)
    end

    if not st.firstDay then
        st.firstDay = dayOf(t)
        st.newDone = false
    end
    countSession(t)
    startSession(t)
    st.fg = { version = S.version, at = t, session = S.session.id }
    S.fgStart = t

    if not hooked and Runtime and Runtime.addEventListener then
        Runtime:addEventListener("system", onSystem)
        Runtime:addEventListener("unhandledError", onUnhandledError)
        hooked = true
    end

    saveState()
    log("started: " .. S.platform .. ", " .. S.deviceType .. ", " .. S.store .. ", app " .. S.version ..
        ", " .. S.baseUrl .. (S.dev and " (dev: not counted as usage)" or ""))
    send()
    return true
end

local function track(name)
    if not S then
        log("track before init is ignored")
        return
    end
    local clean = cleanName(name)
    if not clean then return end
    if clean ~= name then log('event name "' .. tostring(name) .. '" sent as "' .. clean .. '"') end
    local t = now()
    countEvent(usageFor(dayOf(t)), clean)
    listEvent(clean, t)
    if S.state.kidsSafe == false then
        S.trail[#S.trail + 1] = clean
        if #S.trail > MAX_TRAIL then table.remove(S.trail, 1) end
    end
    saveSoon()
end

local function reportError(err, fatal, stack)
    if not S then
        log("reportError before init is ignored")
        return
    end
    local typeName, message = "LuaError", nil
    if type(err) == "table" then
        if err.type ~= nil then typeName = tostring(err.type) end
        if err.message ~= nil then
            message = tostring(err.message)
        elseif err[1] ~= nil then
            message = tostring(err[1])
        else
            message = "error"
        end
        if type(err.stack) == "string" then stack = err.stack end
    else
        message = tostring(err)
    end
    local t = now()
    local c = newCrash(t, "error", fatal == true, typeName, message, cleanStack(stack))
    if addCrash(c, t) and c.fatal then send() end    -- a fatal error goes at once; others with the next send
end

local function setting(key)
    local values = loadSettings().values
    if type(values) == "table" and key ~= nil then return values[key] end
    return nil
end

---------------------------------------------------------------------------------------------------
-- Cross-promotion

local function countPromoCall(id, field, callName)
    if not S then
        log(callName .. " before init is ignored")
        return
    end
    local clean = cleanPromoId(id)
    if not clean then
        log(callName .. " needs the promo's id (1 to " .. MAX_PROMO_ID .. " characters)")
        return
    end
    if countPromo(usageFor(dayOf(now())), clean, field) then saveSoon() end
end

-- A number from 0 up to (not including) 1, from the SDK's own generator (Park and Miller's): picks
-- vary from run to run whether or not the app seeds math.random, and its sequence is left alone.
local function nextRandom()
    if not seed then
        local clock = math.floor((tonumber(os.clock()) or 0) * 1000)
        seed = (now() + clock) % 2147483646 + 1
        for _ = 1, 5 do seed = (seed * 16807) % 2147483647 end    -- spreads seeds a second apart
    end
    seed = (seed * 16807) % 2147483647
    return (seed - 1) / 2147483646
end

-- One stored promo at random by weight (weights of 0 or less never), or nil when there are none.
local function pick(random)
    local promos = loadSettings().promos
    local total = 0
    for i = 1, #promos do
        if promos[i].weight > 0 then total = total + promos[i].weight end
    end
    if not (total > 0) then return nil end
    local r = nil
    if type(random) == "function" then r = tonumber(random()) end
    if not r or r ~= r then r = nextRandom() end
    local x = r * total
    local chosen = nil
    for i = 1, #promos do
        local w = promos[i].weight
        if w > 0 then
            chosen = promos[i]
            if x < w then break end
            x = x - w
        end
    end
    return copy(chosen)
end

-- The image scale for this screen: 4 at 3 or more pixels per content unit, 2 at 1.5 or more, else 1.
-- display.pixelWidth is in portrait while the content size follows the orientation, so the short
-- sides are compared.
local function screenScale()
    if type(display) ~= "table" then return 1 end
    local pw, ph = tonumber(display.pixelWidth), tonumber(display.pixelHeight)
    local cw, ch = tonumber(display.contentWidth), tonumber(display.contentHeight)
    if not pw or not cw or cw <= 0 then return 1 end
    local ratio = pw / cw
    if ph and ch and ch > 0 then ratio = math.min(pw, ph) / math.min(cw, ch) end
    if ratio >= 3 then return 4 end
    if ratio >= 1.5 then return 2 end
    return 1
end

-- The promo's image for the scale: that one, else the smallest larger one, else the largest smaller.
local function imageUrl(promo, scale)
    if type(promo) ~= "table" or type(promo.images) ~= "table" then return nil end
    scale = tonumber(scale) or screenScale()
    local above, aboveScale, below, belowScale = nil, nil, nil, nil
    for k, url in pairs(promo.images) do
        local s = tonumber(k)
        if s and type(url) == "string" and url ~= "" then
            if s == scale then return url end
            if s > scale and (not aboveScale or s < aboveScale) then above, aboveScale = url, s end
            if s < scale and (not belowScale or s > belowScale) then below, belowScale = url, s end
        end
    end
    return above or below
end

-- An image address never changes what it holds (its "v" changes instead), so the file is named by it.
local function imageFileName(url)
    local path = string.match(url, "^[^?#]*")
    local ext = string.lower(string.match(path, "%.(%w+)$") or "")
    if not IMAGE_TYPES[ext] then ext = "png" end
    local a, b = hashPair(url)
    return string.format("chartscout_promo_%08x%08x.%s", a, b, ext)
end

local function cachePath(name)
    local ok, path = pcall(system.pathForFile, name, system.CachesDirectory)
    if ok and type(path) == "string" then return path end
    return nil
end

-- Calls answer(filename, baseDir) once the image is in the Caches directory, or answer(nil).
local function loadImage(promo, scale, answer)
    local url = imageUrl(promo, scale)
    if not url or not system or not system.pathForFile or not system.CachesDirectory then
        return answer(nil)
    end
    local dir = system.CachesDirectory
    local name = imageFileName(url)
    local path = cachePath(name)
    if not path then return answer(nil) end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return answer(name, dir)
    end
    if downloads[name] then           -- already on its way: wait for that download
        local list = downloads[name]
        list[#list + 1] = answer
        return
    end
    if not network or not network.download then return answer(nil) end

    local part = name .. ".part"      -- renamed when complete, so a cut-short download is never used
    downloads[name] = { answer }
    local function finish(saved)
        local list = downloads[name]
        downloads[name] = nil
        if not list then return end
        for i = 1, #list do
            if saved then list[i](name, dir) else list[i](nil) end
        end
    end
    local function onDownload(event)
        local ok, err = pcall(function()
            if type(event) ~= "table" then event = {} end
            if event.phase and event.phase ~= "ended" then return end
            local status = 0
            if not event.isError then status = tonumber(event.status) or 0 end
            local partPath = cachePath(part)
            local saved = false
            if status >= 200 and status < 300 and partPath then
                saved = os.rename(partPath, path) and true or false
                if not saved then
                    os.remove(path)            -- some systems won't rename over a file
                    saved = os.rename(partPath, path) and true or false
                end
            end
            if not saved then
                if partPath then os.remove(partPath) end
                log("promo image not downloaded (" .. status .. "): " .. url)
            end
            finish(saved)
        end)
        if not ok then
            log("promo image failed: " .. tostring(err))
            finish(false)
        end
    end
    local ok, err = pcall(network.download, url, "GET", onDownload, { timeout = DOWNLOAD_TIMEOUT }, part, dir)
    if not ok then
        downloads[name] = nil
        log("could not download a promo image: " .. tostring(err))
        answer(nil)
    end
end

---------------------------------------------------------------------------------------------------
-- Public calls

-- Starts the SDK. options: baseUrl (default "https://chartscout.com"), debug (true to log),
-- dev (true for a development build: ChartScout answers but doesn't count its usage or crashes;
-- always on in the Simulator), appVersion (rarely needed; default system.getInfo("appVersionString")),
-- store (where this build is sold: appstore, googleplay, amazon, samsung, meta, steam or other;
-- default from targetAppStore, else appstore on iOS and macOS, googleplay on Android, meta on Quest,
-- other elsewhere), onSettingsChanged and onPromosChanged (the same as setting them on the module).
-- Returns true when running.
function M.init(appId, options)
    local ok, result = pcall(start, appId, options)
    if not ok then
        S = nil
        say("init failed: " .. tostring(result))
        return false
    end
    return result
end

-- Counts one of the app's own events, e.g. chartscout.track("level_complete"), and lists it in the
-- session with its time.
function M.track(name)
    local ok, err = pcall(track, name)
    if not ok then log("track failed: " .. tostring(err)) end
end

-- Reports a handled error (kind "error"). err: a message, or a table { type =, message =, stack = }.
-- fatal: true when the app is about to close because of it (it is then sent at once).
function M.reportError(err, fatal)
    local stack = nil
    if type(debug) == "table" and type(debug.traceback) == "function" then
        stack = debug.traceback("", 2)    -- from the caller of reportError
    end
    local ok, e = pcall(reportError, err, fatal, stack)
    if not ok then log("reportError failed: " .. tostring(e)) end
end

-- A remote setting, or the fallback when there is none (or it has another type).
function M.getBool(key, fallback)
    local ok, v = pcall(setting, key)
    if ok and type(v) == "boolean" then return v end
    return fallback
end

function M.getNumber(key, fallback)
    local ok, v = pcall(setting, key)
    if ok and type(v) == "number" then return v end
    return fallback
end

function M.getString(key, fallback)
    local ok, v = pcall(setting, key)
    if ok and type(v) == "string" then return v end
    return fallback
end

-- The JSON text of a setting (decode it with json.decode), or nil when there is none.
function M.getJson(key)
    local ok, text = pcall(function()
        local v = setting(key)
        if v == nil or not json then return nil end
        return json.encode(v)
    end)
    if ok and type(text) == "string" then return text end
    return nil
end

-- Sends what is waiting now (rarely needed).
function M.flush()
    local ok, err = pcall(function()
        if not S then return end
        if S.fgStart then
            local t = now()
            addForeground(t)
            S.fgStart = t
        end
        saveState()
        send()
    end)
    if not ok then log("flush failed: " .. tostring(err)) end
end

-- This app's promos for its store (a list, maybe empty), kept on the device from the last answer.
-- Each: { id =, url =, weight =, width =, height =, images = { ["1"] =, ["2"] =, ["4"] = } }
-- (width and height in content units at scale 1; images has the scales there are).
function M.getPromos()
    local ok, list = pcall(function() return copy(loadSettings().promos) end)
    if ok and type(list) == "table" then return list end
    return {}
end

-- One promo at random by weight, or nil when there are none. random: optional, a function giving
-- a number from 0 up to 1 (default: the SDK's own generator; math.random is left alone).
function M.pickPromo(random)
    local ok, promo = pcall(pick, random)
    if ok and type(promo) == "table" then return promo end
    return nil
end

-- The promo's image address for a scale (1, 2 or 4; default: the screen's), or the nearest one
-- there is: the next larger, else the largest smaller. nil when there is none.
function M.promoImageUrl(promo, scale)
    local ok, url = pcall(imageUrl, promo, scale)
    if ok and type(url) == "string" then return url end
    return nil
end

-- Downloads the promo's image (see promoImageUrl) into system.CachesDirectory once, then calls
-- listener(filename, baseDir), at once when it is already there; listener(nil) when it can't:
--   display.newImageRect(filename, baseDir, promo.width, promo.height)
function M.loadPromoImage(promo, listener, scale)
    local done = false
    local function answer(filename, baseDir)
        if done then return end
        done = true
        if type(listener) ~= "function" then return end
        local ok, err = pcall(listener, filename, baseDir)
        if not ok then say("loadPromoImage listener failed: " .. tostring(err)) end
    end
    local ok, err = pcall(loadImage, promo, scale, answer)
    if not ok then
        log("loadPromoImage failed: " .. tostring(err))
        answer(nil)
    end
end

-- Counts that a promo was put on screen: once each time it appears. id: the promo's id (or the promo).
function M.promoShown(id)
    local ok, err = pcall(countPromoCall, id, "shown", "promoShown")
    if not ok then log("promoShown failed: " .. tostring(err)) end
end

-- Counts that a promo's link was opened. The SDK never opens it: in a kids app, run your parental
-- gate first, then system.openURL(promo.url), then promoTapped(promo.id).
function M.promoTapped(id)
    local ok, err = pcall(countPromoCall, id, "taps", "promoTapped")
    if not ok then log("promoTapped failed: " .. tostring(err)) end
end

-- One of the app's links for its store ("rateThisAppURL", "moreURL", "privacyPolicy"...), or nil.
function M.getLink(name)
    local ok, url = pcall(function()
        if name == nil then return nil end
        return loadSettings().links[name]
    end)
    if ok and type(url) == "string" then return url end
    return nil
end

return M
