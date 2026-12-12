-- A small JSON library for the tests, standing in for Solar2D's json (which is based on dkjson).
-- Like dkjson it encodes an empty table as [] unless it is marked { __jsontype = "object" },
-- and it marks decoded objects and arrays that way.

local json = {}

local OBJECT = { __jsontype = "object" }
local ARRAY = { __jsontype = "array" }

local escapes = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function encodeString(s)
    return '"' .. (string.gsub(s, '[%c"\\]', function(c)
        return escapes[c] or string.format("\\u%04x", string.byte(c))
    end)) .. '"'
end

local function isArray(t)
    local mt = getmetatable(t)
    if mt and mt.__jsontype == "object" then return false end
    if mt and mt.__jsontype == "array" then return true end
    local n = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then return false end
        n = n + 1
    end
    for i = 1, n do
        if t[i] == nil then return false end
    end
    return true
end

local function encode(v)
    local tv = type(v)
    if v == nil then return "null" end
    if tv == "boolean" then return v and "true" or "false" end
    if tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if math.floor(v) == v and math.abs(v) < 1e15 then return string.format("%d", v) end
        return string.format("%.14g", v)
    end
    if tv == "string" then return encodeString(v) end
    if tv == "table" then
        local parts = {}
        if isArray(v) then
            for i = 1, #v do parts[i] = encode(v[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        for i = 1, #keys do
            local k = keys[i]
            local value = v[k]
            if value == nil then value = v[tonumber(k)] end
            parts[i] = encodeString(k) .. ":" .. encode(value)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    error("cannot encode " .. tv)
end

function json.encode(v)
    return encode(v)
end

local function utf8char(code)
    if code < 128 then return string.char(code) end
    if code < 2048 then
        return string.char(192 + math.floor(code / 64), 128 + code % 64)
    end
    return string.char(224 + math.floor(code / 4096), 128 + math.floor(code / 64) % 64, 128 + code % 64)
end

function json.decode(text)
    local pos = 1
    local function fail(msg) error("json: " .. msg .. " at " .. pos, 0) end
    local function skip()
        pos = string.find(text, "[^ \t\r\n]", pos) or (#text + 1)
    end
    local value
    local function str()
        pos = pos + 1
        local out = {}
        while true do
            local c = string.sub(text, pos, pos)
            if c == "" then fail("unterminated string") end
            if c == '"' then
                pos = pos + 1
                return table.concat(out)
            end
            if c == "\\" then
                local e = string.sub(text, pos + 1, pos + 1)
                local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
                if map[e] then
                    out[#out + 1] = map[e]
                    pos = pos + 2
                elseif e == "u" then
                    out[#out + 1] = utf8char(tonumber(string.sub(text, pos + 2, pos + 5), 16))
                    pos = pos + 6
                else
                    fail("bad escape")
                end
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
    end
    value = function()
        skip()
        local c = string.sub(text, pos, pos)
        if c == "{" then
            local t = setmetatable({}, OBJECT)
            pos = pos + 1
            skip()
            if string.sub(text, pos, pos) == "}" then
                pos = pos + 1
                return t
            end
            while true do
                skip()
                if string.sub(text, pos, pos) ~= '"' then fail("expected key") end
                local k = str()
                skip()
                if string.sub(text, pos, pos) ~= ":" then fail("expected :") end
                pos = pos + 1
                t[k] = value()
                skip()
                local d = string.sub(text, pos, pos)
                pos = pos + 1
                if d == "}" then return t end
                if d ~= "," then fail("expected , or }") end
            end
        elseif c == "[" then
            local t = setmetatable({}, ARRAY)
            pos = pos + 1
            skip()
            if string.sub(text, pos, pos) == "]" then
                pos = pos + 1
                return t
            end
            while true do
                t[#t + 1] = value()
                skip()
                local d = string.sub(text, pos, pos)
                pos = pos + 1
                if d == "]" then return t end
                if d ~= "," then fail("expected , or ]") end
            end
        elseif c == '"' then
            return str()
        elseif string.sub(text, pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif string.sub(text, pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif string.sub(text, pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            local s, e = string.find(text, "^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
            if not s then fail("unexpected " .. c) end
            pos = e + 1
            return tonumber(string.sub(text, s, e))
        end
    end
    -- Like Solar2D's json.decode: nil (no error) when the text isn't JSON.
    local ok, result = pcall(function()
        local v = value()
        skip()
        if pos <= #text then fail("trailing text") end
        return v
    end)
    if ok then return result end
    return nil, pos, result
end

return json
