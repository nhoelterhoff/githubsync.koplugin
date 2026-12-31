--- Days in a row with reading, on this e-reader and in Pagefold together.
-- Pagefold counts the same way in app/js/stats.js, so that both show the same numbers.
--   E-reader: KOReader's own statistics.sqlite3.
--   Phone:    Pagefold's files in the same format, stats/iphone/<device>/<month>.sqlite3. For the days before it
--             saved time, the dates of the commits with its positions.
-- A day counts from one minute on all devices together. What GitHub said is kept for offline use.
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

--- `days` is a set of days that count anyway, `seconds` the reading time of each day. Today is not over,
-- so it never breaks the streak.
function Streak.summarize(days, seconds, today)
    local read = {}
    for day in pairs(days) do read[day] = true end
    for day, n in pairs(seconds) do
        if n >= MINUTE then read[day] = true end
    end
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
    local time = 0
    for i = 1, 7 do
        local day = Streak.shift(today, i - 7)
        out.week[i] = { day = day, read = read[day] == true }
        time = time + (seconds[day] or 0)
    end
    out.minutes = math.floor(time / 60 + 0.5)
    return out
end

--- Seconds of reading for each day, from a statistics file of KOReader or Pagefold. Empty when there is none.
function Streak.read_seconds(file)
    local seconds = {}
    if not Fs.is_file(file) then return seconds end
    local conn = require("lua-ljsqlite3/init").open(file)
    local ok, rows = pcall(conn.exec, conn, [[
        SELECT strftime('%Y-%m-%d', start_time, 'unixepoch', 'localtime') AS day, sum(duration)
        FROM page_stat_data GROUP BY day;]])
    conn:close()
    if not ok then error(rows, 0) end
    for i, day in ipairs(rows and rows[1] or {}) do
        seconds[day] = tonumber(rows[2][i])
    end
    return seconds
end

local function scope(cfg)
    return table.concat({ cfg.owner, cfg.repo, cfg.branch, cfg.metadata_path }, "\n")
end

--- What is known about the phones, or nil before the first request: `days` read, as a list,
-- and in `phones` for each file from Pagefold its `sha` and the `seconds` of each day.
function Streak.phone_data(cfg, file)
    if not Fs.is_file(file) then return end
    local ok, data = pcall(json.decode, Fs.read(file) or "")
    if ok and type(data) == "table" and data.scope == scope(cfg) and type(data.days) == "table"
        and type(data.phones) == "table" then return data end
end

--- Pagefold's own statistics: a file for each phone and month. Only those that changed are loaded.
local function fetch_time(api, cfg, file, data)
    local root = cfg.stats_path .. "/iphone"
    local folders, err = api:list_contents(root)
    if not folders then return nil, err end
    for _, folder in ipairs(folders) do
        local months = {}
        if folder.type == "dir" then
            months, err = api:list_contents(root .. "/" .. folder.name)
            if not months then return nil, err end
        end
        for _, month in ipairs(months) do
            local path = root .. "/" .. folder.name .. "/" .. month.name
            local known = data.phones[path]
            if month.name:match("%.sqlite3$") and not (known and known.sha == month.sha) then
                local copy = file .. ".sqlite3"
                local ok, failure = api:download_file(path, copy)
                if not ok then return nil, failure end
                local read, seconds = pcall(Streak.read_seconds, copy)
                Fs.remove(copy)
                -- An unreadable file is not loaded again and again, and what it said before stays.
                data.phones[path] = { sha = month.sha, seconds = read and seconds or known and known.seconds or {} }
            end
        end
    end
    return true
end

--- Asks GitHub for what is new and keeps it.
function Streak.fetch(api, cfg, file)
    local data = Streak.phone_data(cfg, file) or { scope = scope(cfg), days = {}, phones = {} }
    local ok, err = fetch_time(api, cfg, file, data)
    if not ok then return nil, err end
    local first -- day with saved time. Before, only the dates of the commits say when someone read.
    for _, phone in pairs(data.phones) do
        for day in pairs(phone.seconds) do
            if not first or day < first then first = day end
        end
    end
    if not data.complete then
        local seen = {}
        for _, day in ipairs(data.days) do seen[day] = true end
        table.sort(data.days)
        local newest = data.days[#data.days]
        local since = newest and Streak.shift(newest, -1) .. "T00:00:00Z"
        local till = first and Streak.shift(first, 1) .. "T23:59:59Z"
        for page = 1, PAGES do
            local commits, failure = api:list_commits(cfg.metadata_path .. "/progress", since, page, till)
            if not commits then return nil, failure end
            for _, item in ipairs(commits) do
                local commit = type(item.commit) == "table" and item.commit or {}
                -- Positions from an e-reader can arrive a day later, so their dates say nothing.
                if tostring(commit.message):sub(1, #PHONE_COMMIT) == PHONE_COMMIT
                    and type(commit.author) == "table" then
                    local day = Streak.local_day(commit.author.date)
                    if day and not seen[day] and (not first or day <= first) then
                        seen[day] = true
                        data.days[#data.days + 1] = day
                    end
                end
            end
            if #commits < 100 then break end
        end
        table.sort(data.days)
        data.complete = first ~= nil
    end
    return Fs.atomic_write(file, assert(json.encode(data)))
end

return Streak
