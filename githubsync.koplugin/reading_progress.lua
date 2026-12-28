-- Per-installation cursors. The Git blob SHA identifies identical EPUB bytes across folders.
-- Keep the offline queue separate from sync_engine's index and from executable sidecars.
local Base64 = require("base64")
local Fs = require("fsutil")
local Hash = require("hash")
local json = require("compat").json()
local Progress = {}

local function device_id()
    local f = io.open("/dev/urandom", "rb")
    local seed
    if f then
        seed = f:read(16)
        f:close()
    end
    return Hash.sha256(seed or (tostring({}) .. os.time() .. os.clock())):sub(1, 32)
end

function Progress.open(engine, file)
    local cfg = engine.config
    local scope = table.concat({cfg.owner, cfg.repo, cfg.branch, cfg.metadata_path}, "\n")
    local data
    if Fs.is_file(file) then
        data = json.decode(assert(Fs.read(file)))
        assert(type(data) == "table" and type(data.device) == "string" and type(data.repos) == "table",
            "Unreadable progress queue")
    else
        data = {device = device_id(), repos = {}}
    end
    data.repos[scope] = data.repos[scope] or {}
    return setmetatable({
        engine = engine, data = data, file = file, books = data.repos[scope], scope = scope,
        root = cfg.metadata_path .. "/progress/",
    }, {__index = Progress})
end

function Progress:save()
    assert(Fs.atomic_write(self.file, assert(json.encode(self.data))))
end

function Progress:edition(path)
    local prefix = self.engine.config.download_dir:gsub("/+$", "") .. "/"
    if not path or path:sub(1, #prefix) ~= prefix then return end
    local tracked = self.engine:load_state().files[path:sub(#prefix + 1)]
    local sha = tracked and tracked.sha
    if type(sha) == "string" and #sha == 40 and sha:match("^%x+$") then return sha end
end

function Progress:record(sha, fraction, pointer, now)
    if type(fraction) ~= "number" or not (fraction >= 0 and fraction <= 1) then return end
    local book = self.books[sha] or {}
    if book.local_position and book.local_position.xpointer == pointer
        and book.local_position.progress == fraction then return end
    book.local_position = {
        schema = 1, source = "KOReader", contentSHA = sha, timestamp = now,
        progress = fraction, xpointer = pointer,
    }
    book.pending = true
    self.books[sha] = book
    self:save()
end

function Progress:flush()
    for sha, book in pairs(self.books) do
        if book.pending then
            local path = self.root .. sha .. "/" .. self.data.device .. ".json"
            local ok, err = self.engine:ensure_api():put_text(path, assert(json.encode(book.local_position)),
                "Save KOReader reading position")
            if not ok then return nil, err end
            book.pending = nil
            self:save()
        end
    end
    return true
end

local function valid(data, sha)
    return type(data) == "table" and data.schema == 1 and data.contentSHA == sha
        and (data.source == "KOReader" or data.source == "iPhone")
        and type(data.progress) == "number" and data.progress >= 0 and data.progress <= 1
        and type(data.timestamp) == "number" and data.timestamp > 0 and data.timestamp <= os.time() + 300
end

function Progress:latest(sha, manual)
    local api = self.engine:ensure_api()
    local root = self.root .. sha
    local files, err = api:list_contents(root)
    if not files then return nil, err end
    local book = self.books[sha] or {}
    local since = manual and 0 or math.max(book.reviewed or 0, (book.local_position or {}).timestamp or 0)
    local latest
    for _, entry in ipairs(files) do
        if entry.type == "file" and entry.name:match("^[%x%-]+%.json$")
            and entry.name ~= self.data.device .. ".json" and (entry.size or 0) <= 16384 then
            local file, failure = api:get_file_meta(root .. "/" .. entry.name)
            if failure then return nil, failure end
            if file and file.encoding == "base64" and type(file.content) == "string" then
                local raw = Base64.decode(file.content:gsub("%s", ""))
                local data = raw and json.decode(raw)
                if valid(data, sha) and data.timestamp > since then
                    latest, since = data, data.timestamp
                end
            end
        end
    end
    return latest
end

function Progress:review(sha, timestamp)
    self.books[sha] = self.books[sha] or {}
    self.books[sha].reviewed = math.max(self.books[sha].reviewed or 0, timestamp)
    self:save()
end

function Progress.target(doc, data)
    local xp = data.xpointer
    if type(xp) == "string" and #xp <= 2048 and xp:match("^/body/[%w%[%]()./_%-]+$") then
        local ok, found = pcall(doc.isXPointerInDocument, doc, xp)
        if ok and found then return "GotoXPointer", xp end
    end
    if type(data.passage) == "string" and #data.passage >= 24 and #data.passage <= 288 then
        local ok, hits = pcall(doc.findAllText, doc, data.passage, false, 0, 2, false, 0)
        if ok and type(hits) == "table" and #hits == 1 and hits[1].start then
            return "GotoXPointer", hits[1].start
        end
    end
    return "GotoPercent", data.progress * 100
end

return Progress
