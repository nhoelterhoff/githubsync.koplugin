--[[--
Minimal JSON encoder/decoder used when KOReader's rapidjson is unavailable
(for example in the desktop test suite).
]]

local Json = {}

local function is_array(t)
    local n = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
            return false
        end
        if k > n then
            n = k
        end
    end
    for i = 1, n do
        if t[i] == nil then
            return false
        end
    end
    return true, n
end

local escape_map = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
}

local function escape_str(s)
    return (s:gsub('[%z\1-\31\\"]', function(c)
        local mapped = escape_map[c]
        if mapped then
            return mapped
        end
        return string.format("\\u%04x", string.byte(c))
    end))
end

local encode_value

local function encode_table(t)
    local arr, n = is_array(t)
    local parts = {}
    if arr then
        for i = 1, n do
            parts[i] = encode_value(t[i])
        end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k, _ in pairs(t) do
        if type(k) == "string" or type(k) == "number" then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
    end)
    for i = 1, #keys do
        local k = keys[i]
        parts[#parts + 1] = '"' .. escape_str(tostring(k)) .. '":' .. encode_value(t[k])
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

encode_value = function(v)
    local tv = type(v)
    if v == nil then
        return "null"
    elseif tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            return "null"
        end
        return tostring(v)
    elseif tv == "string" then
        return '"' .. escape_str(v) .. '"'
    elseif tv == "table" then
        return encode_table(v)
    end
    return "null"
end

function Json.encode(value)
    local ok, result = pcall(encode_value, value)
    if not ok then
        return nil, result
    end
    return result
end

local decode_value

local function skip_ws(s, i)
    local _, j = s:find("^[ \t\r\n]*", i)
    return (j or i - 1) + 1
end

local function decode_string(s, i)
    if s:sub(i, i) ~= '"' then
        return nil, i, "expected string"
    end
    i = i + 1
    local buf = {}
    while i <= #s do
        local c = s:sub(i, i)
        if c == '"' then
            return table.concat(buf), i + 1
        elseif c == "\\" then
            local n = s:sub(i + 1, i + 1)
            local simple = {
                ['"'] = '"',
                ["\\"] = "\\",
                ["/"] = "/",
                b = "\b",
                f = "\f",
                n = "\n",
                r = "\r",
                t = "\t",
            }
            if simple[n] then
                buf[#buf + 1] = simple[n]
                i = i + 2
            elseif n == "u" then
                local hex = s:sub(i + 2, i + 5)
                if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
                    return nil, i, "invalid unicode escape"
                end
                local code = tonumber(hex, 16)
                if code < 0x80 then
                    buf[#buf + 1] = string.char(code)
                elseif code < 0x800 then
                    buf[#buf + 1] = string.char(0xC0 + math.floor(code / 0x40), 0x80 + (code % 0x40))
                else
                    buf[#buf + 1] = string.char(
                        0xE0 + math.floor(code / 0x1000),
                        0x80 + (math.floor(code / 0x40) % 0x40),
                        0x80 + (code % 0x40)
                    )
                end
                i = i + 6
            else
                return nil, i, "invalid escape"
            end
        else
            buf[#buf + 1] = c
            i = i + 1
        end
    end
    return nil, i, "unterminated string"
end

local function decode_number(s, i)
    local num = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
    if not num or num == "" or num == "-" then
        return nil, i, "invalid number"
    end
    local value = tonumber(num)
    if not value then
        return nil, i, "invalid number"
    end
    return value, i + #num
end

decode_value = function(s, i)
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == '"' then
        return decode_string(s, i)
    elseif c == "{" then
        local obj = {}
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "}" then
            return obj, i + 1
        end
        while true do
            local key, next_i, err = decode_string(s, i)
            if not key then
                return nil, next_i, err
            end
            i = skip_ws(s, next_i)
            if s:sub(i, i) ~= ":" then
                return nil, i, "expected colon"
            end
            local value
            value, i, err = decode_value(s, i + 1)
            if err then
                return nil, i, err
            end
            obj[key] = value
            i = skip_ws(s, i)
            local sep = s:sub(i, i)
            if sep == "}" then
                return obj, i + 1
            elseif sep ~= "," then
                return nil, i, "expected comma or closing brace"
            end
            i = skip_ws(s, i + 1)
        end
    elseif c == "[" then
        local arr = {}
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "]" then
            return arr, i + 1
        end
        local idx = 1
        while true do
            local value, next_i, err = decode_value(s, i)
            if err then
                return nil, next_i, err
            end
            arr[idx] = value
            idx = idx + 1
            i = skip_ws(s, next_i)
            local sep = s:sub(i, i)
            if sep == "]" then
                return arr, i + 1
            elseif sep ~= "," then
                return nil, i, "expected comma or closing bracket"
            end
            i = skip_ws(s, i + 1)
        end
    elseif c == "t" and s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif c == "f" and s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif c == "n" and s:sub(i, i + 3) == "null" then
        return nil, i + 4
    elseif c == "-" or c:match("%d") then
        return decode_number(s, i)
    end
    return nil, i, "unexpected character"
end

function Json.decode(str)
    if type(str) ~= "string" then
        return nil, "JSON input must be a string"
    end
    local value, i, err = decode_value(str, 1)
    if err then
        return nil, err
    end
    i = skip_ws(str, i)
    if i <= #str then
        return nil, "trailing data after JSON value"
    end
    return value
end

return Json
