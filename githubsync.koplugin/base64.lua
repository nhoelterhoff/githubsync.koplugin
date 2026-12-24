--[[--
Base64 encode/decode. Prefers LuaSocket's mime.b64 (bundled with KOReader)
and falls back to a pure-Lua implementation for tests and older builds.
]]

local Base64 = {}

local ok_mime, mime = pcall(require, "mime")

local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local decode_map = {}
for i = 1, #alphabet do
    decode_map[alphabet:sub(i, i)] = i - 1
end

local function fallback_encode(data)
    if data == nil then
        data = ""
    end
    local out = {}
    local len = #data
    local i = 1
    while i <= len do
        local a = data:byte(i) or 0
        local b = data:byte(i + 1)
        local c = data:byte(i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local c1 = math.floor(n / 262144) % 64
        local c2 = math.floor(n / 4096) % 64
        local c3 = math.floor(n / 64) % 64
        local c4 = n % 64
        out[#out + 1] = alphabet:sub(c1 + 1, c1 + 1)
        out[#out + 1] = alphabet:sub(c2 + 1, c2 + 1)
        if b then
            out[#out + 1] = alphabet:sub(c3 + 1, c3 + 1)
        else
            out[#out + 1] = "="
        end
        if c then
            out[#out + 1] = alphabet:sub(c4 + 1, c4 + 1)
        else
            out[#out + 1] = "="
        end
        i = i + 3
    end
    return table.concat(out)
end

local function fallback_decode(data)
    if data == nil or data == "" then
        return ""
    end
    data = data:gsub("%s+", "")
    local out = {}
    local i = 1
    local len = #data
    while i <= len do
        local a = data:sub(i, i)
        local b = data:sub(i + 1, i + 1)
        local c = data:sub(i + 2, i + 2)
        local d = data:sub(i + 3, i + 3)
        if a == "" then
            break
        end
        local n1 = decode_map[a]
        local n2 = decode_map[b]
        if not n1 or not n2 then
            return nil, "invalid base64"
        end
        local n3 = (c ~= "" and c ~= "=") and decode_map[c] or 0
        local n4 = (d ~= "" and d ~= "=") and decode_map[d] or 0
        if (c ~= "" and c ~= "=" and not decode_map[c]) or (d ~= "" and d ~= "=" and not decode_map[d]) then
            return nil, "invalid base64"
        end
        local n = n1 * 262144 + n2 * 4096 + n3 * 64 + n4
        out[#out + 1] = string.char(math.floor(n / 65536) % 256)
        if c ~= "" and c ~= "=" then
            out[#out + 1] = string.char(math.floor(n / 256) % 256)
        end
        if d ~= "" and d ~= "=" then
            out[#out + 1] = string.char(n % 256)
        end
        i = i + 4
    end
    return table.concat(out)
end

function Base64.encode(data)
    if ok_mime and mime and mime.b64 then
        -- mime.b64("") returns nil rather than an empty string.
        return (mime.b64(data or "")) or ""
    end
    return fallback_encode(data)
end

function Base64.decode(data)
    if ok_mime and mime and mime.unb64 then
        local decoded = mime.unb64(data or "")
        if decoded then
            return decoded
        end
    end
    return fallback_decode(data)
end

-- Always expose the pure-Lua path so tests can cover it even when mime exists.
Base64.fallback_encode = fallback_encode
Base64.fallback_decode = fallback_decode

return Base64
