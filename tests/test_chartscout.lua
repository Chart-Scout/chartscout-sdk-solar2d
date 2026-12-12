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
    eq(r.body, '{"appId":"csa_k3v9q2m8x4w7r1t6p5z0","sdk":"solar2d/1.0.0","app":{"version":"1.4.2"},' ..
        '"device":{"platform":"android","os":"14"},"usage":[{"day":"2026-12-09","version":"1.4.2",' ..
        '"active":1,"week":1,"month":1,"new":1,"age":0,"sessions":1,"seconds":0}]}', "body")
end)

test("dev: sent from the Simulator and with the dev option, not otherwise", function()
    env.launch()
    eq(env.requests[1].data.dev, nil, "a device build")
    check(not string.find(env.requests[1].body, '"dev"', 1, true), "no dev key")
    env.launch({ dev = true })
    eq(env.requests[1].data.dev, true, "the dev option")
    check(string.find(env.requests[1].body, '^{"appId":"csa_k3v9q2m8x4w7r1t6p5z0","sdk":"solar2d/1.0.0","dev":true,'),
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
    eq(env.printedMatching("doesn't know the app ID"), 1, "logged")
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
-- Never break the app

test("calls before init do nothing and don't fail", function()
    local cs = env.load()
    cs.track("x")
    cs.reportError("x")
    cs.reportError("x", true)
    cs.flush()
    eq(cs.getBool("x", true), true, "getBool")
    eq(cs.getJson("x"), nil, "getJson")
    eq(#env.requests, 0, "requests")
end)

test("a bad app ID turns the SDK off with a message", function()
    local cs = env.launch(nil, "csa_TOO_SHORT")
    eq(env.started, false, "init result")
    eq(#env.requests, 0, "requests")
    eq(env.printedMatching("app ID"), 1, "message")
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
