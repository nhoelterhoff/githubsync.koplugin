--[[--
Optional KOReader modules with portable fallbacks so helper code can run
both inside KOReader and under a plain Lua interpreter for tests.
]]

local Compat = {}

local function try_require(name)
    local ok, mod = pcall(require, name)
    if ok then
        return mod
    end
    return nil
end

Compat.try_require = try_require

function Compat.logger()
    local logger = try_require("logger")
    if logger then
        return logger
    end
    local function noop() end
    return {
        dbg = noop,
        info = noop,
        warn = function(...)
            io.stderr:write("[githubsync] " .. table.concat({ ... }, " ") .. "\n")
        end,
        err = function(...)
            io.stderr:write("[githubsync] " .. table.concat({ ... }, " ") .. "\n")
        end,
    }
end

--- Wrap an optional progress callback so a failing UI can never abort the work.
function Compat.progress_reporter(on_progress)
    if type(on_progress) ~= "function" then
        return function() end
    end
    return function(info)
        local ok, err = pcall(on_progress, info)
        if not ok then
            Compat.logger().warn("GitHub Sync: progress callback failed:", tostring(err))
        end
    end
end

function Compat.lfs()
    return try_require("libs/libkoreader-lfs") or try_require("lfs")
end

function Compat.json()
    local rapidjson = try_require("rapidjson")
    if rapidjson and rapidjson.encode and rapidjson.decode then
        return rapidjson
    end
    return require("json")
end

return Compat
