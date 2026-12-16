-- A fake Solar2D for the tests: json, network, system, Runtime, timer and display, plus a clock the
-- tests move by hand and files kept in memory. env.launch() loads a fresh copy of chartscout.lua, as
-- a new run of the app; the files and the clock carry over, like on a real device.

local env = {}

env.APP_ID = "csa_k3v9q2m8x4w7r1t6p5z0"
env.STATE = "/docs/chartscout_state.json"
env.SETTINGS = "/docs/chartscout_settings.json"
env.CACHES = "/caches/"

env.json = require("json")
package.loaded.json = env.json

---------------------------------------------------------------------------------------------------
-- Dates (UTC)

local function daysFromCivil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

local function civilFromDays(days)
    local z = days + 719468
    local era = math.floor(z / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m
    if mp < 10 then m = mp + 3 else m = mp - 9 end
    if m <= 2 then y = y + 1 end
    return y, m, d
end

function env.utc(y, m, d, hh, mm, ss)
    return daysFromCivil(y, m, d) * 86400 + (hh or 0) * 3600 + (mm or 0) * 60 + (ss or 0)
end

-- The clock: os.time() returns env.now.
local realTime, realDate = os.time, os.date
env.now = 0
os.time = function(t)
    if t == nil then return env.now end
    return realTime(t)
end

-- Some interpreters (fengari) ignore the "!" (UTC) in os.date; give them a UTC os.date.
local nativeUtc = false
do
    local ok, h = pcall(realDate, "!%Y-%m-%d %H", 0)
    nativeUtc = ok and h == "1970-01-01 00"
end
if not nativeUtc then
    os.date = function(format, t)
        format = format or "%c"
        if string.sub(format, 1, 1) ~= "!" then return realDate(format, t) end
        t = math.floor(t or env.now)
        local days = math.floor(t / 86400)
        local secs = t - days * 86400
        local y, m, d = civilFromDays(days)
        local f = {
            year = y, month = m, day = d,
            hour = math.floor(secs / 3600), min = math.floor(secs / 60) % 60, sec = secs % 60,
            wday = (days + 4) % 7 + 1, isdst = false,
        }
        format = string.sub(format, 2)
        if format == "*t" then return f end
        return (string.gsub(format, "%%(.)", function(c)
            if c == "Y" then return string.format("%04d", f.year) end
            if c == "m" then return string.format("%02d", f.month) end
            if c == "d" then return string.format("%02d", f.day) end
            if c == "H" then return string.format("%02d", f.hour) end
            if c == "M" then return string.format("%02d", f.min) end
            if c == "S" then return string.format("%02d", f.sec) end
            if c == "%" then return "%" end
            error("os.date stub: no %" .. c)
        end))
    end
end

---------------------------------------------------------------------------------------------------
-- Files in memory (io.open, os.remove, os.rename)

env.files = {}

io.open = function(path, mode)
    mode = mode or "r"
    if string.find(mode, "r") then
        local content = env.files[path]
        if content == nil then return nil, path .. ": No such file or directory" end
        return {
            read = function() return content end,
            close = function() return true end,
        }
    end
    if env.failWrites then return nil, path .. ": disk full" end
    local buffer = {}
    return {
        write = function(self, ...)
            for i = 1, select("#", ...) do buffer[#buffer + 1] = tostring((select(i, ...))) end
            return true
        end,
        flush = function() return true end,
        close = function()
            env.files[path] = table.concat(buffer)
            return true
        end,
    }
end

os.remove = function(path)
    if env.files[path] == nil then return nil, path .. ": No such file or directory" end
    env.files[path] = nil
    return true
end

os.rename = function(from, to)
    if env.files[from] == nil then return nil, from .. ": No such file or directory" end
    if env.renameRefusesExisting and env.files[to] ~= nil then return nil, to .. ": File exists" end
    env.files[to] = env.files[from]
    env.files[from] = nil
    return true
end

function env.state()
    local text = env.files[env.STATE]
    if not text then return nil end
    return env.json.decode(text)
end

---------------------------------------------------------------------------------------------------
-- print (kept for the tests to look at)

env.realPrint = print
env.printed = {}
print = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    env.printed[#env.printed + 1] = table.concat(parts, "\t")
    if env.echo then env.realPrint(...) end
end

function env.printedMatching(pattern)
    local n = 0
    for i = 1, #env.printed do
        if string.find(env.printed[i], pattern) then n = n + 1 end
    end
    return n
end

---------------------------------------------------------------------------------------------------
-- network

env.requests = {}
network = {}

function network.request(url, method, listener, params)
    if env.networkThrows then error("network is broken") end
    local r = { url = url, method = method, listener = listener, params = params }
    r.body = params and params.body
    r.data = env.json.decode(r.body)
    env.requests[#env.requests + 1] = r
    return #env.requests
end

function env.last()
    return env.requests[#env.requests]
end

-- Answers a request: status and a table (sent as JSON) or text.
function env.respond(r, status, answer)
    local text = answer
    if type(answer) == "table" then text = env.json.encode(answer) end
    r.listener({ name = "networkRequest", phase = "ended", isError = false, status = status, response = text or "" })
end

-- Answers 200 { ok = true, kidsSafe = true } plus any fields given.
function env.ok(r, fields)
    local answer = { ok = true, kidsSafe = true }
    for k, v in pairs(fields or {}) do answer[k] = v end
    env.respond(r, 200, answer)
end

function env.offline(r)
    r.listener({ name = "networkRequest", phase = "ended", isError = true, status = -1, response = "" })
end

-- network.download(url, method, listener [, params], filename [, baseDirectory])
env.downloads = {}

function network.download(url, method, listener, params, filename, baseDir)
    if env.networkThrows then error("network is broken") end
    if type(params) ~= "table" then
        params, filename, baseDir = nil, params, filename
    end
    local d = { url = url, method = method, listener = listener, params = params,
        filename = filename, baseDir = baseDir or system.DocumentsDirectory }
    env.downloads[#env.downloads + 1] = d
    return d
end

-- Ends a download. Like Solar2D, the response body is written to the file whatever the status;
-- isError (no network) writes nothing.
function env.finishDownload(d, status, isError)
    if not isError then
        env.files[system.pathForFile(d.filename, d.baseDir)] = "image from " .. d.url
    end
    d.listener({
        name = "networkRequest", phase = "ended", isError = isError == true,
        status = isError and -1 or status,
        response = { filename = d.filename, baseDirectory = d.baseDir },
    })
end

---------------------------------------------------------------------------------------------------
-- system

system = { DocumentsDirectory = "DocumentsDirectory", CachesDirectory = "CachesDirectory" }

function system.getInfo(key)
    return env.info[key]
end

function system.pathForFile(name, base)
    if base == system.CachesDirectory then return env.CACHES .. name end
    if base ~= system.DocumentsDirectory then return nil end
    return "/docs/" .. name
end

---------------------------------------------------------------------------------------------------
-- Runtime

Runtime = { listeners = {} }

function Runtime:addEventListener(name, listener)
    self.listeners[name] = self.listeners[name] or {}
    table.insert(self.listeners[name], listener)
    return true
end

-- Calls every listener (as Solar2D does) and returns what each returned.
function env.dispatch(event)
    local results = {}
    for _, listener in ipairs(Runtime.listeners[event.name] or {}) do
        results[#results + 1] = listener(event)
    end
    return results
end

function env.suspend() env.dispatch({ name = "system", type = "applicationSuspend" }) end
function env.resume() env.dispatch({ name = "system", type = "applicationResume" }) end
function env.quit() env.dispatch({ name = "system", type = "applicationExit" }) end

function env.luaError(message, stack)
    return env.dispatch({ name = "unhandledError", errorMessage = message, stackTrace = stack })
end

---------------------------------------------------------------------------------------------------
-- timer

timer = {}
env.timers = {}

function timer.performWithDelay(delay, listener)
    local handle = { delay = delay, listener = listener }
    env.timers[#env.timers + 1] = handle
    return handle
end

function timer.cancel(handle)
    handle.cancelled = true
end

function env.runTimers()
    local list = env.timers
    env.timers = {}
    for _, handle in ipairs(list) do
        if not handle.cancelled then handle.listener({ name = "timer" }) end
    end
end

---------------------------------------------------------------------------------------------------
-- Runs of the app

function env.advance(seconds)
    env.now = env.now + seconds
end

-- A new run of the app: a fresh chartscout module, init called. Files and clock carry over.
function env.launch(options, appId)
    env.requests = {}
    env.downloads = {}
    env.timers = {}
    Runtime.listeners = {}
    package.loaded.chartscout = nil
    env.cs = require("chartscout")
    env.started = env.cs.init(appId or env.APP_ID, options)
    return env.cs
end

-- A fresh module without init (for calls made before init).
function env.load()
    env.requests = {}
    env.downloads = {}
    env.timers = {}
    Runtime.listeners = {}
    package.loaded.chartscout = nil
    env.cs = require("chartscout")
    return env.cs
end

-- A new install on a new device.
function env.reset()
    env.files = {}
    env.requests = {}
    env.downloads = {}
    env.timers = {}
    env.printed = {}
    display = nil       -- tests that need the screen size set it
    env.failWrites = false
    env.networkThrows = false
    env.renameRefusesExisting = false
    Runtime.listeners = {}
    env.info = {
        platform = "android",
        platformVersion = "14",
        model = "Pixel 8",
        appVersionString = "1.4.2",
        environment = "device",
        manufacturer = "Google",
        androidDisplayWidthInInches = 2.55,     -- 1080 x 2400 pixels
        androidDisplayHeightInInches = 5.67,
        androidDisplayXDpi = 423,
        androidDisplayYDpi = 423,
        androidDisplayApproximateDpi = 420,
    }
    env.now = env.utc(2026, 12, 9, 12, 0, 0)    -- a Wednesday
    package.loaded.chartscout = nil
    env.cs = nil
end

return env
