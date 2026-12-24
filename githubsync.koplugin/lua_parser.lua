--[[--
Safe parser for KOReader dump.lua output (`return { ... }`).

This never executes Lua. Function calls, operators, and unknown identifiers
are rejected so a tampered metadata file cannot run code.
]]

local Parser = {}

local function skip(src, i)
    local len = #src
    while i <= len do
        local c = src:sub(i, i)
        if c == " " or c == "\t" or c == "\r" or c == "\n" then
            i = i + 1
        elseif src:sub(i, i + 1) == "--" then
            if src:sub(i + 2, i + 3) == "[[" then
                local close = src:find("]]", i + 4, true)
                if not close then
                    return nil, "unterminated long comment"
                end
                i = close + 2
            else
                local nl = src:find("\n", i + 2, true)
                if not nl then
                    return len + 1
                end
                i = nl + 1
            end
        else
            break
        end
    end
    return i
end

local parse_value

local function parse_string(src, i)
    local quote = src:sub(i, i)
    i = i + 1
    local buf = {}
    local len = #src
    while i <= len do
        local c = src:sub(i, i)
        if c == quote then
            return table.concat(buf), i + 1
        elseif c == "\\" then
            local n = src:sub(i + 1, i + 1)
            if n == "" then
                return nil, i, "unterminated escape"
            end
            -- Lua 5.1 / LuaJIT %q writes a real newline after a backslash.
            if n == "\n" then
                buf[#buf + 1] = "\n"
                i = i + 2
            elseif n == "\r" then
                buf[#buf + 1] = "\n"
                if src:sub(i + 2, i + 2) == "\n" then
                    i = i + 3
                else
                    i = i + 2
                end
            elseif n:match("%d") then
                local digits = src:match("^(%d%d?%d?)", i + 1)
                local code = tonumber(digits, 10)
                if not code or code > 255 then
                    return nil, i, "invalid decimal escape"
                end
                buf[#buf + 1] = string.char(code)
                i = i + 1 + #digits
            else
                local map = {
                    a = "\a",
                    b = "\b",
                    f = "\f",
                    n = "\n",
                    r = "\r",
                    t = "\t",
                    v = "\v",
                    ["\\"] = "\\",
                    ['"'] = '"',
                    ["'"] = "'",
                    ["\n"] = "\n",
                }
                buf[#buf + 1] = map[n] or n
                i = i + 2
            end
        elseif c == "\n" then
            return nil, i, "unterminated string"
        else
            buf[#buf + 1] = c
            i = i + 1
        end
    end
    return nil, i, "unterminated string"
end

local function parse_long_string(src, i)
    -- [[ ... ]] or [=[ ... ]=]
    local eq = src:match("^%[(=*)%[", i)
    if not eq then
        return nil, i, "invalid long string"
    end
    local open_len = 2 + #eq
    local close = "]" .. eq .. "]"
    local start = i + open_len
    if src:sub(start, start) == "\n" then
        start = start + 1
    end
    local close_at = src:find(close, start, true)
    if not close_at then
        return nil, i, "unterminated long string"
    end
    return src:sub(start, close_at - 1), close_at + #close
end

local function parse_number(src, i)
    local num = src:match("^%-?%d+%.%d+[eE][+-]?%d+", i)
        or src:match("^%-?%d+[eE][+-]?%d+", i)
        or src:match("^%-?%d+%.%d+", i)
        or src:match("^%-?%d+", i)
        or src:match("^%-?%.%d+", i)
    if not num then
        return nil, i, "invalid number"
    end
    return tonumber(num), i + #num
end

local function parse_ident(src, i)
    local ident = src:match("^[%a_][%w_]*", i)
    if not ident then
        return nil, i, "expected identifier"
    end
    return ident, i + #ident
end

local function parse_table(src, i)
    if src:sub(i, i) ~= "{" then
        return nil, i, "expected '{'"
    end
    i = i + 1
    local tbl = {}
    local array_index = 1
    while true do
        local err
        i, err = skip(src, i)
        if not i then
            return nil, 1, err
        end
        local c = src:sub(i, i)
        if c == "}" then
            return tbl, i + 1
        end
        if c == "" then
            return nil, i, "unterminated table"
        end

        local key, value
        if c == "[" then
            i = i + 1
            key, i, err = parse_value(src, i)
            if err then
                return nil, i, err
            end
            i, err = skip(src, i)
            if not i then
                return nil, 1, err
            end
            if src:sub(i, i) ~= "]" then
                return nil, i, "expected ']'"
            end
            i = i + 1
            i, err = skip(src, i)
            if not i then
                return nil, 1, err
            end
            if src:sub(i, i) ~= "=" then
                return nil, i, "expected '=' after key"
            end
            i = i + 1
            value, i, err = parse_value(src, i)
            if err then
                return nil, i, err
            end
        else
            local ident, next_i = parse_ident(src, i)
            local after = ident and skip(src, next_i)
            if ident and after and src:sub(after, after) == "=" and src:sub(after + 1, after + 1) ~= "=" then
                key = ident
                value, i, err = parse_value(src, after + 1)
                if err then
                    return nil, i, err
                end
            else
                value, i, err = parse_value(src, i)
                if err then
                    return nil, i, err
                end
                key = array_index
                array_index = array_index + 1
            end
        end

        if key ~= nil then
            tbl[key] = value
        end

        i, err = skip(src, i)
        if not i then
            return nil, 1, err
        end
        local sep = src:sub(i, i)
        if sep == "," or sep == ";" then
            i = i + 1
        elseif sep ~= "}" then
            return nil, i, "expected ',' or '}'"
        end
    end
end

parse_value = function(src, i)
    local err
    i, err = skip(src, i)
    if not i then
        return nil, 1, err
    end
    local c = src:sub(i, i)
    if c == "{" then
        return parse_table(src, i)
    elseif c == '"' or c == "'" then
        return parse_string(src, i)
    elseif c == "[" and src:sub(i + 1, i + 1):match("[%=%[]") then
        return parse_long_string(src, i)
    elseif c == "-" or c:match("%d") or (c == "." and src:sub(i + 1, i + 1):match("%d")) then
        return parse_number(src, i)
    else
        local ident, next_i = parse_ident(src, i)
        if ident == "true" then
            return true, next_i
        elseif ident == "false" then
            return false, next_i
        elseif ident == "nil" then
            return nil, next_i
        elseif ident then
            return nil, i, "unsupported identifier '" .. ident .. "'"
        end
        return nil, i, "unexpected character '" .. c .. "'"
    end
end

function Parser.parse(src)
    if type(src) ~= "string" then
        return nil, "parser input must be a string"
    end
    if src:sub(1, 3) == "\239\187\191" then
        src = src:sub(4)
    end
    local i, err = skip(src, 1)
    if not i then
        return nil, err
    end
    if src:sub(i, i + 5) == "return" and not src:sub(i + 6, i + 6):match("[%w_]") then
        i = i + 6
    end
    local value
    value, i, err = parse_value(src, i)
    if err then
        return nil, err
    end
    i, err = skip(src, i)
    if not i then
        return nil, err
    end
    if i <= #src then
        return nil, "trailing data after Lua value"
    end
    return value
end

function Parser.parse_file(path)
    local f, err = io.open(path, "rb")
    if not f then
        return nil, err
    end
    local src = f:read("*a")
    f:close()
    return Parser.parse(src)
end

return Parser
