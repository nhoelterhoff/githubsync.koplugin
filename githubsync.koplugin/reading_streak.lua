--- Days in a row with reading, on this e-reader and in Pagefold together.
-- Pagefold counts the same way in app/js/stats.js, so that both show the same numbers.
--   E-reader: days with at least a minute in KOReader's own statistics.sqlite3.
--   Phone:    dates of the commits in which Pagefold saved a position. Found days are kept for offline use.
local Fs = require("fsutil")
local json = require("compat").json()
local Streak = {}

local MINUTE = 60
local PHONE_COMMIT = "Save iPhone reading position"
local PAGES = 5 -- of 100 commits, on the first run

--- "2026-01-31" moved by some days. Noon, so a change of the clocks cannot skip a day.
function Streak.shift(day, by)
    local y, m, d = day:match("^(%d+)-(%d+)-(%d+)$")
    return os.date("%Y-%m-%d", os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d) + by, hour = 12 })
end

--- The calendar day here for a UTC time such as "2026-01-31T22:15:00Z".
function Streak.local_day(iso)
    local y, m, d, h, min, s = tostring(iso):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z$")
    if not y then return end
    y, m = tonumber(y), tonumber(m)
    -- Days since 1970. os.time would read the numbers as local time.
    if m <= 2 then y, m = y - 1, m + 12 end
    local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
        + math.floor((153 * (m - 3) + 2) / 5) + tonumber(d) - 1 - 719468
    return os.date("%Y-%m-%d", days * 86400 + tonumber(h) * 3600 + tonumber(min) * 60 + tonumber(s))
end

--- `read` is a set of days. Today is not over, so it never breaks the streak.
function Streak.summarize(read, today)
    local function ending(day)
        local n = 0
        while read[day] do
            n, day = n + 1, Streak.shift(day, -1)
        end
        return n
    end
    local out = { today = read[today] == true, longest = 0, month = 0, week = {} }
    out.streak = ending(out.today and today or Streak.shift(today, -1))
    for day in pairs(read) do
        if not read[Streak.shift(day, 1)] then out.longest = math.max(out.longest, ending(day)) end
        if day:sub(1, 7) == today:sub(1, 7) then out.month = out.month + 1 end
    end
    for i = 1, 7 do
        local day = Streak.shift(today, i - 7)
        out.week[i] = { day = day, read = read[day] == true }
    end
    return out
end

--- Days from KOReader's statistics, as a list. Empty when they are off or were never used.
function Streak.device_days(file)
    if not Fs.is_file(file) then return {} end
    local conn = require("lua-ljsqlite3/init").open(file)
    local ok, rows = pcall(conn.exec, conn, string.format([[
        SELECT strftime('%%Y-%%m-%%d', start_time, 'unixepoch', 'localtime') AS day
        FROM page_stat_data GROUP BY day HAVING sum(duration) >= %d;]], MINUTE))
    conn:close()
    if not ok then error(rows, 0) end
    return rows and rows[1] or {}
end

local function scope(cfg)
    return table.concat({ cfg.owner, cfg.repo, cfg.branch, cfg.metadata_path }, "\n")
end

--- Phone days found so far, as { scope, days }, or nil before the first request.
function Streak.phone_days(cfg, file)
    if not Fs.is_file(file) then return end
    local ok, data = pcall(json.decode, Fs.read(file) or "")
    if ok and type(data) == "table" and data.scope == scope(cfg) and type(data.days) == "table" then return data end
end

--- Asks GitHub for new phone days and keeps them.
function Streak.fetch(api, cfg, file)
    local known = Streak.phone_days(cfg, file)
    local days, seen = {}, {}
    local function add(day)
        if day and not seen[day] then
            seen[day] = true
            days[#days + 1] = day
        end
    end
    for _, day in ipairs(known and known.days or {}) do add(day) end
    table.sort(days)
    local since = days[#days] and Streak.shift(days[#days], -1) .. "T00:00:00Z"
    for page = 1, PAGES do
        local commits, err = api:list_commits(cfg.metadata_path .. "/progress", since, page)
        if not commits then return nil, err end
        for _, item in ipairs(commits) do
            local commit = type(item.commit) == "table" and item.commit or {}
            -- Positions from an e-reader can arrive a day later, so their dates say nothing.
            if tostring(commit.message):sub(1, #PHONE_COMMIT) == PHONE_COMMIT and type(commit.author) == "table" then
                add(Streak.local_day(commit.author.date))
            end
        end
        if #commits < 100 then break end
    end
    table.sort(days)
    return Fs.atomic_write(file, assert(json.encode({ scope = scope(cfg), days = days })))
end

return Streak
