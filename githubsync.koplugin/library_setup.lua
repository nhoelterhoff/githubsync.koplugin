--[[--
Fills a new reading library on GitHub with instructions for AI agents and a few guide books.

Pagefold, the iPhone reader, creates the same layout, so either app can be set
up first. The files come from Pagefold's public repository rather than from a
copy in this plugin: reading progress is matched by an EPUB's blob SHA, so both
apps have to add the same bytes.
]]

local Fs = require("fsutil")
local GitHubAPI = require("github_api")

local LibrarySetup = {}

LibrarySetup.NAME = "my-library"
LibrarySetup.DESCRIPTION = "Books and notes for KOReader and Pagefold"
-- Used when GitHub does not let the plugin create the repository.
LibrarySetup.NEW_REPO_URL = "https://github.com/new?name=my-library&visibility=private&owner=%40me"
LibrarySetup.SOURCE = { owner = "nhoelterhoff", repo = "pagefold", branch = "main" }
-- `book` is a name in the EPUB folder, `path` a place in the repository.
LibrarySetup.FILES = {
    { path = "README.md", source = "app/library/README.md" },
    { path = "AGENTS.md", source = "app/library/AGENTS.md" },
    { path = "CLAUDE.md", source = "app/library/CLAUDE.md" },
    { path = ".agents/skills/daily-edition/SKILL.md", source = "app/library/skills/daily-edition/SKILL.md" },
    { path = ".claude/skills/daily-edition/SKILL.md", source = "app/library/skills/daily-edition/claude.md" },
    { path = ".agents/skills/handle-notes/SKILL.md", source = "app/library/skills/handle-notes/SKILL.md" },
    { path = ".claude/skills/handle-notes/SKILL.md", source = "app/library/skills/handle-notes/claude.md" },
    { book = "Reading in Pagefold.epub", source = "app/guides/reading.epub" },
    { book = "Your Library on GitHub.epub", source = "app/guides/library.epub" },
    { book = "The Daily Edition - Sample.epub", source = "app/guides/sample.epub" },
}

local ATTEMPTS = 4

--- What is left to do in a new library. Saved, so an interrupted setup continues with the next sync.
function LibrarySetup.pending(full_name, with_files)
    local files = {}
    for i = 1, with_files and #LibrarySetup.FILES or 0 do
        files[i] = LibrarySetup.FILES[i].source
    end
    return { repo = full_name, files = files }
end

--- GitHub can take a moment until a new repository answers, or while it stores the last commit.
local function patiently(sleep, fn)
    local ok, err, code
    for attempt = 1, ATTEMPTS do
        ok, err, code = fn()
        if ok or (code ~= 404 and code ~= 409) then
            break
        end
        if attempt < ATTEMPTS then
            sleep(1)
        end
    end
    return ok, err, code
end

--- Neither app can list a repository without a commit, so an empty one gets its first file.
function LibrarySetup.start(api, pending, opts)
    if pending.started then
        return true
    end
    local ok, err, code = patiently(opts.sleep, function()
        local empty, eerr, ecode = api:is_empty()
        if empty == nil then
            return nil, eerr, ecode
        elseif not empty then
            return true
        end
        return api:add_books_folder()
    end)
    if not ok then
        return nil, err, code
    end
    pending.started = true
    opts.save(pending)
    return true
end

local function find_file(source)
    for i = 1, #LibrarySetup.FILES do
        if LibrarySetup.FILES[i].source == source then
            return LibrarySetup.FILES[i]
        end
    end
end

local function add_file(api, file, opts)
    local path = file.path or ((api.config.epubs_path or "epubs") .. "/" .. file.book)
    local existing, merr, mcode = api:get_file_meta(path)
    if existing then
        return true
    elseif merr then
        return nil, merr, mcode
    end
    local source = GitHubAPI:new({
        owner = LibrarySetup.SOURCE.owner,
        repo = LibrarySetup.SOURCE.repo,
        branch = LibrarySetup.SOURCE.branch,
        token = "", -- public files: the user's token stays with the user's repository
        api_base = api.config.api_base,
        tls_verify = api.config.tls_verify,
    }, api.http_request)
    local ok, derr = source:download_file(file.source, opts.tmp_path)
    if not ok then
        if tostring(derr):find("HTTP 404", 1, true) then
            return true -- no longer there, so do not ask for it at every sync
        end
        return nil, derr
    end
    local data = Fs.read(opts.tmp_path)
    Fs.remove(opts.tmp_path)
    if not data or data == "" or (file.book and data:sub(1, 2) ~= "PK") then
        return nil, "the download of " .. path .. " is damaged"
    end
    return patiently(opts.sleep, function()
        return api:put_file(path, data, "Add " .. (file.book or path), false)
    end)
end

--- Add each file once. Whoever deletes or archives one later does not get it back.
function LibrarySetup.add_files(api, pending, opts)
    local total = #pending.files
    while #pending.files > 0 do
        if opts.on_progress then
            opts.on_progress({ stage = "library", current = total - #pending.files + 1, total = total })
        end
        local file = find_file(pending.files[1])
        if file then
            local ok, err, code = add_file(api, file, opts)
            if not ok then
                return nil, err, code
            end
        end
        table.remove(pending.files, 1)
        opts.save(pending)
    end
    return true
end

return LibrarySetup
