--[[--
SHA-256 and Git blob SHA-1 for change detection. Uses LuaJIT's bit library when present and a
portable arithmetic fallback otherwise so the same code runs under Lua 5.1.
]]

local Hash = {}

local ok_bit, bit = pcall(require, "bit")
if not ok_bit then
    ok_bit, bit = pcall(require, "bit32")
end

local band, bxor, bnot, rshift, lshift

local native_ops
if not (ok_bit and bit) and load then
    local chunk = load([[
        return {
            band = function(a, b) return (a & b) & 0xffffffff end,
            bxor = function(a, b, c)
                if c ~= nil then
                    return (a ~ b ~ c) & 0xffffffff
                end
                return (a ~ b) & 0xffffffff
            end,
            bnot = function(a) return (~a) & 0xffffffff end,
            rshift = function(a, n) return ((a & 0xffffffff) >> n) & 0xffffffff end,
            lshift = function(a, n) return ((a & 0xffffffff) << n) & 0xffffffff end,
        }
    ]])
    if chunk then
        local ok_native, ops = pcall(chunk)
        if ok_native and type(ops) == "table" then
            native_ops = ops
        end
    end
end

if ok_bit and bit then
    band, bxor, bnot = bit.band, bit.bxor, bit.bnot
    rshift = bit.rshift
    lshift = bit.lshift
elseif native_ops then
    band, bxor, bnot = native_ops.band, native_ops.bxor, native_ops.bnot
    rshift = native_ops.rshift
    lshift = native_ops.lshift
else
    local function to_u32(n)
        n = n % 4294967296
        if n < 0 then
            n = n + 4294967296
        end
        return n
    end
    local function band2(a, b)
        a, b = to_u32(a), to_u32(b)
        local res, bitv = 0, 1
        for _ = 1, 32 do
            local aa, bb = a % 2, b % 2
            if aa == 1 and bb == 1 then
                res = res + bitv
            end
            a = (a - aa) / 2
            b = (b - bb) / 2
            bitv = bitv * 2
        end
        return res
    end
    local function bxor2(a, b)
        a, b = to_u32(a), to_u32(b)
        local res, bitv = 0, 1
        for _ = 1, 32 do
            local aa, bb = a % 2, b % 2
            if aa ~= bb then
                res = res + bitv
            end
            a = (a - aa) / 2
            b = (b - bb) / 2
            bitv = bitv * 2
        end
        return res
    end
    function band(...)
        local res = select(1, ...)
        for i = 2, select("#", ...) do
            res = band2(res, select(i, ...))
        end
        return res
    end
    function bxor(...)
        local res = select(1, ...)
        for i = 2, select("#", ...) do
            res = bxor2(res, select(i, ...))
        end
        return res
    end
    function bnot(a)
        return 4294967295 - to_u32(a)
    end
    function rshift(a, n)
        return math.floor(to_u32(a) / 2 ^ n)
    end
    function lshift(a, n)
        return to_u32(a) * 2 ^ n % 4294967296
    end
end

local function u32(n)
    return n % 4294967296
end

local function rrotate(x, n)
    x = u32(x)
    return u32(rshift(x, n) + lshift(x, 32 - n))
end

local K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function build_padding(total_len)
    local bit_len = total_len * 8
    local pad_zeros = (55 - (total_len % 64)) % 64
    local len_bytes = {}
    for i = 7, 0, -1 do
        len_bytes[8 - i] = string.char(math.floor(bit_len / 2 ^ (i * 8)) % 256)
    end
    return "\128" .. string.rep("\0", pad_zeros) .. table.concat(len_bytes)
end

local function new_state()
    return {
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    }
end

local function compress_blocks(st, data, block_count)
    local h0, h1, h2, h3 = st[1], st[2], st[3], st[4]
    local h4, h5, h6, h7 = st[5], st[6], st[7], st[8]
    local w = {}
    local byte = string.byte

    for block = 0, block_count - 1 do
        local base = block * 64 + 1
        for i = 0, 15 do
            local j = base + i * 4
            local b1, b2, b3, b4 = byte(data, j, j + 3)
            w[i] = u32(lshift(b1, 24) + lshift(b2, 16) + lshift(b3, 8) + b4)
        end
        for i = 16, 63 do
            local v1, v2 = w[i - 15], w[i - 2]
            local s0 = bxor(rrotate(v1, 7), rrotate(v1, 18), rshift(v1, 3))
            local s1 = bxor(rrotate(v2, 17), rrotate(v2, 19), rshift(v2, 10))
            w[i] = u32(w[i - 16] + s0 + w[i - 7] + s1)
        end

        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i = 0, 63 do
            local S1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
            local ch = bxor(band(e, f), band(bnot(e), g))
            local temp1 = u32(h + S1 + ch + K[i + 1] + w[i])
            local S0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
            local maj = bxor(band(a, b), band(a, c), band(b, c))
            local temp2 = u32(S0 + maj)
            h = g
            g = f
            f = e
            e = u32(d + temp1)
            d = c
            c = b
            b = a
            a = u32(temp1 + temp2)
        end

        h0 = u32(h0 + a)
        h1 = u32(h1 + b)
        h2 = u32(h2 + c)
        h3 = u32(h3 + d)
        h4 = u32(h4 + e)
        h5 = u32(h5 + f)
        h6 = u32(h6 + g)
        h7 = u32(h7 + h)
    end

    st[1], st[2], st[3], st[4] = h0, h1, h2, h3
    st[5], st[6], st[7], st[8] = h4, h5, h6, h7
end

local function format_state(st)
    return string.format(
        "%08x%08x%08x%08x%08x%08x%08x%08x",
        st[1], st[2], st[3], st[4], st[5], st[6], st[7], st[8]
    )
end

function Hash.sha256(msg)
    msg = msg or ""
    local st = new_state()
    local len = #msg
    local full_blocks = math.floor(len / 64)
    if full_blocks > 0 then
        compress_blocks(st, msg, full_blocks)
    end
    local tail = msg:sub(full_blocks * 64 + 1) .. build_padding(len)
    compress_blocks(st, tail, #tail / 64)
    return format_state(st)
end

local function lrotate(x, n)
    return u32(u32(lshift(x, n)) + rshift(x, 32 - n))
end

function Hash.sha1(msg)
    msg = msg or ""
    local data = msg .. build_padding(#msg)
    local h0, h1, h2, h3, h4 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0
    local w = {}
    for base = 1, #data, 64 do
        for i = 0, 15 do
            local b1, b2, b3, b4 = data:byte(base + i * 4, base + i * 4 + 3)
            w[i] = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
        end
        for i = 16, 79 do
            w[i] = lrotate(u32(bxor(bxor(w[i - 3], w[i - 8]), bxor(w[i - 14], w[i - 16]))), 1)
        end
        local a, b, c, d, e = h0, h1, h2, h3, h4
        for i = 0, 79 do
            local f, k
            if i < 20 then
                f, k = bxor(d, band(b, bxor(c, d))), 0x5a827999
            elseif i < 40 then
                f, k = bxor(bxor(b, c), d), 0x6ed9eba1
            elseif i < 60 then
                f, k = bxor(band(b, c), band(d, bxor(b, c))), 0x8f1bbcdc
            else
                f, k = bxor(bxor(b, c), d), 0xca62c1d6
            end
            local temp = u32(lrotate(a, 5) + u32(f) + e + k + w[i])
            e, d, c, b, a = d, c, lrotate(b, 30), a, temp
        end
        h0, h1, h2, h3, h4 = u32(h0 + a), u32(h1 + b), u32(h2 + c), u32(h3 + d), u32(h4 + e)
    end
    return string.format("%08x%08x%08x%08x%08x", h0, h1, h2, h3, h4)
end

--- The blob SHA Git and the GitHub API report for a file with this content.
function Hash.git_blob_sha(content)
    content = content or ""
    return Hash.sha1("blob " .. #content .. "\0" .. content)
end

local FILE_CHUNK_SIZE = 65536

function Hash.file(path)
    local f, err = io.open(path, "rb")
    if not f then
        return nil, err
    end
    local st = new_state()
    local total_len = 0
    local rem = ""
    while true do
        local chunk = f:read(FILE_CHUNK_SIZE)
        if not chunk or #chunk == 0 then
            break
        end
        total_len = total_len + #chunk
        local buf = rem == "" and chunk or (rem .. chunk)
        local full_blocks = math.floor(#buf / 64)
        if full_blocks > 0 then
            compress_blocks(st, buf, full_blocks)
            rem = buf:sub(full_blocks * 64 + 1)
        else
            rem = buf
        end
    end
    f:close()
    local tail = rem .. build_padding(total_len)
    compress_blocks(st, tail, #tail / 64)
    return format_state(st)
end

return Hash
