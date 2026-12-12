--[[
ChartScout SDK for Solar2D (formerly Corona SDK), version 1.0.0

Usage counts, crash reports and remote settings for your app, with no identifiers:
no device ID, no advertising ID, no user ID, and no IP address kept.

    local chartscout = require("chartscout")
    chartscout.init("csa_k3v9q2m8x4w7r1t6p5z0")   -- your app ID from ChartScout

See README.md for the rest. Follows the ChartScout SDK protocol, version 1.
Lua 5.1. Every public call catches its own errors, so the SDK never breaks the app.

MIT License. Copyright (c) 2026 Eggroll Games, LLC.
]]

local M = {}

M.VERSION = "1.0.0"

-- Set to a function to hear when new remote settings arrive and differ from the stored ones:
--   chartscout.onSettingsChanged = function(settings) ... end
M.onSettingsChanged = nil

local hasJson, json = pcall(require, "json")
if not hasJson then json = nil end

local SDK_NAME = "solar2d/" .. M.VERSION
local STATE_FILE = "chartscout_state.json"
local SETTINGS_FILE = "chartscout_settings.json"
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
local MAX_BODY = 64000         -- bytes of JSON per request (the limit is 64 KB)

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

local S = nil           -- the running SDK, set by init
local SETTINGS = nil    -- { rev = number or nil, values = table }, loaded on first use
local hooked = false    -- Runtime listeners added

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
    p[#p + 1] = "}"
    return table.concat(p)
end

local function encodeCrash(c, withTrail)
    local p = {
        '{"at":', jstr(c.at), ',"version":', jstr(c.version), ',"kind":', jstr(c.kind),
        ',"fatal":', c.fatal and "true" or "false", ',"type":', jstr(c.type),
        ',"message":', jstr(c.message), ',"stack":', jstr(c.stack),
    }
    if withTrail and type(c.trail) == "table" and #c.trail > 0 then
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
    if S.os then
        p[#p + 1] = ',"os":'
        p[#p + 1] = jstr(S.os)
    end
    if S.model and not kidsSafe then
        p[#p + 1] = ',"model":'
        p[#p + 1] = jstr(S.model)
    end
    p[#p + 1] = "}"
    return table.concat(p)
end

local function assemble(head, usageText, nU, crashText, nC)
    local p = { head }
    if nU > 0 then
        local items = {}
        for i = 1, nU do items[i] = usageText[i] end
        p[#p + 1] = ',"usage":[' .. table.concat(items, ",") .. "]"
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

local function loadSettings()
    if SETTINGS then return SETTINGS end
    local stored = readJson(SETTINGS_FILE)
    SETTINGS = { values = {} }
    if type(stored) == "table" and type(stored.settings) == "table" then
        SETTINGS.values = stored.settings
        SETTINGS.rev = tonumber(stored.rev)
    end
    return SETTINGS
end

local function num(v, fallback)
    v = tonumber(v)
    if not v or v ~= v then return fallback end
    return v
end

local function loadState()
    local st = readJson(STATE_FILE)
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
        crashes = {},
    }
    if st.kidsSafe == false then clean.kidsSafe = false elseif st.kidsSafe == true then clean.kidsSafe = true end
    if type(st.fg) == "table" then
        clean.fg = {
            version = cut(st.fg.version, 32),
            at = num(st.fg.at, nil),
            fatal = st.fg.fatal == true,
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
                    sessions = num(u.sessions, 0), seconds = num(u.seconds, 0), events = {},
                }
                if type(u.events) == "table" then
                    for name, n in pairs(u.events) do
                        if type(name) == "string" and tonumber(n) then e.events[name] = tonumber(n) end
                    end
                end
                clean.usage[#clean.usage + 1] = e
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
                }
            end
        end
    end
    return clean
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
    if not writeJson(STATE_FILE, st) then log("could not write " .. STATE_FILE) end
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
            sessions = 0, seconds = 0, events = {},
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

-- Adds the foreground time since S.fgStart, split by UTC day.
local function addForeground(t)
    local from = S.fgStart
    S.fgStart = nil
    if not from or t <= from then return end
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

---------------------------------------------------------------------------------------------------
-- Crashes

local function newCrash(t, kind, fatal, typeName, message, stack)
    local c = {
        at = isoTime(t), version = S.version, kind = kind, fatal = fatal == true,
        type = cut(typeName or "LuaError", 120), message = cut(message, 500), stack = cut(stack, 8000),
    }
    if S.state.kidsSafe == false and #S.trail > 0 then c.trail = copy(S.trail) end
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
    local events = {}
    for k, v in pairs(u.events) do events[k] = v end
    return {
        id = u.id, day = u.day, version = u.version,
        active = u.active, week = u.week, month = u.month, new = u.new, age = u.age,
        sessions = u.sessions, seconds = math.min(DAY, u.seconds), events = events,
    }
end

-- The request body (oldest first, within every limit) and what it carries.
local function prepare()
    local st = S.state
    local kidsSafe = st.kidsSafe ~= false
    local maxItems = S.maxItems or (MAX_CRASHES_PER_REQUEST + MAX_USAGE_PER_REQUEST)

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

    local req = { usage = {}, crashIds = {}, items = nU + nC, leftover = nU < #st.usage or nC < #st.crashes }
    for i = 1, nU do req.usage[i] = usage[i] end
    for i = 1, nC do req.crashIds[i] = crashes[i].id end
    return body, req
end

-- Removes what a request carried: crashes by ID, usage by taking away the counts that were sent
-- (counts added while the request was on its way stay).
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
                if s.active == 1 then
                    e.active = 0
                    e.age = nil
                end
                if s.week == 1 then e.week = 0 end
                if s.month == 1 then e.month = 0 end
                if s.new == 1 then e.new = 0 end
                if e.active == 0 and e.week == 0 and e.month == 0 and e.new == 0
                    and e.sessions == 0 and e.seconds == 0 and next(e.events) == nil then
                    table.remove(st.usage, j)
                end
                break
            end
        end
    end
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
            for i = 1, #st.crashes do st.crashes[i].trail = nil end
        end
    end
    if type(answer.settings) == "table" then
        local stored = loadSettings()
        local rev = tonumber(answer.settingsRev)
        local changed = not same(answer.settings, stored.values)
        if changed or rev ~= stored.rev then
            SETTINGS = { rev = rev, values = answer.settings }
            if not writeJson(SETTINGS_FILE, { rev = rev, settings = answer.settings }) then
                log("could not write " .. SETTINGS_FILE)
            end
        end
        if changed then
            log("new remote settings")
            notifySettings(answer.settings)
        end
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
        warnOnce("404", "ChartScout doesn't know the app ID " .. S.appId ..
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

    local body, req = prepare()
    req.at = t
    S.inflight = req
    S.again = false
    log("sending " .. #req.usage .. " usage, " .. #req.crashIds .. " crashes, " .. #body .. " bytes")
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
    return #S.state.usage > 0 or #S.state.crashes > 0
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
    S.fgStart = t
    S.state.fg = { version = S.version, at = t }
    if S.bgAt and t - S.bgAt >= SESSION_GAP then countSession(t) end
    S.bgAt = nil
    saveState()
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
    return platform, info("platformVersion"), model, info("appVersionString"), info("environment")
end

local function start(appId, options)
    if S then
        log("init was already called")
        return true
    end
    if type(options) ~= "table" then options = {} end
    if type(appId) ~= "string" or #appId ~= 24 or not string.find(appId, "^csa_[a-z0-9]+$") then
        say("init needs the app ID from the Usage & crashes page: csa_ and 20 lowercase letters " ..
            "and digits. ChartScout is off.")
        return false
    end
    if not json or not system or not system.getInfo then
        say("needs Solar2D (json and system). ChartScout is off.")
        return false
    end

    local t = now()
    local platform, osVersion, model, appVersion, environment = readDevice()
    local baseUrl = DEFAULT_BASE_URL
    if type(options.baseUrl) == "string" and options.baseUrl ~= "" then
        baseUrl = string.gsub(options.baseUrl, "/+$", "")
    end
    if options.appVersion ~= nil then appVersion = tostring(options.appVersion) end
    if not appVersion or appVersion == "" then appVersion = "0" end

    S = {
        appId = appId,
        baseUrl = baseUrl,
        debug = options.debug == true,
        version = cut(appVersion, 32),
        platform = platform,
        os = osVersion and cut(osVersion, 32) or nil,
        model = model and cut(model, 64) or nil,
        simulator = environment == "simulator",
        dev = environment == "simulator" or options.dev == true,
        warned = {},
        recent = {},
        trail = {},
    }
    S.state = loadState()
    loadSettings()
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
        addCrash(c, t, true)
    end

    if not st.firstDay then
        st.firstDay = dayOf(t)
        st.newDone = false
    end
    st.fg = { version = S.version, at = t }
    S.fgStart = t
    countSession(t)

    if not hooked and Runtime and Runtime.addEventListener then
        Runtime:addEventListener("system", onSystem)
        Runtime:addEventListener("unhandledError", onUnhandledError)
        hooked = true
    end

    saveState()
    log("started: " .. S.platform .. ", app " .. S.version .. ", " .. S.baseUrl ..
        (S.dev and " (dev: not counted as usage)" or ""))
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
    countEvent(usageFor(dayOf(now())), clean)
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
-- Public calls

-- Starts the SDK. options: baseUrl (default "https://chartscout.com"), debug (true to log),
-- dev (true for a development build: ChartScout answers but doesn't count its usage or crashes;
-- always on in the Simulator), appVersion (rarely needed; default system.getInfo("appVersionString")).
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

-- Counts one of the app's own events, e.g. chartscout.track("level_complete").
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

return M
