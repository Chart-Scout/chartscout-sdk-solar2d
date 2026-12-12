-- Tests for chartscout.lua against the fake Solar2D in stubs.lua.
-- Run from the repository root: node tests/run.js (see README.md), or with any Lua 5.1+:
--   lua tests/test_chartscout.lua

package.path = "./?.lua;./tests/?.lua;" .. package.path

local env = require("stubs")

local passed, failed = 0, 0

local function test(name, fn)
    env.reset()
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        env.realPrint("ok    " .. name)
    else
        failed = failed + 1
        env.realPrint("FAIL  " .. name .. "\n      " .. tostring(err))
    end
end

local function show(v)
    if type(v) == "table" then return env.json.encode(v) end
    if type(v) == "string" then return string.format("%q", v) end
    return tostring(v)
end

local function eq(actual, expected, what)
    local same = actual == expected
    if not same and type(actual) == "table" and type(expected) == "table" then
        same = env.json.encode(actual) == env.json.encode(expected)
    end
    if not same then
        error((what or "value") .. ": expected " .. show(expected) .. ", got " .. show(actual), 2)
    end
end

local function check(cond, what)
    if not cond then error(what or "check failed", 2) end
end

local function count(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
end

local function usageOf(r)
    return (r.data and r.data.usage) or {}
end

local function crashesOf(r)
    return (r.data and r.data.crashes) or {}
end

local DAY = 86400

---------------------------------------------------------------------------------------------------
-- The request

test("first start sends one request in the protocol's shape", function()
    env.launch()
    eq(env.started, true, "init result")
    eq(#env.requests, 1, "requests")
    local r = env.requests[1]
    eq(r.url, "https://chartscout.com/sdk/v1/send", "url")
    eq(r.method, "POST", "method")
    eq(r.params.headers["Content-Type"], "application/json", "content type")
    eq(r.params.timeout, 15, "timeout")
    eq(r.body, '{"appId":"csa_k3v9q2m8x4w7r1t6p5z0","sdk":"solar2d/1.1.0","app":{"version":"1.4.2"},' ..
        '"device":{"platform":"android","os":"14"},"store":"googleplay","usage":[{"day":"2026-12-09","version":"1.4.2",' ..
        '"active":1,"week":1,"month":1,"new":1,"age":0,"sessions":1,"seconds":0}]}', "body")
end)

test("dev: sent from the Simulator and with the dev option, not otherwise", function()
    env.launch()
    eq(env.requests[1].data.dev, nil, "a device build")
    check(not string.find(env.requests[1].body, '"dev"', 1, true), "no dev key")
    env.launch({ dev = true })
    eq(env.requests[1].data.dev, true, "the dev option")
    check(string.find(env.requests[1].body, '^{"appId":"csa_k3v9q2m8x4w7r1t6p5z0","sdk":"solar2d/1.1.0","dev":true,'),
        "top-level field: " .. env.requests[1].body)

    env.reset()
    env.info.environment = "simulator"
    local cs = env.launch()
    eq(env.requests[1].data.dev, true, "the Simulator")
    env.ok(env.requests[1], { settings = { max_hints = 4 } })
    eq(cs.getNumber("max_hints", 0), 4, "settings still arrive")
    env.luaError("boom", "main.lua:1")
    eq(env.last().data.dev, true, "on every request")
    env.launch({ dev = false })
    eq(env.requests[1].data.dev, true, "the Simulator is always dev")
end)

test("development runs keep their own files, apart from the real app's", function()
    -- A real run: the device's install and today's flags are the real app's.
    env.launch()
    env.ok(env.requests[1], { settings = { max_hints = 4 } })
    local real = env.files[env.STATE]
    check(real ~= nil, "the real run saved its state")

    -- A development build on the same device never reads or writes the real files.
    env.launch({ dev = true })
    eq(env.requests[1].data.usage[1].new, 1, "a dev run starts as its own install")
    env.ok(env.requests[1], { settings = { max_hints = 9 } })
    check(env.files["/docs/chartscout_dev_state.json"] ~= nil, "dev state in its own file")
    check(env.files["/docs/chartscout_dev_settings.json"] ~= nil, "dev settings in their own file")
    eq(env.files[env.STATE], real, "the real state is untouched")

    -- The next real run still has its own settings, not the dev run's.
    local cs = env.launch()
    eq(cs.getNumber("max_hints", 0), 4, "real settings")
end)

test("baseUrl option, with or without a trailing slash", function()
    env.launch({ baseUrl = "http://localhost:8787/" })
    eq(env.last().url, "http://localhost:8787/sdk/v1/send", "url")
end)

test("events and crashes in the body", function()
    local cs = env.launch()
    env.ok(env.requests[1], { kidsSafe = false })
    cs.track("level_complete")
    cs.track("level_complete")
    cs.track("store_opened")
    cs.reportError({ type = "StoreError", message = 'Line one\n"quoted"', stack = "Store.buy (store.lua:10)\nmain.lua:3" })
    env.advance(30)
    cs.flush()
    local r = env.last()
    eq(#env.requests, 2, "requests")
    local u = usageOf(r)[1]
    eq(u.events, { level_complete = 2, store_opened = 1 }, "events")
    eq(u.seconds, 30, "seconds")
    eq(u.active, 0, "active")
    eq(u.age, nil, "age only with active 1")
    local c = crashesOf(r)[1]
    eq(c.kind, "error", "kind")
    eq(c.fatal, false, "fatal")
    eq(c.type, "StoreError", "type")
    eq(c.message, 'Line one\n"quoted"', "message survives JSON escaping")
    eq(c.stack, "Store.buy (store.lua:10)\nmain.lua:3", "stack")
    eq(c.version, "1.4.2", "version")
    eq(c.at, "2026-12-09T12:00:00Z", "at")
    eq(c.trail, { "level_complete", "level_complete", "store_opened" }, "trail")
end)

test("kids-safe until ChartScout says otherwise: no model, no trail", function()
    local cs = env.launch()
    cs.track("level_start")
    env.luaError("main.lua:1: boom", "stack traceback:\n\tmain.lua:1: in main chunk")
    -- the start request is still on its way; the crash waits for it
    env.ok(env.requests[1], { kidsSafe = true })
    local r = env.last()
    eq(#env.requests, 2, "the crash followed the start request")
    eq(r.data.device.model, nil, "model")
    eq(crashesOf(r)[1].trail, nil, "trail")
end)

test("not kids-safe: model and trail (last 20 events, oldest first)", function()
    local cs = env.launch()
    env.ok(env.requests[1], { kidsSafe = false })
    for i = 1, 25 do cs.track("e" .. i) end
    env.luaError("main.lua:9: oops", "main.lua:9: in function <main.lua:8>")
    local r = env.last()
    eq(r.data.device.model, "Pixel 8", "model")
    local trail = crashesOf(r)[1].trail
    eq(#trail, 20, "trail length")
    eq(trail[1], "e6", "oldest kept")
    eq(trail[20], "e25", "newest")
end)

test("turning kids-safe on drops the trail and the model", function()
    local cs = env.launch()
    env.ok(env.requests[1], { kidsSafe = false })
    cs.track("a")
    cs.reportError("handled")
    env.advance(10)
    cs.flush()
    env.ok(env.last(), { kidsSafe = true })
    cs.track("b")
    cs.reportError("handled again")
    env.advance(10)
    cs.flush()
    local r = env.last()
    eq(r.data.device.model, nil, "model")
    eq(crashesOf(r)[1].trail, nil, "trail")
end)

---------------------------------------------------------------------------------------------------
-- Day, week and month flags; sessions; seconds

test("day, week and month flags and age", function()
    local function run(y, m, d)
        env.now = env.utc(y, m, d, 9, 0, 0)
        env.launch()
        local u = usageOf(env.requests[1])
        env.ok(env.requests[1])
        env.quit()
        return u[#u]
    end
    local u = run(2026, 12, 9)               -- Wednesday, first run
    eq({ u.active, u.week, u.month, u.new, u.age }, { 1, 1, 1, 1, 0 }, "first day")

    env.now = env.utc(2026, 12, 9, 15, 0, 0) -- same day, later
    env.launch()
    u = usageOf(env.requests[1])[1]
    eq({ u.active, u.week, u.month, u.new, u.age, u.sessions }, { 0, 0, 0, 0, nil, 1 }, "same day")
    env.ok(env.requests[1])
    env.quit()

    u = run(2026, 12, 10)                    -- Thursday
    eq({ u.active, u.week, u.month, u.new, u.age }, { 1, 0, 0, 0, 1 }, "next day")
    u = run(2026, 12, 14)                    -- Monday: a new ISO week
    eq({ u.active, u.week, u.month, u.age }, { 1, 1, 0, 5 }, "new week")
    u = run(2026, 12, 20)                    -- Sunday: same week
    eq({ u.active, u.week, u.month }, { 1, 0, 0 }, "Sunday is the same ISO week")
    u = run(2026, 12, 28)                    -- Monday
    eq({ u.active, u.week, u.month, u.age }, { 1, 1, 0, 19 }, "Monday 28th")
    u = run(2027, 1, 1)                      -- Friday: same ISO week (2026-W53), new month
    eq({ u.active, u.week, u.month, u.age }, { 1, 0, 1, 23 }, "new month in the same ISO week")
    eq(u.day, "2027-01-01", "day")
end)

test("the flags stay on an entry until it is sent", function()
    env.launch()
    env.offline(env.requests[1])
    env.quit()
    env.advance(3600)
    env.launch()
    local u = usageOf(env.requests[1])
    eq(#u, 1, "one entry per day and version")
    eq({ u[1].active, u[1].week, u[1].month, u[1].new, u[1].sessions }, { 1, 1, 1, 1, 2 }, "flags and sessions")
end)

test("a new version the same day gets its own entry, without the day flags", function()
    env.launch()
    env.offline(env.requests[1])
    env.quit()
    env.advance(600)
    env.info.appVersionString = "1.5.0"
    env.launch()
    local u = usageOf(env.requests[1])
    eq(#u, 2, "entries")
    eq({ u[1].version, u[1].active }, { "1.4.2", 1 }, "old version")
    eq({ u[2].version, u[2].active, u[2].sessions }, { "1.5.0", 0, 1 }, "new version")
    eq(env.requests[1].data.app.version, "1.5.0", "app.version")
end)

test("sessions: a new one only after 30 minutes or more in the background", function()
    env.launch()
    env.ok(env.requests[1])
    local function entry()
        local st = env.state()
        return st.usage[1] or { sessions = 0, seconds = 0 }
    end
    env.advance(60)
    env.suspend()
    eq(entry().seconds, 60, "seconds after the first background")
    env.advance(29 * 60)
    env.resume()
    eq(entry().sessions, 0, "back after 29 minutes: same session")
    env.advance(120)
    env.suspend()
    eq(entry().seconds, 180, "seconds add up")
    env.advance(30 * 60)
    env.resume()
    eq(entry().sessions, 1, "back after 30 minutes: new session")
end)

test("foreground time is split at UTC midnight", function()
    env.now = env.utc(2026, 12, 9, 23, 50, 0)
    env.launch()
    env.ok(env.requests[1])
    env.advance(20 * 60)
    env.quit()
    eq(#env.requests, 1, "quitting sends nothing")
    local usage = env.state().usage
    eq(#usage, 2, "entries")
    eq({ usage[1].day, usage[1].seconds, usage[1].active }, { "2026-12-09", 600, 0 }, "before midnight")
    eq({ usage[2].day, usage[2].seconds, usage[2].active, usage[2].age }, { "2026-12-10", 600, 1, 1 }, "after midnight")
end)

---------------------------------------------------------------------------------------------------
-- Queue limits

test("at most 31 usage days waiting (oldest go), at most 31 per request, oldest first", function()
    for i = 0, 39 do
        env.now = env.utc(2026, 11, 1, 12, 0, 0) + i * DAY
        env.launch()
        env.offline(env.requests[1])
        env.quit()
    end
    local usage = env.state().usage
    eq(#usage, 31, "waiting")
    eq(usage[1].day, "2026-11-10", "the oldest 9 days went")
    -- same day, new version: 32 entries over 31 days
    env.advance(600)
    env.info.appVersionString = "1.5.0"
    env.launch()
    eq(#env.state().usage, 32, "entries waiting")
    local sent = usageOf(env.requests[1])
    eq(#sent, 31, "in the request")
    eq(sent[1].day, "2026-11-10", "oldest sent first")
    for i = 2, #sent do check(sent[i - 1].day <= sent[i].day, "oldest first") end
    eq({ sent[31].day, sent[31].version }, { "2026-12-10", "1.4.2" }, "newest in the request")
    env.ok(env.requests[1])
    eq(#env.requests, 2, "the rest is sent right after")
    local rest = usageOf(env.requests[2])
    eq({ #rest, rest[1].version }, { 1, "1.5.0" }, "the rest")
end)

test("at most 20 crashes waiting (oldest go), at most 10 per request", function()
    env.launch()
    env.ok(env.requests[1])
    for i = 1, 25 do
        env.luaError("error " .. i, "main.lua:" .. i .. ": in main chunk")
    end
    eq(#env.state().crashes, 20, "waiting")
    eq(#env.requests, 2, "one request on its way")
    eq(#crashesOf(env.requests[2]), 1, "the first crash went at once")
    env.ok(env.requests[2])
    local r = env.requests[3]
    eq(#crashesOf(r), 10, "per request")
    eq(crashesOf(r)[1].message, "error 6", "oldest first")
    env.ok(r)
    eq(#crashesOf(env.requests[4]), 10, "the rest")
    eq(crashesOf(env.requests[4])[10].message, "error 25", "newest last")
    env.ok(env.requests[4])
    eq(#env.state().crashes, 0, "all sent")
    eq(#env.requests, 4, "no more requests")
end)

test("at most 50 event names per entry, the rest counted under other", function()
    local cs = env.launch()
    for i = 1, 60 do cs.track("name" .. i) end
    cs.track("name1")
    cs.track("name55")
    env.runTimers()
    local events = env.state().usage[1].events
    eq(count(events), 50, "names")
    eq(events.name1, 2, "known name counted")
    eq(events.other, 12, "the rest")
end)

test("event names are cleaned", function()
    local cs = env.launch()
    cs.track("Level Complete!")
    cs.track(string.rep("a", 50))
    cs.track("")
    cs.track(nil)
    cs.track("ok_name.with:all-chars")
    env.runTimers()
    local events = env.state().usage[1].events
    eq(events["Level_Complete_"], 1, "spaces and ! replaced")
    eq(events[string.rep("a", 40)], 1, "cut to 40")
    eq(events["ok_name.with:all-chars"], 1, "allowed characters kept")
    eq(count(events), 3, "empty and nil ignored")
end)

test("requests stay under 64 KB; the rest goes in the next request", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    for i = 1, 10 do
        local frames = {}
        for j = 1, 300 do frames[j] = "frame" .. i .. "_" .. j .. " (at lib.lua:" .. j .. ")" end
        cs.reportError({ message = "big " .. i, stack = table.concat(frames, "\n") })
    end
    eq(#env.state().crashes, 10, "waiting")
    cs.flush()
    local first = env.last()
    check(#first.body <= 64000, "first body is " .. #first.body .. " bytes")
    local n1 = #crashesOf(first)
    check(n1 < 10 and n1 > 0, "fewer crashes in the first request: " .. n1)
    local stack = crashesOf(first)[1].stack
    check(#stack <= 8000 and #stack > 7900, "stack cut to at most 8000: " .. #stack)
    eq(string.sub(stack, -1), ")", "cut at the end of a frame")
    env.ok(first)
    local second = env.last()
    check(second ~= first, "a second request")
    check(#second.body <= 64000, "second body under the limit")
    eq(n1 + #crashesOf(second), 10, "all ten sent")
end)

test("long texts are cut to the protocol's limits without splitting a character", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    local message = string.rep("a", 499) .. "\195\169" .. "tail"     -- "é" across the 500 mark
    cs.reportError({ type = string.rep("T", 200), message = message })
    cs.flush()
    local c = crashesOf(env.last())[1]
    eq(#c.type, 120, "type")
    eq(c.message, string.rep("a", 499), "message cut before the split character")
end)

---------------------------------------------------------------------------------------------------
-- The "in the foreground" mark

test("a run that ends in the foreground is an exit crash on the next start", function()
    local cs = env.launch()
    env.ok(env.requests[1], { kidsSafe = false })
    cs.track("level_start")
    env.advance(42)
    env.runTimers()                       -- saved with the trail
    env.advance(100)
    env.info.appVersionString = "1.5.0"   -- killed, then updated and started again
    env.launch()
    local crashes = crashesOf(env.requests[1])
    eq(#crashes, 1, "crashes")
    local c = crashes[1]
    eq(c.kind, "exit", "kind")
    eq(c.type, "AppExit", "type")
    eq(c.fatal, true, "fatal")
    eq(c.version, "1.4.2", "the version that was running")
    eq(c.stack, "", "stack")
    eq(c.trail, { "level_start" }, "trail saved at the time")
    eq(c.at, "2026-12-09T12:00:42Z", "the last time it was seen running")
end)

test("the exit crash has no trail while kids-safe", function()
    local cs = env.launch()
    cs.track("level_start")
    env.runTimers()
    env.launch()
    local c = crashesOf(env.requests[1])[1]
    eq(c.kind, "exit", "kind")
    eq(c.trail, nil, "trail")
end)

test("no exit crash after going to the background, quitting, or a fatal crash", function()
    env.launch()
    env.suspend()
    env.launch()
    eq(#crashesOf(env.requests[1]), 0, "after background")
    env.quit()
    env.launch()
    eq(#crashesOf(env.requests[1]), 0, "after quit")
    local cs = env.cs
    cs.reportError("cannot go on", true)
    env.launch()
    local crashes = crashesOf(env.requests[1])
    eq(#crashes, 1, "only the fatal error")
    eq(crashes[1].kind, "error", "kind")
    eq(crashes[1].fatal, true, "fatal")
end)

test("the mark is set again when the app comes back", function()
    env.launch()
    env.suspend()
    env.resume()
    env.launch()
    eq(crashesOf(env.requests[1])[1].kind, "exit", "killed after coming back")
end)

test("no exit crash in the Simulator", function()
    env.info.environment = "simulator"
    env.launch()
    env.launch()
    eq(#crashesOf(env.requests[1]), 0, "crashes")
end)

---------------------------------------------------------------------------------------------------
-- Unhandled errors and reportError

test("unhandled errors: written first, sent at once, other listeners still run", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    local appListenerRan = false
    Runtime:addEventListener("unhandledError", function()
        appListenerRan = true
        return true
    end)
    local results = env.luaError("main.lua:5: attempt to index a nil value",
        "stack traceback:\n\t[C]: in function 'error'\n\tmain.lua:5: in function <main.lua:3>\n")
    eq(results[1], false, "ChartScout's listener returns false")
    check(appListenerRan, "the app's own listener ran")
    eq(#env.state().crashes, 1, "written to storage")
    eq(#env.requests, 2, "sent at once")
    local c = crashesOf(env.requests[2])[1]
    eq(c.kind, "exception", "kind")
    eq(c.type, "LuaError", "type")
    eq(c.fatal, false, "fatal")
    eq(c.message, "main.lua:5: attempt to index a nil value", "message")
    eq(c.stack, "[C]: in function 'error'\nmain.lua:5: in function <main.lua:3>", "stack")
    check(cs ~= nil)
end)

test("the same type and stack within 10 seconds is counted once", function()
    env.launch()
    env.ok(env.requests[1])
    local stack = "main.lua:5: in function <main.lua:3>"
    env.luaError("first", stack)
    env.advance(5)
    env.luaError("again", stack)
    eq(#env.state().crashes, 1, "within 10 seconds")
    env.luaError("other place", "main.lua:7: in main chunk")
    eq(#env.state().crashes, 2, "another stack counts")
    env.advance(6)
    env.luaError("later", stack)
    eq(#env.state().crashes, 3, "11 seconds later counts again")
end)

test("reportError: kind error, waits for the next send unless fatal", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    cs.reportError("Purchase failed")
    eq(#env.requests, 1, "not sent at once")
    local c = env.state().crashes[1]
    eq({ c.kind, c.type, c.fatal, c.message }, { "error", "LuaError", false, "Purchase failed" }, "crash")
    check(c.stack ~= "", "stack from where it was called")
    check(not string.find("\n" .. c.stack, "\n%.?/?chartscout%.lua"), "no SDK frames in the stack: " .. c.stack)
    check(string.find(c.stack, "^tests/test_chartscout.lua:%d+:"), "starts where it was called: " .. c.stack)
    env.advance(10)
    env.suspend()
    eq(#env.requests, 2, "a waiting crash is sent when going to the background")
    env.ok(env.requests[2])
    env.resume()
    cs.reportError("Save file is broken", true)
    eq(#env.requests, 3, "a fatal error is sent at once")
end)

---------------------------------------------------------------------------------------------------
-- Sending rules

test("background sends only after 5 minutes since the last send, or when a crash waits", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    env.advance(60)
    env.suspend()
    eq(#env.requests, 1, "1 minute after the last send")
    env.resume()
    env.advance(300)
    env.suspend()
    eq(#env.requests, 2, "5 minutes after the last send")
    env.ok(env.requests[2])
    env.resume()
    env.advance(10)
    cs.reportError("handled")
    env.suspend()
    eq(#env.requests, 3, "a crash is waiting")
end)

test("counts added while a request is on its way are kept", function()
    local cs = env.launch()
    cs.track("a")
    cs.track("a")
    env.advance(5)
    env.ok(env.requests[1])
    local u = env.state().usage[1]
    eq({ u.sessions, u.active, u.new, u.events.a }, { 0, 0, 0, 2 }, "what is left")
    cs.flush()
    local sent = usageOf(env.last())[1]
    eq({ sent.active, sent.sessions, sent.seconds }, { 0, 0, 5 }, "next request")
    eq(sent.events, { a = 2 }, "events")
end)

test("400 drops what was sent and logs once", function()
    local cs = env.launch()
    env.respond(env.requests[1], 400, { error = "appId is malformed" })
    eq(#env.state().usage, 0, "dropped")
    eq(env.printedMatching("appId is malformed"), 1, "logged")
    cs.track("x")
    cs.flush()
    env.respond(env.last(), 400, { error = "appId is malformed" })
    eq(env.printedMatching("appId is malformed"), 1, "logged once")
end)

test("404 keeps the data and waits for the next start", function()
    local cs = env.launch()
    env.respond(env.requests[1], 404, { error = "unknown app" })
    eq(env.state().usage[1].sessions, 1, "kept")
    eq(env.printedMatching("No app in ChartScout has the ChartScout ID"), 1, "logged")
    cs.flush()
    env.luaError("boom", "main.lua:1")
    eq(#env.requests, 1, "no more sends this run")
    env.quit()
    env.launch()
    eq(#env.requests, 1, "sent on the next start")
    eq(usageOf(env.requests[1])[1].sessions, 2, "both sessions")
    eq(#crashesOf(env.requests[1]), 1, "the crash")
end)

test("5xx, 429 and no network keep everything and wait a minute", function()
    local cs = env.launch()
    env.respond(env.requests[1], 503, "Service Unavailable")
    eq(env.state().usage[1].sessions, 1, "kept")
    cs.flush()
    eq(#env.requests, 1, "not within a minute")
    env.advance(61)
    cs.flush()
    eq(#env.requests, 2, "after a minute")
    env.respond(env.requests[2], 429, { error = "slow down" })
    env.luaError("boom", "main.lua:1")
    eq(#env.requests, 2, "a crash waits too")
    env.advance(61)
    cs.flush()
    env.offline(env.requests[3])
    eq(env.state().usage[1].sessions, 1, "still kept")
    eq(#env.state().crashes, 1, "crash kept")
end)

test("a 200 that isn't ChartScout's answer keeps everything", function()
    local cs = env.launch()
    env.respond(env.requests[1], 200, "<html>Sign in to the Wi-Fi</html>")
    eq(env.state().usage[1].sessions, 1, "kept")
    cs.flush()
    eq(#env.requests, 1, "waits a minute")
end)

test("413 sends half as many items", function()
    local cs = env.launch()
    env.offline(env.requests[1])
    for i = 1, 5 do cs.reportError({ message = "handled " .. i, stack = "shop.lua:" .. i }) end
    env.advance(61)
    cs.flush()
    local r = env.last()
    eq(#crashesOf(r) + #usageOf(r), 6, "first try")
    env.respond(r, 413, { error = "too large" })
    r = env.last()
    eq(#crashesOf(r) + #usageOf(r), 3, "half as many")
    env.ok(r)
    r = env.last()
    eq(#crashesOf(r) + #usageOf(r), 3, "the rest, still at most 3")
    env.ok(r)
    eq(#env.state().crashes, 0, "all crashes sent")
end)

---------------------------------------------------------------------------------------------------
-- Remote settings

test("settings: read, typed getters, JSON text, change callback", function()
    local cs = env.launch()
    local calls, seen = 0, nil
    cs.onSettingsChanged = function(settings)
        calls = calls + 1
        seen = settings
    end
    eq(cs.getNumber("max_hints", 1), 1, "fallback before any answer")
    env.ok(env.requests[1], {
        settingsRev = 12,
        settings = {
            show_holiday_theme = true,
            max_hints = 3,
            welcome_text = "Happy holidays!",
            shop = { items = { 1, 2 }, sale = false },
        },
    })
    eq(calls, 1, "callback")
    eq(seen.max_hints, 3, "callback gets the settings")
    eq(cs.getBool("show_holiday_theme", false), true, "bool")
    eq(cs.getNumber("max_hints", 0), 3, "number")
    eq(cs.getString("welcome_text", ""), "Happy holidays!", "text")
    eq(cs.getJson("shop"), '{"items":[1,2],"sale":false}', "json")
    eq(cs.getJson("welcome_text"), '"Happy holidays!"', "json of text")
    eq(cs.getJson("missing"), nil, "json missing")
    eq(cs.getNumber("welcome_text", 7), 7, "wrong type gives the fallback")
    eq(cs.getBool("missing", true), true, "missing gives the fallback")
    seen.max_hints = 99
    eq(cs.getNumber("max_hints", 0), 3, "the callback's table is a copy")

    cs.flush()
    env.ok(env.last(), { settingsRev = 12, settings = {
        show_holiday_theme = true, max_hints = 3, welcome_text = "Happy holidays!",
        shop = { items = { 1, 2 }, sale = false },
    } })
    eq(calls, 1, "same settings: no callback")

    cs.flush()
    env.ok(env.last(), { settingsRev = 13, settings = { show_holiday_theme = false } })
    eq(calls, 2, "changed: callback")
    eq(cs.getBool("show_holiday_theme", true), false, "new value")
    eq(cs.getNumber("max_hints", 9), 9, "keys not in the answer are gone")
end)

test("settings are stored and readable at once on the next start, even before init", function()
    env.launch()
    env.ok(env.requests[1], { settingsRev = 4, settings = { max_hints = 5 } })
    env.quit()
    local cs = env.load()                          -- no init yet
    eq(cs.getNumber("max_hints", 0), 5, "before init")
    cs.init(env.APP_ID)
    eq(cs.getNumber("max_hints", 0), 5, "after init, before the answer")
    env.ok(env.requests[1])                        -- an answer without settings keeps them
    eq(cs.getNumber("max_hints", 0), 5, "an answer without settings keeps them")
end)

test("an empty settings answer clears them and tells the app", function()
    local cs = env.launch()
    env.ok(env.requests[1], { settingsRev = 1, settings = { a = 1 } })
    local calls = 0
    cs.onSettingsChanged = function() calls = calls + 1 end
    cs.flush()
    env.ok(env.last(), { settingsRev = 2, settings = setmetatable({}, { __jsontype = "object" }) })
    eq(calls, 1, "callback")
    eq(cs.getNumber("a", 0), 0, "gone")
end)

---------------------------------------------------------------------------------------------------
-- Platforms

local function deviceFor(info)    -- false removes a key
    env.reset()
    for k, v in pairs(info) do
        if v == false then env.info[k] = nil else env.info[k] = v end
    end
    env.launch()
    env.ok(env.requests[1], { kidsSafe = false })
    env.cs.flush()
    return env.last().data.device
end

test("platform names and models", function()
    local d = deviceFor({ platform = "android", model = "Quest 3", platformVersion = "12" })
    eq({ d.platform, d.model, d.os }, { "quest", "Quest 3", "12" }, "Quest")
    d = deviceFor({ platform = "android", model = "Oculus Quest" })
    eq(d.platform, "quest", "older Quest")
    d = deviceFor({ platform = "ios", model = "iPhone", architectureInfo = "iPhone15,2", platformVersion = "17.2" })
    eq({ d.platform, d.model, d.os }, { "ios", "iPhone15,2", "17.2" }, "iPhone")
    d = deviceFor({ platform = "ios", model = "iPhone", architectureInfo = "arm64" })
    eq(d.model, "iPhone", "iOS Simulator keeps the model")
    eq(deviceFor({ platform = "win32" }).platform, "windows", "Windows")
    eq(deviceFor({ platform = "macos" }).platform, "mac", "macOS")
    eq(deviceFor({ platform = "html5" }).platform, "webgl", "HTML5")
    eq(deviceFor({ platform = "linux" }).platform, "linux", "Linux")
    eq(deviceFor({ platform = "tvos" }).platform, "other", "tvOS")
    eq(deviceFor({ platform = "nx64" }).platform, "other", "Switch")
    eq(deviceFor({ platform = false, platformName = "iPhone OS" }).platform, "ios", "older builds")
    eq(deviceFor({ platform = "something-new" }).platform, "other", "unknown")
    d = deviceFor({ model = string.rep("m", 80), platformVersion = string.rep("9", 40) })
    eq({ #d.model, #d.os }, { 64, 32 }, "cut to 64 and 32")
end)

test("app version: appVersionString, the appVersion option, or 0", function()
    env.info.appVersionString = ""
    env.launch()
    eq(env.requests[1].data.app.version, "0", "empty in the Simulator")
    env.launch({ appVersion = "2.0.1" })
    eq(env.requests[1].data.app.version, "2.0.1", "option")
end)

---------------------------------------------------------------------------------------------------
-- Store

local function storeFor(info, options)    -- false removes a key
    env.reset()
    for k, v in pairs(info) do
        if v == false then env.info[k] = nil else env.info[k] = v end
    end
    env.launch(options)
    return env.requests[1].data.store
end

test("store: by platform, by targetAppStore, or the store option; sent on every request", function()
    eq(storeFor({ platform = "android" }), "googleplay", "Android")
    eq(storeFor({ platform = "ios" }), "appstore", "iOS")
    eq(storeFor({ platform = "macos" }), "appstore", "macOS")
    eq(storeFor({ platform = "win32" }), "other", "Windows")
    eq(storeFor({ platform = "html5" }), "other", "HTML5")
    eq(storeFor({ platform = false, platformName = "iPhone OS" }), "appstore", "older builds")
    eq(storeFor({ platform = "android", model = "Quest 3" }), "meta", "Quest")
    eq(storeFor({ platform = "android", model = "Quest 3", targetAppStore = "google" }), "meta",
        "a Quest ignores Android's targetAppStore")
    eq(storeFor({ platform = "android", targetAppStore = "amazon" }), "amazon", "targetAppStore amazon")
    eq(storeFor({ platform = "android", targetAppStore = "samsung" }), "samsung", "targetAppStore samsung")
    eq(storeFor({ platform = "android", targetAppStore = "google" }), "googleplay", "targetAppStore google")
    eq(storeFor({ platform = "tvos", targetAppStore = "apple" }), "appstore", "targetAppStore apple")
    eq(storeFor({ platform = "android", targetAppStore = "none" }), "googleplay", "none: by platform")
    eq(storeFor({ platform = "win32" }, { store = "steam" }), "steam", "the option")
    eq(storeFor({ platform = "android", targetAppStore = "amazon" }, { store = "googleplay" }), "googleplay",
        "the option wins over targetAppStore")
    eq(storeFor({ platform = "android" }, { store = "Amazon" }), "amazon", "any case")
    eq(storeFor({ platform = "android" }, { store = "itch" }), "googleplay", "unknown: the default")
    eq(env.printedMatching("itch"), 0, "not logged without debug")
    eq(storeFor({ platform = "ios" }, { store = "itch", debug = true }), "appstore", "unknown, with debug")
    eq(env.printedMatching('store "itch" is not one of'), 1, "logged with debug")
    eq(storeFor({ platform = "android" }, { store = 7 }), "googleplay", "not text")

    storeFor({ platform = "android" }, { store = "amazon" })
    env.ok(env.requests[1])
    env.luaError("boom", "main.lua:1")
    eq(#env.requests, 2, "a crash request")
    eq(env.last().data.store, "amazon", "on every request")
end)

---------------------------------------------------------------------------------------------------
-- Cross-promotion

local IMG = "https://chartscout.com/sdk/v1/promo/csa_k3v9q2m8x4w7r1t6p5z0/"

local function promoAnswer(rev)
    return {
        promoRev = rev or "3f9a1c2e",
        promos = {
            {
                id = "Math Grade 1",
                url = "https://play.google.com/store/apps/details?id=com.example.math1",
                weight = 1, width = 100, height = 173,
                images = {
                    ["1"] = IMG .. "math.png?v=9c41d2e0",
                    ["2"] = IMG .. "math@2x.png?v=51aa07b3",
                    ["4"] = IMG .. "math@4x.png?v=e8f0c615",
                },
            },
            {
                id = "Shapes",
                url = "https://play.google.com/store/apps/details?id=com.example.shapes",
                weight = 3, width = 120, height = 80,
                images = { ["2"] = IMG .. "shapes@2x.jpg?v=0a1b2c3d" },
            },
        },
        links = {
            rateThisAppURL = "https://play.google.com/store/apps/details?id=com.example.this",
            moreURL = "https://play.google.com/store/apps/developer?id=Example",
        },
    }
end

local function cachedFiles()
    local n = 0
    for path in pairs(env.files) do
        if string.sub(path, 1, #env.CACHES) == env.CACHES then n = n + 1 end
    end
    return n
end

test("promos and links: read from the answer, kept with the settings, readable at once after a restart", function()
    local cs = env.launch()
    eq(cs.getPromos(), {}, "none before the first answer")
    eq(cs.pickPromo(), nil, "nothing to pick")
    eq(cs.getLink("moreURL"), nil, "no link")
    local fields = promoAnswer()
    fields.settings = { max_hints = 3 }
    env.ok(env.requests[1], fields)
    local promos = cs.getPromos()
    eq(#promos, 2, "promos")
    eq(promos[1].id, "Math Grade 1", "id, in the answer's order")
    eq({ promos[1].weight, promos[1].width, promos[1].height }, { 1, 100, 173 }, "weight and size")
    eq(promos[1].url, fields.promos[1].url, "url")
    eq(promos[1].images["2"], IMG .. "math@2x.png?v=51aa07b3", "images by scale")
    eq(promos[2].images, { ["2"] = IMG .. "shapes@2x.jpg?v=0a1b2c3d" }, "only the scales there are")
    eq(cs.getLink("rateThisAppURL"), fields.links.rateThisAppURL, "link")
    eq(cs.getLink("privacyPolicy"), nil, "a link that isn't there")
    promos[1].id = "changed"
    promos[1].images["1"] = "changed"
    eq(cs.getPromos()[1].id, "Math Grade 1", "getPromos gives a copy")
    eq(cs.getPromos()[1].images["1"], IMG .. "math.png?v=9c41d2e0", "a deep copy")

    local stored = env.json.decode(env.files[env.SETTINGS])
    eq(stored.promoRev, "3f9a1c2e", "promoRev stored")
    eq(#stored.promos, 2, "promos stored")
    eq(stored.links.moreURL, fields.links.moreURL, "links stored")
    eq(stored.settings.max_hints, 3, "next to the settings")

    cs.flush()
    env.ok(env.last(), { settingsRev = 2, settings = { max_hints = 4 } })    -- a server without promos
    eq(#cs.getPromos(), 2, "kept when the answer has none")
    eq(cs.getLink("moreURL"), fields.links.moreURL, "links kept")
    cs.flush()
    env.ok(env.last(), { promoRev = "next", promos = { fields.promos[2] }, links = {} })
    eq(cs.getNumber("max_hints", 0), 4, "settings kept when only promos come")
    eq(#cs.getPromos(), 1, "promos replaced")
    eq(cs.getLink("moreURL"), nil, "links replaced")

    env.quit()
    cs = env.load()                                   -- the next run, before init
    eq(cs.getPromos()[1].id, "Shapes", "before init")
    eq(cs.getNumber("max_hints", 0), 4, "settings too")
    cs.init(env.APP_ID)
    eq(cs.pickPromo().id, "Shapes", "after init, before the answer")
end)

test("malformed promo fields are left out without errors", function()
    local cs = env.launch()
    env.ok(env.requests[1], { promoRev = { "not", "text" }, promos = "nope", links = 5 })
    eq(cs.getPromos(), {}, "promos")
    eq(cs.getLink("moreURL"), nil, "links")
    cs.flush()
    local png = "https://a.example/1.png"
    env.ok(env.last(), {
        promoRev = 7,
        promos = {
            "not a table",
            { url = "https://a.example", images = { ["1"] = png } },
            { id = string.rep("x", 101), url = "https://a.example", images = { ["1"] = png } },
            { id = "no url", images = { ["1"] = png } },
            { id = "no images", url = "https://a.example" },
            { id = "bad images", url = "https://a.example", images = { ["1"] = 5, x = png, ["2"] = "" } },
            { id = "ok", url = "https://a.example", weight = "2", width = "50", images = { ["1"] = png, ["2"] = false } },
            { id = "no weight", url = "https://a.example", images = { ["4"] = png } },
            { id = string.rep("y", 100), url = "https://a.example", weight = 0, images = { ["1"] = png } },
        },
        links = { moreURL = "https://more.example", broken = 5, nested = { a = 1 } },
    })
    eq(cs.getPromos(), {
        { id = "ok", url = "https://a.example", weight = 2, width = 50, images = { ["1"] = png } },
        { id = "no weight", url = "https://a.example", weight = 1, images = { ["4"] = png } },
        { id = string.rep("y", 100), url = "https://a.example", weight = 0, images = { ["1"] = png } },
    }, "the good ones")
    eq(cs.getLink("moreURL"), "https://more.example", "the good link")
    eq(cs.getLink("broken"), nil, "not text")
    eq(env.json.decode(env.files[env.SETTINGS]).promoRev, "7", "a number promoRev is kept as text")

    env.files[env.SETTINGS] = '{"rev":3,"settings":{"a":1}}'          -- written by SDK 1.0.0
    cs = env.load()
    eq({ cs.getPromos(), cs.getNumber("a", 0) }, { {}, 1 }, "an older settings file")
    env.files[env.SETTINGS] = '{"promoRev":[1],"promos":{"a":1},"links":[5]}'
    cs = env.load()
    eq({ cs.getPromos(), cs.getLink("a") }, { {} }, "a broken settings file")
end)

test("onPromosChanged: only when promoRev changes", function()
    local calls, seenPromos, seenLinks = 0, nil, nil
    local cs = env.launch({ onPromosChanged = function(promos, links)
        calls = calls + 1
        seenPromos, seenLinks = promos, links
    end })
    env.ok(env.requests[1], promoAnswer("rev1"))
    eq(calls, 1, "the first promos")
    eq(#seenPromos, 2, "the promos")
    eq(seenLinks.moreURL, promoAnswer().links.moreURL, "the links")
    seenPromos[1].id = "changed"
    eq(cs.getPromos()[1].id, "Math Grade 1", "the callback's tables are copies")

    cs.flush()
    env.ok(env.last(), promoAnswer("rev1"))
    eq(calls, 1, "the same promoRev: no call")
    cs.flush()
    env.ok(env.last(), { settings = { a = 1 } })
    eq(calls, 1, "an answer without promos: no call")
    cs.flush()
    local changed = promoAnswer("rev2")
    changed.promos[1].weight = 5
    env.ok(env.last(), changed)
    eq(calls, 2, "promoRev changed")
    eq(seenPromos[1].weight, 5, "the new promos")

    cs = env.launch()                                -- the next run: promoRev "rev2" is stored
    cs.onPromosChanged = function() calls = calls + 1 end
    env.ok(env.requests[1], changed)
    eq(calls, 2, "the same promoRev after a restart: no call")

    cs.onPromosChanged = function() error("app bug") end
    cs.flush()
    env.ok(env.last(), promoAnswer("rev3"))
    eq(env.printedMatching("onPromosChanged failed"), 1, "the app's error is shown")
    eq(cs.getPromos()[1].weight, 1, "promos still applied")

    local settingsCalls = 0
    env.launch({ onSettingsChanged = function() settingsCalls = settingsCalls + 1 end })
    env.ok(env.requests[1], { settingsRev = 9, settings = { b = 2 } })
    eq(settingsCalls, 1, "onSettingsChanged can be passed to init too")
end)

test("pickPromo: random by weight, never a weight of 0 or less, nil when there are none", function()
    local cs = env.launch()
    local function promo(id, weight)
        return { id = id, url = "https://example.com/" .. id, weight = weight, width = 10, height = 10,
            images = { ["1"] = "https://example.com/" .. id .. ".png" } }
    end
    env.ok(env.requests[1], { promoRev = "1",
        promos = { promo("zero", 0), promo("a", 1), promo("minus", -2), promo("b", 3) } })
    local function pickWith(r) return cs.pickPromo(function() return r end).id end
    eq(pickWith(0), "a", "0")
    eq(pickWith(0.2499), "a", "just under a quarter")
    eq(pickWith(0.25), "b", "a quarter")
    eq(pickWith(0.9999), "b", "almost 1")
    eq(pickWith(1), "b", "1 (out of range) still picks")
    eq(pickWith(-1), "a", "below 0 still picks")
    check(cs.pickPromo(function() return "x" end) ~= nil, "a random that isn't a number: the SDK's own")

    -- the SDK's own generator: by weight, and math.random is left alone
    local realRandom = math.random
    math.random = function() error("math.random used") end
    local counts = {}
    local picked, err = pcall(function()
        for _ = 1, 2000 do
            local id = cs.pickPromo().id
            counts[id] = (counts[id] or 0) + 1
        end
    end)
    math.random = realRandom
    check(picked, "picks: " .. tostring(err))
    eq(count(counts), 2, "only a and b: " .. show(counts))
    check(counts.a > 350 and counts.a < 650, "a about a quarter of 2000: " .. counts.a)

    local p = cs.pickPromo()
    p.id = "changed"
    eq(cs.getPromos()[2].id, "a", "a copy")

    cs.flush()
    env.ok(env.last(), { promoRev = "2", promos = { promo("zero", 0), promo("minus", -1) } })
    eq(cs.pickPromo(), nil, "only weights of 0 or less")
    cs.flush()
    env.ok(env.last(), { promoRev = "3", promos = {} })
    eq(cs.pickPromo(), nil, "none")
    eq(cs.getPromos(), {}, "an empty list replaces them")
end)

test("promoImageUrl: that scale, else the next larger, else the largest smaller; the screen's by default", function()
    local cs = env.load()
    local p = { images = { ["1"] = "u1", ["2"] = "u2", ["4"] = "u4" } }
    eq(cs.promoImageUrl(p, 1), "u1", "1")
    eq(cs.promoImageUrl(p, 2), "u2", "2")
    eq(cs.promoImageUrl(p, 4), "u4", "4")
    eq(cs.promoImageUrl(p, 3), "u4", "3: the next larger")
    eq(cs.promoImageUrl(p, 8), "u4", "8: the largest smaller")
    eq(cs.promoImageUrl(p, "2"), "u2", "a scale as text")
    eq(cs.promoImageUrl({ images = { ["2"] = "u2", ["4"] = "u4" } }, 1), "u2", "the smallest larger")
    eq(cs.promoImageUrl({ images = { ["1"] = "u1", ["4"] = "u4" } }, 2), "u4", "larger before smaller")
    eq(cs.promoImageUrl({ images = { ["1"] = "u1", ["2"] = "u2" } }, 4), "u2", "the largest smaller")
    eq(cs.promoImageUrl({ images = {} }, 1), nil, "no images")
    eq(cs.promoImageUrl(nil, 1), nil, "no promo")
    eq(cs.promoImageUrl("Math Grade 1", 1), nil, "not a promo")

    eq(cs.promoImageUrl(p), "u1", "no display: 1")
    local function screen(pw, ph, cw, ch)
        display = { pixelWidth = pw, pixelHeight = ph, contentWidth = cw, contentHeight = ch }
        return cs.promoImageUrl(p)
    end
    eq(screen(1080, 2400, 320, 480), "u4", "3.375: 4")
    eq(screen(960, 1440, 320, 480), "u4", "3: 4")
    eq(screen(750, 1334, 320, 480), "u2", "2.3: 2")
    eq(screen(480, 800, 320, 480), "u2", "1.5: 2")
    eq(screen(470, 800, 320, 480), "u1", "under 1.5: 1")
    eq(screen(320, 480, 320, 480), "u1", "1: 1")
    eq(screen(1080, 2400, 480, 320), "u4", "landscape: the short sides are compared")
    eq(screen(750, 1334, 568, 320), "u2", "landscape 2.3: 2")
    eq(screen(640, nil, 320, nil), "u2", "pixelWidth / contentWidth alone")
    eq(cs.promoImageUrl(p, 1), "u1", "a scale given wins over the screen")
end)

test("promoShown and promoTapped: counted in today's entry, like events", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    eq(#env.state().usage, 0, "nothing waiting")
    cs.promoShown("Math Grade 1")
    cs.promoShown("Math Grade 1")
    cs.promoTapped("Math Grade 1")
    cs.promoShown({ id = "Shapes", url = "https://example.com" })     -- a promo stands for its id
    cs.promoShown("")
    cs.promoShown(nil)
    cs.promoTapped(string.rep("x", 101))
    cs.promoShown(string.rep("y", 100))
    cs.promoShown(string.rep("\195\169", 100))                        -- 100 characters, 200 bytes
    cs.promoShown(42)
    eq(#env.requests, 1, "not sent at once")
    env.runTimers()
    eq(env.state().usage[1].promos, {
        ["Math Grade 1"] = { shown = 2, taps = 1 },
        Shapes = { shown = 1, taps = 0 },
        [string.rep("y", 100)] = { shown = 1, taps = 0 },
        [string.rep("\195\169", 100)] = { shown = 1, taps = 0 },
        ["42"] = { shown = 1, taps = 0 },
    }, "counts, written within a few seconds")
    cs.flush()
    local sent = usageOf(env.last())[1]
    eq(sent.promos["Math Grade 1"], { shown = 2, taps = 1 }, "sent")
    eq(sent.promos.Shapes, { shown = 1, taps = 0 }, "both counts sent")
    eq(count(sent.promos), 5, "ids sent")
    env.ok(env.last())
    eq(#env.state().usage, 0, "removed once sent")
end)

test("at most 20 promo ids per entry; past that, extra ids are dropped", function()
    local cs = env.launch()
    for i = 1, 25 do cs.promoShown("promo" .. i) end
    cs.promoTapped("promo1")
    cs.promoTapped("promo22")
    env.runTimers()
    local promos = env.state().usage[1].promos
    eq(count(promos), 20, "ids")
    eq(promos.promo1, { shown = 1, taps = 1 }, "an id already there still counts")
    eq(promos.promo20, { shown = 1, taps = 0 }, "the 20th")
    eq(promos.promo21, nil, "the 21st is dropped")
    eq(promos.promo22, nil, "a dropped id's taps too")
    env.ok(env.requests[1])                         -- the start request carried none of them
    cs.flush()
    eq(count(usageOf(env.last())[1].promos), 20, "sent")
end)

test("an entry with only promo counts is sent; counts added on the way are kept", function()
    local cs = env.launch()
    env.ok(env.requests[1])
    eq(#env.state().usage, 0, "nothing waiting")
    cs.promoShown("Math Grade 1")
    cs.flush()
    eq(#env.requests, 2, "sent")
    local r = env.last()
    local u = usageOf(r)[1]
    eq({ u.active, u.sessions, u.seconds, u.events }, { 0, 0, 0, nil }, "nothing else in it")
    eq(u.promos, { ["Math Grade 1"] = { shown = 1, taps = 0 } }, "the promo counts")
    cs.promoShown("Math Grade 1")                   -- while the request is on its way
    cs.promoTapped("Shapes")
    env.ok(r)
    eq(env.state().usage[1].promos,
        { ["Math Grade 1"] = { shown = 1, taps = 0 }, Shapes = { shown = 0, taps = 1 } }, "kept")
    env.advance(300)
    env.suspend()
    eq(#env.requests, 3, "sent when going to the background")
    eq(usageOf(env.last())[1].promos.Shapes, { shown = 0, taps = 1 }, "the rest")
end)

test("loadPromoImage: downloads into Caches once, then reuses the file", function()
    local cs = env.launch()
    env.ok(env.requests[1], promoAnswer())
    local promo = cs.getPromos()[1]
    local got = {}
    local function listener(filename, baseDir) got[#got + 1] = { filename = filename, baseDir = baseDir } end

    cs.loadPromoImage(promo, listener, 2)
    eq(#env.downloads, 1, "one download")
    local d = env.downloads[1]
    eq(d.url, promo.images["2"], "the scale's address")
    eq(d.method, "GET", "method")
    eq(d.baseDir, system.CachesDirectory, "into Caches")
    check(string.find(d.filename, "^chartscout_promo_%x+%.png%.part$"), "a part file named by the address: " .. d.filename)
    eq(#got, 0, "not yet")
    cs.loadPromoImage(promo, listener, 2)           -- the same image while it downloads
    eq(#env.downloads, 1, "waits for the same download")
    env.finishDownload(d, 200)
    eq(#got, 2, "both listeners")
    local name = got[1].filename
    eq(name, string.sub(d.filename, 1, -6), "the file without .part")
    eq(got[1].baseDir, system.CachesDirectory, "baseDir")
    eq(got[2].filename, name, "the second listener")
    check(env.files[env.CACHES .. name] ~= nil, "the file is there")
    eq(env.files[env.CACHES .. d.filename], nil, "the part file is gone")

    cs.loadPromoImage(promo, listener, 2)
    eq({ #env.downloads, #got, got[3].filename }, { 1, 3, name }, "reused, the listener called at once")
    cs = env.launch()
    cs.loadPromoImage(cs.getPromos()[1], listener, 2)
    eq({ #env.downloads, got[4].filename }, { 0, name }, "reused after a restart")

    cs.loadPromoImage(promo, listener, 4)
    eq(#env.downloads, 1, "another scale is another download")
    check(env.downloads[1].filename ~= d.filename, "and another file")
    cs.loadPromoImage(cs.getPromos()[2], listener, 1)
    check(string.find(env.downloads[2].filename, "%.jpg%.part$"), "a jpg stays a jpg: " .. env.downloads[2].filename)
end)

test("loadPromoImage: failures give nil and keep no file", function()
    local cs = env.launch()
    env.ok(env.requests[1], promoAnswer())
    local promo = cs.getPromos()[1]
    local got = {}
    local function listener(filename) got[#got + 1] = filename or false end

    cs.loadPromoImage(promo, listener, 1)
    env.finishDownload(env.downloads[1], 404)
    eq(got, { false }, "404")
    eq(cachedFiles(), 0, "no file kept")
    cs.loadPromoImage(promo, listener, 1)
    eq(#env.downloads, 2, "tried again")
    env.finishDownload(env.downloads[2], nil, true)  -- no network
    eq(got, { false, false }, "no network")
    eq(cachedFiles(), 0, "still none")

    env.networkThrows = true
    cs.loadPromoImage(promo, listener, 1)
    eq(got[3], false, "network.download fails")
    env.networkThrows = false

    cs.loadPromoImage({ id = "no images" }, listener)
    cs.loadPromoImage(nil, listener)
    eq(#got, 5, "no image: nil at once")
    eq(#env.downloads, 2, "nothing downloaded")

    cs.loadPromoImage(promo, function() error("app bug") end, 1)
    env.finishDownload(env.downloads[3], 200)
    eq(env.printedMatching("loadPromoImage listener failed"), 1, "the app's error is shown")
    cs.loadPromoImage(promo, nil, 1)                -- no listener: nothing to call
    eq(cachedFiles(), 1, "the image was kept")
end)

test("promo calls with wrong arguments don't fail", function()
    local cs = env.launch()
    env.ok(env.requests[1], promoAnswer())
    cs.promoShown(function() end)
    cs.promoTapped({})
    check(cs.pickPromo(5) ~= nil, "pickPromo with a random that isn't a function")
    eq(cs.promoImageUrl({ images = "x" }, {}), nil, "promoImageUrl")
    eq(cs.getLink({}), nil, "getLink with a table")
    eq(cs.getLink(nil), nil, "getLink with nil")
    cs.loadPromoImage("x", "y", "z")
    env.runTimers()
    eq(#env.state().usage, 0, "nothing counted")
end)

---------------------------------------------------------------------------------------------------
-- Never break the app

test("calls before init do nothing and don't fail", function()
    local cs = env.load()
    cs.track("x")
    cs.reportError("x")
    cs.reportError("x", true)
    cs.flush()
    cs.promoShown("x")
    cs.promoTapped("x")
    eq(cs.getBool("x", true), true, "getBool")
    eq(cs.getJson("x"), nil, "getJson")
    eq(cs.getPromos(), {}, "getPromos")
    eq(cs.pickPromo(), nil, "pickPromo")
    eq(cs.getLink("moreURL"), nil, "getLink")
    eq(#env.requests, 0, "requests")
end)

test("a bad ChartScout ID turns the SDK off with a message", function()
    local cs = env.launch(nil, "csa_TOO_SHORT")
    eq(env.started, false, "init result")
    eq(#env.requests, 0, "requests")
    eq(env.printedMatching("ChartScout ID"), 1, "message")
    cs.track("x")
    cs.flush()
    eq(#env.requests, 0, "still nothing")
end)

test("init twice adds the listeners once", function()
    local cs = env.launch()
    cs.init(env.APP_ID)
    eq(#Runtime.listeners.system, 1, "system listeners")
    eq(#Runtime.listeners.unhandledError, 1, "error listeners")
    eq(#env.requests, 1, "requests")
end)

test("a failing network, a broken file, failed writes and a failing callback don't break the app", function()
    env.networkThrows = true
    local cs = env.launch()
    eq(env.started, true, "started anyway")
    env.networkThrows = false

    env.reset()
    env.files[env.STATE] = "{ this is not json"
    env.launch()
    eq(usageOf(env.requests[1])[1].new, 1, "starts fresh")

    env.reset()
    env.failWrites = true
    cs = env.launch()
    cs.track("x")
    env.runTimers()
    env.luaError("boom", "main.lua:1")
    env.failWrites = false

    env.reset()
    cs = env.launch()
    cs.onSettingsChanged = function() error("app bug") end
    env.ok(env.requests[1], { settings = { a = 1 } })
    eq(cs.getNumber("a", 0), 1, "settings still applied")
    eq(env.printedMatching("onSettingsChanged failed"), 1, "the app's error is shown")
end)

test("saves work where a file can't be renamed over another, and a cut-short save is recovered", function()
    env.renameRefusesExisting = true
    local cs = env.launch()
    cs.track("a")
    env.runTimers()
    cs.track("b")
    env.runTimers()
    eq(env.state().usage[1].events.b, 1, "saved twice")
    -- a save that wrote the new file but was cut short before replacing the old one
    env.files[env.STATE .. ".tmp"] = env.files[env.STATE]
    env.files[env.STATE] = nil
    env.launch()
    eq(usageOf(env.requests[1])[1].events.a, 1, "recovered")
end)

---------------------------------------------------------------------------------------------------

env.realPrint(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then error(failed .. " test(s) failed", 0) end
