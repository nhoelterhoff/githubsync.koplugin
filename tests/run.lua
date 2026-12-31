#!/usr/bin/env lua
--[[--
Desktop test suite for githubsync.koplugin.
Run with: lua tests/run.lua   or   luajit tests/run.lua
]]

local function script_dir()
    local src = debug.getinfo(1, "S").source
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    return src:match("^(.*)/[^/]+$") or "."
end

local TESTS_DIR = script_dir()
local ROOT = TESTS_DIR .. "/.."
local PLUGIN = ROOT .. "/githubsync.koplugin"

package.path = PLUGIN .. "/?.lua;" .. TESTS_DIR .. "/?.lua;" .. package.path

local Config = require("config")
local Auth = require("auth")
local Base64 = require("base64")
local Hash = require("hash")
local Parser = require("lua_parser")
local Highlights = require("highlights")
local NotesExport = require("notes_export")
local Fs = require("fsutil")
local GitHubAPI = require("github_api")
local ProgressDialog = require("progress_dialog")
local SyncEngine = require("sync_engine")
local Updater = require("updater")
local Json = require("json")
local MockGitHub = require("mock_github")

local passed, failed = 0, 0
local failures = {}

local function fail(name, msg)
    failed = failed + 1
    failures[#failures + 1] = name .. ": " .. msg
    io.stderr:write("FAIL  " .. name .. "\n      " .. msg .. "\n")
end

local function ok(name)
    passed = passed + 1
    io.stdout:write("PASS  " .. name .. "\n")
end

local function assert_eq(name, actual, expected)
    if actual ~= expected then
        fail(name, "expected " .. tostring(expected) .. ", got " .. tostring(actual))
        return false
    end
    return true
end

local function assert_true(name, value, msg)
    if not value then
        fail(name, msg or "expected truthy value")
        return false
    end
    return true
end

local function assert_contains(name, haystack, needle)
    if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
        fail(name, "expected to find " .. tostring(needle) .. " in " .. tostring(haystack))
        return false
    end
    return true
end

local function tempdir()
    local dir = os.tmpname()
    os.remove(dir)
    assert(Fs.mkdir_p(dir))
    return dir
end

local function write(path, data)
    assert(Fs.atomic_write(path, data))
end

-- ---------------------------------------------------------------------------
-- Config loading
-- ---------------------------------------------------------------------------

local function test_config_defaults_and_override()
    local name = "config loading, defaults, and search order"
    local settings = tempdir()
    local plugin = tempdir()

    write(Fs.join(plugin, "githubsync_config.lua"), [[
return {
    owner = "plugin-owner",
    repo = "plugin-repo",
    token = "plugin-token",
    branch = "develop",
}
]])
    write(Fs.join(settings, "githubsync_config.lua"), [[
return {
    owner = "settings-owner",
    repo = "settings-repo",
    token = "settings-token",
    epubs_path = "books",
    auto_sync = false,
    min_sync_interval_sec = 60,
}
]])

    local cfg, err = Config.load({
        settings_dir = settings,
        plugin_dir = plugin,
        platform = "kindle",
    })
    if not cfg then
        fail(name, err)
        return
    end
    local good = true
    good = assert_eq(name .. " owner", cfg.owner, "settings-owner") and good
    good = assert_eq(name .. " repo", cfg.repo, "settings-repo") and good
    good = assert_eq(name .. " token", cfg.token, "settings-token") and good
    good = assert_eq(name .. " branch default", cfg.branch, "main") and good
    good = assert_eq(name .. " epubs_path", cfg.epubs_path, "books") and good
    good = assert_eq(name .. " notes_path default", cfg.notes_path, "notes") and good
    good = assert_eq(name .. " notes default on", cfg.sync_notes and cfg.auto_sync_notes, true) and good
    good = assert_eq(name .. " progress default on", cfg.sync_progress, true) and good
    good = assert_eq(name .. " progress opt-out", Config.normalize({sync_progress = false}).sync_progress, false) and good
    good = assert_eq(name .. " progress menu opt-out", Config.apply_overrides(cfg, {sync_progress = false}).sync_progress, false) and good
    local custom = Config.normalize({ notes_path = "/a/b/", sync_notes = false }) -- pragma: allowlist secret
    good = assert_eq(name .. " notes_path trimmed", custom.notes_path, "a/b") and good
    good = assert_eq(name .. " empty notes_path", Config.normalize({ notes_path = "/" }).notes_path, "notes") and good
    good = assert_eq(name .. " notes override",
        Config.apply_overrides(custom, { sync_notes = true }).sync_notes, true) and good
    good = assert_eq(name .. " highlights default", cfg.highlights_path, "highlights") and good
    good = assert_eq(name .. " auto_sync", cfg.auto_sync, false) and good
    good = assert_eq(name .. " interval", cfg.min_sync_interval_sec, 60) and good
    good = assert_eq(name .. " kindle download dir", cfg.download_dir, "/mnt/us/documents/Daily") and good
    good = assert_eq(name .. " mirror_delete default", cfg.mirror_delete, true) and good
    good = assert_eq(name .. " archive_on_read default", cfg.archive_on_read, true) and good
    good = assert_eq(name .. " archive_path default", cfg.archive_path, "archive") and good
    good = assert_eq(name .. " archive threshold default", cfg.archive_percent_threshold, 0.95) and good
    good = assert_eq(name .. " auto_update default", cfg.auto_update, true) and good
    good = assert_eq(name .. " plugin_repo default", cfg.plugin_repo, "nhoelterhoff/githubsync.koplugin") and good
    good = assert_eq(name .. " plugin_branch default", cfg.plugin_branch, "main") and good

    local overridden = Config.apply_overrides(cfg, {
        auto_sync = true,
        auto_update = false,
        download_dir = "/tmp/custom-daily",
        mirror_delete = false,
        archive_on_read = false,
    })
    good = assert_eq(name .. " override auto_sync", overridden.auto_sync, true) and good
    good = assert_eq(name .. " override auto_update", overridden.auto_update, false) and good
    good = assert_eq(name .. " override download_dir", overridden.download_dir, "/tmp/custom-daily") and good
    good = assert_eq(name .. " override mirror_delete", overridden.mirror_delete, false) and good
    good = assert_eq(name .. " override archive_on_read", overridden.archive_on_read, false) and good

    local configured = Config.is_configured(cfg)
    good = assert_true(name .. " configured", configured) and good

    local example = Config.normalize({
        owner = "your-github-username",
        repo = "koreader-library",
        token = "github_pat_xxx",
    }, { platform = "kobo" })
    local ready, reason = Config.is_configured(example)
    good = assert_eq(name .. " example rejected", ready, false) and good
    good = assert_true(name .. " example reason", reason) and good
    good = assert_eq(name .. " kobo download dir", example.download_dir, "/mnt/onboard/Daily") and good

    Fs.remove_tree(settings)
    Fs.remove_tree(plugin)
    if good then ok(name) end
end

local function test_config_plugin_fallback()
    local name = "config falls back to plugin directory"
    local settings = tempdir()
    local plugin = tempdir()
    write(Fs.join(plugin, "githubsync_config.lua"), [[
return { owner = "from-plugin", repo = "books", token = "abc123", download_dir = "/tmp/from-plugin" }
]])
    local cfg, err = Config.load({
        settings_dir = settings,
        plugin_dir = plugin,
        platform = "android",
    })
    Fs.remove_tree(settings)
    Fs.remove_tree(plugin)
    if not cfg then
        fail(name, err)
        return
    end
    local good = true
    good = assert_eq(name .. " owner", cfg.owner, "from-plugin") and good
    good = assert_eq(name .. " download_dir", cfg.download_dir, "/tmp/from-plugin") and good
    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Base64
-- ---------------------------------------------------------------------------

local function test_base64()
    local name = "base64 encoding and decoding"
    local vectors = {
        { "", "" },
        { "f", "Zg==" },
        { "fo", "Zm8=" },
        { "foo", "Zm9v" },
        { "hello world", "aGVsbG8gd29ybGQ=" },
        { "KOReader GitHub Sync", "S09SZWFkZXIgR2l0SHViIFN5bmM=" },
    }
    local good = true
    for i = 1, #vectors do
        local raw, encoded = vectors[i][1], vectors[i][2]
        good = assert_eq(name .. " encode " .. raw, Base64.fallback_encode(raw), encoded) and good
        good = assert_eq(name .. " decode " .. encoded, Base64.fallback_decode(encoded), raw) and good
        good = assert_eq(name .. " runtime encode " .. raw, Base64.encode(raw), encoded) and good
        local decoded = Base64.decode(encoded)
        good = assert_eq(name .. " runtime decode " .. encoded, decoded, raw) and good
    end
    local binary = string.char(0, 1, 2, 250, 251, 252, 253, 254, 255)
    local roundtrip = Base64.fallback_decode(Base64.fallback_encode(binary))
    good = assert_eq(name .. " binary roundtrip", roundtrip, binary) and good
    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Parser + highlights
-- ---------------------------------------------------------------------------

local function test_parser_and_highlights()
    local name = "metadata parsing and Markdown rendering"
    local modern, merr = Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_modern.lua")
    if not modern then
        fail(name, "modern parse failed: " .. tostring(merr))
        return
    end
    local extracted = Highlights.extract(modern)
    local md = Highlights.render_markdown(extracted, {
        source_file = "Atomic Habits.epub",
        exported_at = "2026-01-01 00:00:00 UTC",
    })
    local good = true
    good = assert_eq(name .. " modern title", extracted.title, "Atomic Habits") and good
    good = assert_eq(name .. " modern author", extracted.author, "James Clear") and good
    good = assert_eq(name .. " modern item count", #extracted.items, 2) and good
    good = assert_contains(name .. " markdown title", md, "# Atomic Habits") and good
    good = assert_contains(name .. " markdown quote", md, "You do not rise to the level of your goals") and good
    good = assert_contains(name .. " markdown note", md, "Remember this on hard days.") and good
    good = assert_contains(name .. " markdown chapter", md, "### The Fundamentals") and good
    good = assert_contains(name .. " markdown bookmark", md, "## Bookmarks") and good
    good = assert_contains(name .. " markdown page", md, "Page 189") and good

    local legacy, lerr = Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_legacy.lua")
    if not legacy then
        fail(name, "legacy parse failed: " .. tostring(lerr))
        return
    end
    local legacy_ex = Highlights.extract(legacy)
    local legacy_md = Highlights.render_markdown(legacy_ex)
    good = assert_eq(name .. " legacy title", legacy_ex.title, "The Mysterious Affair at Styles") and good
    good = assert_true(name .. " legacy has items", #legacy_ex.items >= 2) and good
    good = assert_contains(name .. " legacy quote", legacy_md, "I sighed. What is it, mon ami?") and good
    good = assert_contains(name .. " legacy note", legacy_md, "A useful clue") and good

    -- Test the dump.lua form with a real newline after backslash:
    local dump_form = "return { [\"text\"] = \"line1\\" .. "\n" .. "line2\" }"
    local parsed_dump, derr = Parser.parse(dump_form)
    good = assert_true(name .. " dump newline parse", parsed_dump, derr) and good
    if parsed_dump then
        good = assert_eq(name .. " dump newline value", parsed_dump.text, "line1\nline2") and good
    end

    local malicious, mal_err = Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_malicious.lua")
    good = assert_eq(name .. " malicious rejected", malicious, nil) and good
    good = assert_true(name .. " malicious error", mal_err) and good

    good = assert_eq(name .. " in-progress is not finished", Highlights.is_finished(modern, 0.95), false) and good
    local complete = Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_complete.lua")
    good = assert_eq(name .. " complete status counts as read", Highlights.is_finished(complete, 0.95), true) and good
    local nearly = Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_finished_percent.lua")
    good = assert_eq(name .. " 96 percent counts as read", Highlights.is_finished(nearly, 0.95), true) and good
    good = assert_eq(name .. " 96 percent below 0.99 stays open", Highlights.is_finished(nearly, 0.99), false) and good

    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Mocked GitHub API + sync engine
-- ---------------------------------------------------------------------------

local function make_engine(tmp, mock, extra_cfg)
    local download_dir = Fs.join(tmp, "Daily")
    local settings_dir = Fs.join(tmp, "settings")
    Fs.mkdir_p(download_dir)
    Fs.mkdir_p(settings_dir)
    local cfg = Config.normalize({
        owner = mock.owner,
        repo = mock.repo,
        branch = mock.branch,
        token = "test-token",
        download_dir = download_dir,
        mirror_delete = true,
        sync_highlights = true,
        sync_stats = true,
    })
    if extra_cfg then
        for k, v in pairs(extra_cfg) do
            cfg[k] = v
        end
    end
    local api = GitHubAPI:new(cfg, function(opts)
        return mock:request(opts)
    end)
    local engine = SyncEngine:new{
        config = cfg,
        api = api,
        state_path = Fs.join(settings_dir, "githubsync_state.json"),
        settings_dir = settings_dir,
    }
    return engine, cfg, download_dir, settings_dir
end

local function test_github_api_and_diff()
    local name = "mocked GitHub API, SHA diffing, and downloads"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/alpha.epub", "EPUB-ALPHA-v1")
    mock:put_local("epubs/nested/beta.epub", "EPUB-BETA-v1")
    mock:put_local("README.md", "not an epub")

    local engine, _, download_dir = make_engine(tmp, mock)
    local info, terr = engine:test_connection()
    local good = true
    good = assert_true(name .. " connection", info, terr) and good

    local listed, lerr = engine.api:list_epubs()
    good = assert_true(name .. " list", listed, lerr) and good
    good = assert_eq(name .. " list count", listed and #listed, 2) and good

    local result, serr = engine:sync()
    good = assert_true(name .. " first sync", result and result.ok, serr or (result and result.last_error)) and good
    good = assert_eq(name .. " downloaded 2", result and result.downloaded, 2) and good
    good = assert_eq(name .. " alpha content", Fs.read(Fs.join(download_dir, "alpha.epub")), "EPUB-ALPHA-v1") and good
    good = assert_eq(name .. " beta content", Fs.read(Fs.join(download_dir, "nested/beta.epub")), "EPUB-BETA-v1") and good

    local second = engine:sync()
    good = assert_eq(name .. " unchanged skip downloads", second.downloaded, 0) and good
    good = assert_eq(name .. " skipped 2", second.skipped, 2) and good

    mock:put_local("epubs/alpha.epub", "EPUB-ALPHA-v2")
    local third = engine:sync()
    good = assert_eq(name .. " changed file re-downloaded", third.downloaded, 1) and good
    good = assert_eq(name .. " alpha updated", Fs.read(Fs.join(download_dir, "alpha.epub")), "EPUB-ALPHA-v2") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_mirror_delete_safety()
    local name = "safe mirror-delete refuses API errors and backs up highlights first"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/keep.epub", "KEEP")
    mock:put_local("epubs/gone.epub", "GONE")

    local engine, _, download_dir = make_engine(tmp, mock)
    local first = engine:sync()
    local good = true
    good = assert_true(name .. " initial sync", first.ok, first.last_error) and good

    -- Attach sidecar metadata to the book that will disappear remotely.
    local gone = Fs.join(download_dir, "gone.epub")
    local sdr = gone:gsub("%.epub$", ".sdr")
    Fs.mkdir_p(sdr)
    local fixture = Fs.read(TESTS_DIR .. "/fixtures/metadata_modern.lua")
    write(Fs.join(sdr, "metadata.epub.lua"), fixture)

    -- Unmanaged local file must survive mirror delete.
    write(Fs.join(download_dir, "sideloaded.epub"), "USER-FILE")

    -- Remote listing failure must not delete anything.
    mock.files["epubs/gone.epub"] = nil
    mock.fail_list = true
    local failed_sync = engine:sync()
    good = assert_eq(name .. " api error not ok", failed_sync.ok, false) and good
    good = assert_true(name .. " gone.epub still present after API error", Fs.is_file(gone)) and good
    good = assert_true(name .. " keep.epub still present after API error", Fs.is_file(Fs.join(download_dir, "keep.epub"))) and good
    mock.fail_list = false

    -- Highlight upload failure must also block delete.
    mock.fail_put = true
    local blocked = engine:sync()
    good = assert_true(name .. " gone.epub kept when backup fails", Fs.is_file(gone)) and good
    good = assert_eq(name .. " no delete when backup fails", blocked.deleted, 0) and good
    mock.fail_put = false

    local deleted = engine:sync()
    good = assert_true(name .. " delete sync ok", deleted.ok, deleted.last_error) and good
    good = assert_eq(name .. " deleted count", deleted.deleted, 1) and good
    good = assert_eq(name .. " gone.epub removed", Fs.is_file(gone), false) and good
    good = assert_eq(name .. " sidecar removed", Fs.is_dir(sdr), false) and good
    good = assert_true(name .. " keep.epub remains", Fs.is_file(Fs.join(download_dir, "keep.epub"))) and good
    good = assert_true(name .. " unmanaged file remains", Fs.is_file(Fs.join(download_dir, "sideloaded.epub"))) and good

    local slug = Highlights.slugify("Atomic Habits - James Clear")
    local md = mock:get("highlights/" .. slug .. ".md")
    local meta = mock:get("metadata/" .. slug .. ".metadata.lua")
    good = assert_true(name .. " markdown uploaded before delete", md) and good
    good = assert_true(name .. " raw metadata uploaded before delete", meta) and good
    if md then
        good = assert_contains(name .. " uploaded quote", md, "You do not rise to the level of your goals") and good
    end

    -- Path escape must be refused.
    local escaped_ok = Fs.is_within("/tmp/outside.epub", download_dir)
    good = assert_eq(name .. " outside path rejected", escaped_ok, false) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function attach_sidecar(download_dir, filename, fixture)
    local epub = Fs.join(download_dir, filename)
    local sdr = epub:gsub("%.epub$", ".sdr")
    Fs.mkdir_p(sdr)
    write(Fs.join(sdr, "metadata.epub.lua"), Fs.read(TESTS_DIR .. "/fixtures/" .. fixture))
    return epub, sdr
end

local function test_archive_on_read_happy_path()
    local name = "archive-on-read moves finished books to archive/ and leaves others"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/done.epub", "EPUB-DONE")
    mock:put_local("epubs/reading.epub", "EPUB-READING")
    mock:put_local("epubs/fresh.epub", "EPUB-FRESH")

    local engine, _, download_dir = make_engine(tmp, mock)
    local first = engine:sync()
    local good = true
    good = assert_true(name .. " initial sync", first.ok, first.last_error) and good

    attach_sidecar(download_dir, "done.epub", "metadata_complete.lua")
    attach_sidecar(download_dir, "reading.epub", "metadata_modern.lua")

    local second = engine:sync()
    good = assert_true(name .. " archive sync", second.ok, second.last_error) and good
    good = assert_eq(name .. " archived count", second.archived, 1) and good
    good = assert_eq(name .. " remote epubs/done removed", mock:get("epubs/done.epub"), nil) and good
    good = assert_eq(name .. " archive copy", mock:get("archive/done.epub"), "EPUB-DONE") and good
    good = assert_eq(name .. " local finished book removed", Fs.is_file(Fs.join(download_dir, "done.epub")), false) and good
    good = assert_eq(name .. " local sidecar removed", Fs.is_dir(Fs.join(download_dir, "done.sdr")), false) and good
    good = assert_true(name .. " in-progress stays local", Fs.is_file(Fs.join(download_dir, "reading.epub"))) and good
    good = assert_true(name .. " unread stays local", Fs.is_file(Fs.join(download_dir, "fresh.epub"))) and good
    good = assert_eq(name .. " in-progress stays remote", mock:get("epubs/reading.epub"), "EPUB-READING") and good
    good = assert_eq(name .. " unread stays remote", mock:get("epubs/fresh.epub"), "EPUB-FRESH") and good

    local slug = Highlights.slugify("Atomic Habits - James Clear")
    good = assert_true(name .. " highlights backed up", mock:get("highlights/" .. slug .. ".md")) and good
    good = assert_true(name .. " metadata backed up", mock:get("metadata/" .. slug .. ".metadata.lua")) and good

    local state = engine:load_state()
    good = assert_eq(name .. " state dropped archived file", state.files["done.epub"], nil) and good
    good = assert_true(name .. " state kept in-progress file", state.files["reading.epub"]) and good

    -- A later sync must not re-download the archived book.
    local third = engine:sync()
    good = assert_eq(name .. " archived book not re-downloaded", third.downloaded, 0) and good
    good = assert_eq(name .. " archived book stays gone locally", Fs.is_file(Fs.join(download_dir, "done.epub")), false) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_archive_on_read_percent_threshold()
    local name = "archive-on-read uses percent_finished threshold"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/earthsea.epub", "EPUB-EARTHSEA")
    local engine, _, download_dir = make_engine(tmp, mock)
    engine:sync()
    attach_sidecar(download_dir, "earthsea.epub", "metadata_finished_percent.lua")
    local result = engine:sync()
    local good = true
    good = assert_true(name .. " sync ok", result.ok, result.last_error) and good
    good = assert_eq(name .. " archived", result.archived, 1) and good
    good = assert_eq(name .. " moved to archive", mock:get("archive/earthsea.epub"), "EPUB-EARTHSEA") and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_archive_upload_failure_rolls_back()
    local name = "archive-on-read keeps the book if archive upload fails"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/done.epub", "EPUB-DONE")
    local engine, _, download_dir = make_engine(tmp, mock)
    engine:sync()
    local epub, sdr = attach_sidecar(download_dir, "done.epub", "metadata_complete.lua")
    mock.fail_put_paths["archive/done.epub"] = true

    local result = engine:sync()
    local good = true
    good = assert_eq(name .. " sync reports error", result.ok, false) and good
    good = assert_eq(name .. " nothing archived", result.archived, 0) and good
    good = assert_true(name .. " local EPUB kept", Fs.is_file(epub)) and good
    good = assert_true(name .. " local sidecar kept", Fs.is_dir(sdr)) and good
    good = assert_eq(name .. " remote epubs kept", mock:get("epubs/done.epub"), "EPUB-DONE") and good
    good = assert_eq(name .. " archive not created", mock:get("archive/done.epub"), nil) and good
    local state = engine:load_state()
    good = assert_true(name .. " state kept", state.files["done.epub"]) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_archive_remote_delete_failure_rolls_back()
    local name = "archive-on-read keeps the local book if remote epubs delete fails"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/done.epub", "EPUB-DONE")
    local engine, _, download_dir = make_engine(tmp, mock)
    engine:sync()
    local epub, sdr = attach_sidecar(download_dir, "done.epub", "metadata_complete.lua")
    mock.fail_delete_paths["epubs/done.epub"] = true

    local result = engine:sync()
    local good = true
    good = assert_eq(name .. " sync reports error", result.ok, false) and good
    good = assert_eq(name .. " nothing counted archived", result.archived, 0) and good
    good = assert_true(name .. " local EPUB kept", Fs.is_file(epub)) and good
    good = assert_true(name .. " local sidecar kept", Fs.is_dir(sdr)) and good
    good = assert_eq(name .. " remote epubs kept", mock:get("epubs/done.epub"), "EPUB-DONE") and good
    -- Upload may have succeeded; the important part is that local/remote source copies remain.
    local state = engine:load_state()
    good = assert_true(name .. " state kept", state.files["done.epub"]) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_archive_disabled_leaves_finished_books()
    local name = "finished books stay put when archive_on_read is off"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/done.epub", "EPUB-DONE")
    local engine, _, download_dir = make_engine(tmp, mock, { archive_on_read = false })
    engine:sync()
    attach_sidecar(download_dir, "done.epub", "metadata_complete.lua")
    local result = engine:sync()
    local good = true
    good = assert_true(name .. " sync ok", result.ok, result.last_error) and good
    good = assert_eq(name .. " not archived", result.archived, 0) and good
    good = assert_true(name .. " local kept", Fs.is_file(Fs.join(download_dir, "done.epub"))) and good
    good = assert_eq(name .. " remote kept", mock:get("epubs/done.epub"), "EPUB-DONE") and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_stats_backup()
    local name = "reading stats upload skips missing or unchanged files"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/one.epub", "ONE")
    local engine, _, _, settings_dir = make_engine(tmp, mock)
    local first = engine:sync()
    local good = true
    good = assert_eq(name .. " missing stats skipped", first.stats_backed_up, false) and good

    write(Fs.join(settings_dir, "statistics.sqlite3"), "SQLITE-STATS-v1")
    local second = engine:sync()
    good = assert_eq(name .. " stats uploaded", second.stats_backed_up, true) and good
    good = assert_eq(name .. " remote stats", mock:get("stats/statistics.sqlite3"), "SQLITE-STATS-v1") and good

    local third = engine:sync()
    good = assert_eq(name .. " unchanged stats skipped", third.stats_backed_up, false) and good

    write(Fs.join(settings_dir, "statistics.sqlite3"), "SQLITE-STATS-v2")
    local fourth = engine:sync()
    good = assert_eq(name .. " changed stats uploaded", fourth.stats_backed_up, true) and good
    good = assert_eq(name .. " remote stats updated", mock:get("stats/statistics.sqlite3"), "SQLITE-STATS-v2") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_sha256()
    local name = "sha256 helper"
    local good = true
    good = assert_eq(name .. " empty", Hash.sha256(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") and good
    good = assert_eq(name .. " abc", Hash.sha256("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") and good
    good = assert_eq(name .. " 56 bytes", Hash.sha256(string.rep("a", 56)), "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a") and good
    good = assert_eq(name .. " 300KB", Hash.sha256(string.rep("a", 300000)), "12e1b9b179b29a4f7e5889b185d7ac71bff0ad1f49a7b391d0911b737a0f5381") and good
    if good then ok(name) end
end

local function test_api_base_override()
    local name = "api_base and github_api_base config override"
    local good = true

    local def = Config.normalize({})
    good = assert_eq(name .. " default empty", def.api_base, "") and good

    local c1 = Config.normalize({ api_base = "http://127.0.0.1:8765///" })
    good = assert_eq(name .. " api_base trimmed", c1.api_base, "http://127.0.0.1:8765") and good

    local c2 = Config.normalize({ github_api_base = "https://ghe.example.com/api/v3/" })
    good = assert_eq(name .. " github_api_base fallback", c2.api_base, "https://ghe.example.com/api/v3") and good

    local c3 = Config.normalize({ api_base = "ftp://bad.example.com" })
    good = assert_eq(name .. " invalid scheme rejected", c3.api_base, "") and good

    local api_default = GitHubAPI:new({ owner = "o", repo = "r", branch = "main" })
    good = assert_eq(name .. " default root", api_default:api_root(), "https://api.github.com") and good
    good = assert_eq(name .. " default repo_url", api_default:repo_url(""), "https://api.github.com/repos/o/r") and good

    local api_custom = GitHubAPI:new({ owner = "o", repo = "r", branch = "main", api_base = c1.api_base })
    good = assert_eq(name .. " custom root", api_custom:api_root(), "http://127.0.0.1:8765") and good
    good = assert_eq(name .. " custom repo_url", api_custom:repo_url("/releases/latest"), "http://127.0.0.1:8765/repos/o/r/releases/latest") and good

    local updater = Updater:new({ config = c1 })
    local uapi = updater:make_api()
    good = assert_eq(name .. " updater inherits api_base", uapi:api_root(), "http://127.0.0.1:8765") and good

    if good then ok(name) end
end

local function test_sha256_large_payloads()
    local name = "sha256 handles large payloads (256 KB and 1 MB) without LuaJIT slice overflow"
    local tmp = tempdir()
    local good = true

    local payload_256k = string.rep("a", 256 * 1024)
    local expected_256k = "dd3dde87623d9a6b354c68c943d189c89c63652d945e7bbdf0986cae91a49521"
    good = assert_eq(name .. " 256KB string", Hash.sha256(payload_256k), expected_256k) and good

    local file_256k = Fs.join(tmp, "stats_256k.bin")
    write(file_256k, payload_256k)
    good = assert_eq(name .. " 256KB file", Hash.file(file_256k), expected_256k) and good

    local payload_1m = string.rep("a", 1024 * 1024)
    local expected_1m = "9bc1b2a288b26af7257a36277ae3816a7d4f16e89c1e7e77d0a5c48bad62b360"
    good = assert_eq(name .. " 1MB string", Hash.sha256(payload_1m), expected_1m) and good

    local file_1m = Fs.join(tmp, "stats_1m.bin")
    write(file_1m, payload_1m)
    good = assert_eq(name .. " 1MB file", Hash.file(file_1m), expected_1m) and good

    local byte_block = {}
    for i = 0, 255 do
        byte_block[i + 1] = string.char(i)
    end
    local binary_256k = string.rep(table.concat(byte_block), 1024)
    local expected_bin = "2312394bd99545d9de131c24efb781e765ac1aec243f2ed9347597a793a415e9"
    good = assert_eq(name .. " 256KB binary string", Hash.sha256(binary_256k), expected_bin) and good

    local file_bin = Fs.join(tmp, "binary_256k.bin")
    write(file_bin, binary_256k)
    good = assert_eq(name .. " 256KB binary file", Hash.file(file_bin), expected_bin) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_json_roundtrip()
    local name = "json fallback encode/decode"
    local encoded = Json.encode({ message = "hi", n = 2, ok = true })
    local decoded = Json.decode(encoded)
    local good = true
    good = assert_eq(name .. " message", decoded.message, "hi") and good
    good = assert_eq(name .. " n", decoded.n, 2) and good
    good = assert_eq(name .. " ok", decoded.ok, true) and good
    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Plugin self-updater
-- ---------------------------------------------------------------------------

local function setup_updater_env(tmp, mock, extra_cfg)
    local plugin_dir = Fs.join(tmp, "githubsync.koplugin")
    local settings_dir = Fs.join(tmp, "settings")
    Fs.mkdir_p(plugin_dir)
    Fs.mkdir_p(settings_dir)

    write(Fs.join(plugin_dir, "_meta.lua"), "return { fullname = 'GitHub Sync v1' }\n")
    write(Fs.join(plugin_dir, "main.lua"), "return { version = 1 }\n")
    write(Fs.join(plugin_dir, "helper.lua"), "return { v = 1 }\n")
    write(Fs.join(plugin_dir, "githubsync_config.lua"), "return { owner = 'me', repo = 'books', token = 'secret-keep-me' }\n")

    local cfg = Config.normalize({
        auto_update = true,
        update_channel = "main",
        plugin_repo = mock.owner .. "/" .. mock.repo,
        plugin_branch = mock.branch,
        token = "",
    })
    if extra_cfg then
        for k, v in pairs(extra_cfg) do
            cfg[k] = v
        end
    end

    local state_path = Fs.join(settings_dir, "githubsync_state.json")
    local updater = Updater:new{
        config = cfg,
        plugin_dir = plugin_dir,
        state_path = state_path,
        http_request = function(opts)
            return mock:request(opts)
        end,
    }
    return updater, plugin_dir, state_path
end

local function populate_remote_plugin(mock, version_num)
    mock:put_local("githubsync.koplugin/_meta.lua", "return { fullname = 'GitHub Sync v" .. version_num .. "' }\n")
    mock:put_local("githubsync.koplugin/main.lua", "return { version = " .. version_num .. " }\n")
    mock:put_local("githubsync.koplugin/helper.lua", "return { v = " .. version_num .. " }\n")
    mock:put_local("README.md", "repo readme outside plugin dir\n")
end

local function test_updater_up_to_date_noop()
    local name = "updater up-to-date check is a no-op"
    local tmp = tempdir()
    local sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
    })
    populate_remote_plugin(mock, 2)
    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock)

    write(state_path, Json.encode({ plugin_commit_sha = sha, files = { ["a.epub"] = { sha = "x" } } }))

    local res = updater:check_and_update()
    local good = true
    good = assert_true(name .. " ok", res.ok, res.error) and good
    good = assert_eq(name .. " not updated", res.updated, false) and good
    good = assert_eq(name .. " up_to_date", res.up_to_date, true) and good
    good = assert_eq(name .. " sha", res.sha, sha) and good
    good = assert_eq(name .. " only 1 HTTP request", #mock.requests, 1) and good
    good = assert_eq(name .. " unauthenticated request omits Authorization", mock.requests[1].headers["Authorization"], nil) and good
    good = assert_contains(name .. " local main untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_downloads_swaps_and_preserves_config()
    local name = "updater downloads and swaps files while preserving githubsync_config.lua"
    local tmp = tempdir()
    local sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
    })
    populate_remote_plugin(mock, 2)
    -- Even if a remote githubsync_config.lua exists in the repo, it must never be installed.
    mock:put_local("githubsync.koplugin/githubsync_config.lua", "return { token = 'OVERWRITTEN' }\n")

    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock)
    write(state_path, Json.encode({
        plugin_commit_sha = "1111111111111111111111111111111111111111",
        files = { ["keep.epub"] = { sha = "abc" } },
    }))

    local res = updater:check_and_update()
    local good = true
    good = assert_true(name .. " ok", res.ok, res.error) and good
    good = assert_eq(name .. " updated", res.updated, true) and good
    good = assert_eq(name .. " sha recorded", res.sha, sha) and good
    good = assert_eq(name .. " files_updated count", res.files_updated, 3) and good
    good = assert_contains(name .. " main.lua updated", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 2") and good
    good = assert_contains(name .. " helper.lua updated", Fs.read(Fs.join(plugin_dir, "helper.lua")), "v = 2") and good
    good = assert_contains(name .. " _meta.lua updated", Fs.read(Fs.join(plugin_dir, "_meta.lua")), "v2") and good
    good = assert_contains(name .. " githubsync_config.lua preserved", Fs.read(Fs.join(plugin_dir, "githubsync_config.lua")), "secret-keep-me") and good
    good = assert_eq(name .. " staging dir cleaned up", Fs.exists(Fs.join(plugin_dir, Updater.STAGE_DIRNAME)), false) and good

    local saved = Json.decode(Fs.read(state_path))
    good = assert_eq(name .. " state plugin_commit_sha persisted", saved.plugin_commit_sha, sha) and good
    good = assert_true(name .. " state files preserved", saved.files and saved.files["keep.epub"] and saved.files["keep.epub"].sha == "abc") and good

    -- Subsequent check is now a no-op.
    local req_before = #mock.requests
    local second = updater:check_and_update()
    good = assert_true(name .. " second check ok", second.ok) and good
    good = assert_eq(name .. " second check up_to_date", second.up_to_date, true) and good
    good = assert_eq(name .. " second check single request", #mock.requests - req_before, 1) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_aborts_on_lua_syntax_error()
    local name = "updater aborts cleanly on loadfile() syntax failure"
    local tmp = tempdir()
    local old_sha = "1111111111111111111111111111111111111111"
    local bad_sha = "cccccccccccccccccccccccccccccccccccccccc"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = bad_sha,
    })
    populate_remote_plugin(mock, 3)
    mock:put_local("githubsync.koplugin/helper.lua", "return { broken = ( }\n")

    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock)
    write(state_path, Json.encode({ plugin_commit_sha = old_sha }))

    local res = updater:check_and_update()
    local good = true
    good = assert_eq(name .. " ok is false", res.ok, false) and good
    good = assert_eq(name .. " updated is false", res.updated, false) and good
    good = assert_contains(name .. " error mentions syntax check", res.error, "syntax check failed") and good
    good = assert_contains(name .. " main.lua untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good
    good = assert_contains(name .. " helper.lua untouched", Fs.read(Fs.join(plugin_dir, "helper.lua")), "v = 1") and good
    good = assert_contains(name .. " config untouched", Fs.read(Fs.join(plugin_dir, "githubsync_config.lua")), "secret-keep-me") and good
    good = assert_eq(name .. " staging dir cleaned up", Fs.exists(Fs.join(plugin_dir, Updater.STAGE_DIRNAME)), false) and good

    local saved = Json.decode(Fs.read(state_path))
    good = assert_eq(name .. " state sha unchanged", saved.plugin_commit_sha, old_sha) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_aborts_on_http_failure()
    local name = "updater aborts cleanly on HTTP failure"
    local tmp = tempdir()
    local old_sha = "1111111111111111111111111111111111111111"
    local new_sha = "dddddddddddddddddddddddddddddddddddddddd"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = new_sha,
    })
    populate_remote_plugin(mock, 4)
    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock)
    write(state_path, Json.encode({ plugin_commit_sha = old_sha }))

    local good = true

    -- 1. Commit SHA fetch failure
    mock.fail_commit = true
    local res1 = updater:check_and_update()
    good = assert_eq(name .. " commit fail ok false", res1.ok, false) and good
    good = assert_eq(name .. " commit fail updated false", res1.updated, false) and good
    good = assert_contains(name .. " commit fail main untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good
    mock.fail_commit = false

    -- 2. Partial download failure (main.lua fails after _meta.lua succeeds)
    mock.fail_download_paths["githubsync.koplugin/main.lua"] = true
    local res2 = updater:check_and_update()
    good = assert_eq(name .. " download fail ok false", res2.ok, false) and good
    good = assert_eq(name .. " download fail updated false", res2.updated, false) and good
    good = assert_contains(name .. " download fail error", res2.error, "download failed") and good
    good = assert_contains(name .. " _meta.lua untouched", Fs.read(Fs.join(plugin_dir, "_meta.lua")), "v1") and good
    good = assert_contains(name .. " main.lua untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good
    good = assert_eq(name .. " staging dir cleaned up", Fs.exists(Fs.join(plugin_dir, Updater.STAGE_DIRNAME)), false) and good

    local saved = Json.decode(Fs.read(state_path))
    good = assert_eq(name .. " state sha unchanged", saved.plugin_commit_sha, old_sha) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_auto_update_disabled()
    local name = "updater skips when auto_update is false and allows forced manual check"
    local tmp = tempdir()
    local new_sha = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = new_sha,
    })
    populate_remote_plugin(mock, 5)
    local updater, plugin_dir = setup_updater_env(tmp, mock, { auto_update = false })

    local good = true
    local skipped = updater:check_and_update()
    good = assert_true(name .. " skipped ok", skipped.ok) and good
    good = assert_eq(name .. " skipped flag", skipped.skipped, true) and good
    good = assert_eq(name .. " not updated", skipped.updated, false) and good
    good = assert_eq(name .. " zero HTTP requests", #mock.requests, 0) and good
    good = assert_contains(name .. " local main untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good

    -- Manual check (force = true) still runs when auto_update = false.
    local forced = updater:check_and_update({ force = true })
    good = assert_true(name .. " forced ok", forced.ok, forced.error) and good
    good = assert_eq(name .. " forced updated", forced.updated, true) and good
    good = assert_contains(name .. " local main updated on force", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 5") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_releases_channel()
    local name = "updater releases channel downloads latest tag and records version"
    local tmp = tempdir()
    local sha = "ffffffffffffffffffffffffffffffffffffffff"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
        latest_release = {
            tag_name = "v0.2.0",
            name = "v0.2.0",
            target_commitish = "main",
        },
    })
    populate_remote_plugin(mock, 6)
    mock:put_local(
        "githubsync.koplugin/_meta.lua",
        "return { fullname = 'GitHub Sync', version = '0.2.0' }\n"
    )
    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock, {
        update_channel = "releases",
    })

    local res = updater:check_and_update()
    local good = true
    good = assert_true(name .. " ok", res.ok, res.error) and good
    good = assert_eq(name .. " updated", res.updated, true) and good
    good = assert_eq(name .. " version tag", res.version, "v0.2.0") and good
    good = assert_eq(name .. " sha", res.sha, sha) and good
    good = assert_eq(name .. " installed version", Updater.read_installed_version(plugin_dir), "0.2.0") and good

    local saved = Json.decode(Fs.read(state_path))
    good = assert_eq(name .. " state plugin_version", saved.plugin_version, "v0.2.0") and good
    good = assert_eq(name .. " state plugin_commit_sha", saved.plugin_commit_sha, sha) and good

    -- Subsequent check is a no-op.
    local second = updater:check_and_update()
    good = assert_true(name .. " second ok", second.ok) and good
    good = assert_eq(name .. " second up_to_date", second.up_to_date, true) and good
    good = assert_eq(name .. " second version", second.version, "v0.2.0") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_releases_channel_no_release_yet()
    local name = "updater releases channel falls back cleanly when no release exists"
    local tmp = tempdir()
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        latest_release = nil,
    })
    local updater, plugin_dir = setup_updater_env(tmp, mock, {
        update_channel = "releases",
    })

    local res = updater:check_and_update({ force = true })
    local good = true
    good = assert_true(name .. " ok", res.ok, res.error) and good
    good = assert_eq(name .. " not updated", res.updated, false) and good
    good = assert_eq(name .. " up_to_date", res.up_to_date, true) and good
    good = assert_eq(name .. " skipped", res.skipped, true) and good
    good = assert_contains(name .. " local main untouched", Fs.read(Fs.join(plugin_dir, "main.lua")), "version = 1") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- GitHub App Device Flow, silent token refresh, config merge, & repo picker
-- ---------------------------------------------------------------------------

local function test_auth_device_flow_start_and_polling()
    local name = "device flow start and polling states"
    local tmp = tempdir()
    local auth_path = Fs.join(tmp, Auth.FILENAME)
    local fake_now = 1700000000
    local poll_step = 0
    local requests = {}

    local function mock_http(opts)
        requests[#requests + 1] = opts
        if opts.url == Auth.DEVICE_CODE_URL then
            return 200, Json.encode({
                device_code = "dev-code-123",
                user_code = "ABCD-1234",
                verification_uri = "https://github.com/login/device",
                expires_in = 900,
                interval = 5,
            })
        end
        if opts.url == Auth.ACCESS_TOKEN_URL then
            poll_step = poll_step + 1
            if poll_step == 1 then
                return 200, Json.encode({ error = "authorization_pending" })
            elseif poll_step == 2 then
                return 200, Json.encode({ error = "slow_down", interval = 10 })
            elseif poll_step == 3 then
                return 200, Json.encode({ error = "slow_down" })
            elseif poll_step == 4 then
                return 200, Json.encode({
                    access_token = "ghu_initial_access",
                    token_type = "bearer",
                    expires_in = 28800,
                    refresh_token = "ghr_initial_refresh",
                    refresh_token_expires_in = 15897600,
                })
            end
        end
        return 404, Json.encode({ message = "unexpected url" })
    end

    local auth = Auth:new({
        auth_path = auth_path,
        http_request = mock_http,
        now = function() return fake_now end,
    })

    local good = true
    good = assert_eq(name .. " default client_id", Auth.DEFAULT_GITHUB_APP_CLIENT_ID, "Iv23lihcW2z8JC3FKa8c") and good

    local session, serr = auth:start_device_flow()
    good = assert_true(name .. " start session", session, serr) and good
    good = assert_eq(name .. " user_code", session.user_code, "ABCD-1234") and good
    good = assert_eq(name .. " device_code", session.device_code, "dev-code-123") and good
    good = assert_eq(name .. " interval", session.interval, 5) and good
    good = assert_eq(name .. " expires_at", session.expires_at, fake_now + 900) and good
    good = assert_contains(name .. " client_id in form", requests[1].body, "client_id=Iv23lihcW2z8JC3FKa8c") and good
    good = assert_eq(name .. " Accept json", requests[1].headers["Accept"], "application/json") and good

    local r1 = auth:poll_device_token(session)
    good = assert_eq(name .. " pending status", r1.status, "pending") and good
    good = assert_eq(name .. " pending interval", r1.interval, 5) and good

    local r2 = auth:poll_device_token(session)
    good = assert_eq(name .. " slow_down status", r2.status, "slow_down") and good
    good = assert_eq(name .. " slow_down interval", r2.interval, 10) and good
    good = assert_eq(name .. " session interval updated", session.interval, 10) and good

    local r3 = auth:poll_device_token(session)
    good = assert_eq(name .. " second slow_down +5s", r3.interval, 15) and good

    local r4 = auth:poll_device_token(session)
    good = assert_eq(name .. " authorized status", r4.status, "authorized") and good
    good = assert_eq(name .. " access_token", r4.auth.access_token, "ghu_initial_access") and good
    good = assert_eq(name .. " refresh_token", r4.auth.refresh_token, "ghr_initial_refresh") and good
    good = assert_eq(name .. " expires_at", r4.auth.expires_at, fake_now + 28800) and good
    good = assert_eq(name .. " refresh_expires_at", r4.auth.refresh_token_expires_at, fake_now + 15897600) and good
    good = assert_true(name .. " auth file persisted", Fs.is_file(auth_path)) and good

    local loaded = auth:load()
    good = assert_eq(name .. " reloaded token", loaded.access_token, "ghu_initial_access") and good
    good = assert_eq(name .. " reloaded client_id", loaded.client_id, "Iv23lihcW2z8JC3FKa8c") and good

    -- Terminal error states: expired_token, access_denied, device_flow_disabled
    local error_cases = {
        { code = "expired_token", status = "expired" },
        { code = "access_denied", status = "denied" },
        { code = "device_flow_disabled", status = "error" },
    }
    for i = 1, #error_cases do
        local ec = error_cases[i]
        local err_auth = Auth:new({
            auth_path = auth_path,
            http_request = function()
                return 200, Json.encode({ error = ec.code })
            end,
        })
        local res = err_auth:poll_device_token("dev-code-123")
        good = assert_eq(name .. " " .. ec.code .. " status", res.status, ec.status) and good
        good = assert_eq(name .. " " .. ec.code .. " error", res.error, ec.code) and good
    end

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_auth_silent_refresh_proactive_and_reactive()
    local name = "silent token refresh proactively before expiry and reactively on 401"
    local tmp = tempdir()
    local auth_path = Fs.join(tmp, Auth.FILENAME)
    local fake_now = 1700000000
    local refresh_calls = 0
    local api_calls = 0
    local last_auth_header = nil
    local force_first_401 = false

    local function mock_http(opts)
        if opts.url == Auth.ACCESS_TOKEN_URL then
            refresh_calls = refresh_calls + 1
            if not opts.body:find("grant_type=refresh_token", 1, true) then
                return 400, Json.encode({ error = "unsupported_grant_type" })
            end
            return 200, Json.encode({
                access_token = "ghu_rotated_" .. refresh_calls,
                refresh_token = "ghr_rotated_" .. refresh_calls,
                expires_in = 28800,
                refresh_token_expires_in = 15897600,
                token_type = "bearer",
            })
        end
        api_calls = api_calls + 1
        last_auth_header = opts.headers and opts.headers["Authorization"]
        if force_first_401 and api_calls == 2 then
            return 401, Json.encode({ message = "Bad credentials" })
        end
        return 200, Json.encode({
            full_name = "niklas/reading",
            private = true,
            default_branch = "main",
        })
    end

    local auth = Auth:new({
        auth_path = auth_path,
        http_request = mock_http,
        now = function() return fake_now end,
    })

    -- Token expires in 200s (< 300s leeway) -> should refresh proactively before API call.
    auth:save({
        access_token = "ghu_expiring",
        refresh_token = "ghr_seed",
        expires_at = fake_now + 200,
        refresh_token_expires_at = fake_now + 100000,
        client_id = "Iv23lihcW2z8JC3FKa8c",
    })

    local cfg = Config.normalize({
        owner = "niklas",
        repo = "reading",
        token = "ghu_expiring",
    })
    local api = GitHubAPI:new(cfg, mock_http, auth)

    local good = true
    local info, err = api:test_connection()
    good = assert_true(name .. " proactive call succeeded", info, err) and good
    good = assert_eq(name .. " proactive refresh count", refresh_calls, 1) and good
    good = assert_eq(name .. " proactive header used rotated token", last_auth_header, "Bearer ghu_rotated_1") and good
    local persisted1 = auth:load()
    good = assert_eq(name .. " rotated access_token persisted", persisted1.access_token, "ghu_rotated_1") and good
    good = assert_eq(name .. " rotated refresh_token persisted", persisted1.refresh_token, "ghr_rotated_1") and good

    -- Now token is fresh (expires in 28800s), but GitHub returns 401 -> reactive retry once.
    force_first_401 = true
    local info2, err2 = api:test_connection()
    good = assert_true(name .. " reactive 401 retry succeeded", info2, err2) and good
    good = assert_eq(name .. " reactive refresh count", refresh_calls, 2) and good
    good = assert_eq(name .. " reactive header used second rotated token", last_auth_header, "Bearer ghu_rotated_2") and good
    local persisted2 = auth:load()
    good = assert_eq(name .. " second rotated access_token persisted", persisted2.access_token, "ghu_rotated_2") and good
    good = assert_eq(name .. " second rotated refresh_token persisted", persisted2.refresh_token, "ghr_rotated_2") and good

    -- If retry ALSO returns 401, do not loop infinitely.
    local always_401_calls = 0
    local api_401 = GitHubAPI:new(cfg, function(opts)
        if opts.url == Auth.ACCESS_TOKEN_URL then
            return mock_http(opts)
        end
        always_401_calls = always_401_calls + 1
        return 401, Json.encode({ message = "Revoked" })
    end, auth)
    local res_401, err_401 = api_401:test_connection()
    good = assert_eq(name .. " persistent 401 fails cleanly", res_401, nil) and good
    good = assert_contains(name .. " persistent 401 error", err_401, "401") and good
    good = assert_eq(name .. " persistent 401 retried once only", always_401_calls, 2) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_config_prefilled_plus_device_flow_and_pat_precedence()
    local name = "config merges prefilled owner/repo/prefs with device flow token and keeps PAT precedence"
    local settings = tempdir()
    local plugin = tempdir()

    -- 1. Prefilled githubsync_config.lua (no token) + githubsync_auth.json (OAuth token)
    write(Fs.join(settings, "githubsync_config.lua"), [[
return {
    owner = "niklas",
    repo = "kindle-reading",
    branch = "books",
    epubs_path = "my-epubs",
    archive_path = "my-archive",
    archive_on_read = true,
    archive_percent_threshold = 0.9,
    min_sync_interval_sec = 900,
    update_channel = "main",
}
]])
    write(Fs.join(plugin, Auth.FILENAME), Json.encode({
        access_token = "ghu_device_token",
        refresh_token = "ghr_device_refresh",
        expires_at = os.time() + 3600,
        client_id = "Iv23lihcW2z8JC3FKa8c",
        login = "niklas",
        owner = "other-owner",
        repo = "other-repo",
        branch = "main",
    }))

    local cfg, err = Config.load({
        settings_dir = settings,
        plugin_dir = plugin,
        platform = "kindle",
    })
    if not cfg then
        fail(name, err)
        Fs.remove_tree(settings)
        Fs.remove_tree(plugin)
        return
    end

    local good = true
    good = assert_true(name .. " prefilled + auth is configured", Config.is_configured(cfg)) and good
    good = assert_eq(name .. " auth mode device_flow", cfg._auth_mode, "device_flow") and good
    good = assert_eq(name .. " token from auth.json", cfg.token, "ghu_device_token") and good
    good = assert_eq(name .. " login from auth.json", cfg._auth_login, "niklas") and good
    good = assert_eq(name .. " prefilled owner preserved", cfg.owner, "niklas") and good
    good = assert_eq(name .. " prefilled repo preserved", cfg.repo, "kindle-reading") and good
    good = assert_eq(name .. " prefilled branch preserved", cfg.branch, "books") and good
    good = assert_eq(name .. " prefilled epubs_path preserved", cfg.epubs_path, "my-epubs") and good
    good = assert_eq(name .. " prefilled archive_path preserved", cfg.archive_path, "my-archive") and good
    good = assert_eq(name .. " prefilled threshold preserved", cfg.archive_percent_threshold, 0.9) and good
    good = assert_eq(name .. " prefilled interval preserved", cfg.min_sync_interval_sec, 900) and good
    good = assert_eq(name .. " prefilled channel preserved", cfg.update_channel, "main") and good

    -- 2. Manual PAT in githubsync_config.lua takes full precedence over githubsync_auth.json
    write(Fs.join(settings, "githubsync_config.lua"), [[
return {
    owner = "pat-owner",
    repo = "pat-repo",
    token = "github_pat_real_manual_token",
}
]])
    local pat_cfg = Config.load({
        settings_dir = settings,
        plugin_dir = plugin,
        platform = "kindle",
    })
    good = assert_eq(name .. " PAT mode", pat_cfg._auth_mode, "pat") and good
    good = assert_eq(name .. " PAT token wins", pat_cfg.token, "github_pat_real_manual_token") and good
    good = assert_eq(name .. " PAT owner wins", pat_cfg.owner, "pat-owner") and good

    -- 3. Zero githubsync_config.lua + githubsync_auth.json alone works end-to-end
    Fs.remove(Fs.join(settings, "githubsync_config.lua"))
    local zero_cfg = Config.load({
        settings_dir = settings,
        plugin_dir = plugin,
        platform = "kobo",
    })
    good = assert_true(name .. " zero-USB auth configured", Config.is_configured(zero_cfg)) and good
    good = assert_eq(name .. " zero-USB owner", zero_cfg.owner, "other-owner") and good
    good = assert_eq(name .. " zero-USB repo", zero_cfg.repo, "other-repo") and good
    good = assert_eq(name .. " zero-USB token", zero_cfg.token, "ghu_device_token") and good

    Fs.remove_tree(settings)
    Fs.remove_tree(plugin)
    if good then ok(name) end
end

local function test_updater_preserves_auth_json()
    local name = "updater preserves githubsync_auth.json during self-update"
    local tmp = tempdir()
    local sha = "1234567890abcdef1234567890abcdef12345678"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
    })
    populate_remote_plugin(mock, 7)
    -- Even if a remote githubsync_auth.json existed in the repo, it must never overwrite the local one.
    mock:put_local("githubsync.koplugin/githubsync_auth.json", '{"access_token":"OVERWRITTEN"}\n')

    local updater, plugin_dir = setup_updater_env(tmp, mock)
    local auth_path = Fs.join(plugin_dir, Auth.FILENAME)
    write(auth_path, Json.encode({ access_token = "keep-my-oauth-token", refresh_token = "keep-my-refresh" }))

    local res = updater:check_and_update({ force = true })
    local good = true
    good = assert_true(name .. " update ok", res.ok, res.error) and good
    good = assert_eq(name .. " updated", res.updated, true) and good
    good = assert_contains(name .. " auth json preserved", Fs.read(auth_path), "keep-my-oauth-token") and good
    good = assert_contains(name .. " refresh preserved", Fs.read(auth_path), "keep-my-refresh") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_repo_listing_and_selection()
    local name = "repo listing via installations with user/repos fallback and selection persistence"
    local tmp = tempdir()
    local auth_path = Fs.join(tmp, Auth.FILENAME)

    local mode = "installations"
    local function mock_http(opts)
        if opts.url:find("/user/installations?", 1, true) then
            if mode == "fallback" then
                return 403, Json.encode({ message = "Resource not accessible by personal access token" })
            end
            return 200, Json.encode({
                installations = {
                    { id = 42 },
                },
            })
        end
        if opts.url:find("/user/installations/42/repositories", 1, true) then
            return 200, Json.encode({
                repositories = {
                    {
                        full_name = "niklas/zeta-books",
                        name = "zeta-books",
                        owner = { login = "niklas" },
                        default_branch = "main",
                        private = true,
                    },
                    {
                        full_name = "niklas/alpha-reading",
                        name = "alpha-reading",
                        owner = { login = "niklas" },
                        default_branch = "books",
                        private = false,
                    },
                },
            })
        end
        if opts.url:find("/user/repos?", 1, true) then
            return 200, Json.encode({
                {
                    full_name = "niklas/fallback-library",
                    name = "fallback-library",
                    owner = { login = "niklas" },
                    default_branch = "main",
                    private = true,
                },
            })
        end
        return 404, Json.encode({ message = "not found" })
    end

    local api = GitHubAPI:new(Config.normalize({ token = "ghu_test" }), mock_http)
    local good = true

    local repos, err = api:list_accessible_repos()
    good = assert_true(name .. " installations list ok", repos, err) and good
    good = assert_eq(name .. " installations count", #repos, 2) and good
    good = assert_eq(name .. " sorted first", repos[1].full_name, "niklas/alpha-reading") and good
    good = assert_eq(name .. " sorted first branch", repos[1].default_branch, "books") and good
    good = assert_eq(name .. " sorted second", repos[2].full_name, "niklas/zeta-books") and good
    good = assert_eq(name .. " sorted second private", repos[2].private, true) and good

    -- Persist selection into githubsync_auth.json while preserving tokens
    local auth = Auth:new({ auth_path = auth_path })
    auth:save({ access_token = "ghu_keep", refresh_token = "ghr_keep" })
    local saved = auth:save_repo(repos[1].owner, repos[1].name, repos[1].default_branch)
    good = assert_eq(name .. " saved owner", saved.owner, "niklas") and good
    good = assert_eq(name .. " saved repo", saved.repo, "alpha-reading") and good
    good = assert_eq(name .. " saved branch", saved.branch, "books") and good
    good = assert_eq(name .. " token preserved on save_repo", saved.access_token, "ghu_keep") and good

    -- Fallback to /user/repos when /user/installations fails
    mode = "fallback"
    local fb_repos, fb_err = api:list_accessible_repos()
    good = assert_true(name .. " fallback list ok", fb_repos, fb_err) and good
    good = assert_eq(name .. " fallback count", #fb_repos, 1) and good
    good = assert_eq(name .. " fallback repo", fb_repos[1].full_name, "niklas/fallback-library") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_tls_certificate_verification()
    local name = "tls_certificate_verification"
    local good = true

    local function cert(...)
        local names = { ... }
        return {
            extensions = function()
                return { ["2.5.29.17"] = { dNSName = names } }
            end,
        }
    end
    local matches = GitHubAPI.certificate_matches_host
    good = assert_true(name .. " exact", matches(cert("github.com"), "GitHub.com")) and good
    good = assert_true(name .. " wildcard", matches(cert("*.githubusercontent.com"), "raw.githubusercontent.com")) and good
    good = assert_true(name .. " other host", not matches(cert("example.com"), "api.github.com")) and good
    good = assert_true(name .. " wildcard apex", not matches(cert("*.github.com"), "github.com")) and good
    good = assert_true(name .. " wildcard two labels", not matches(cert("*.github.com"), "a.b.github.com")) and good
    good = assert_true(name .. " wildcard tld", not matches(cert("*.com"), "github.com")) and good
    good = assert_true(name .. " no names", not matches(cert(), "github.com")) and good
    good = assert_true(name .. " no certificate", not matches(nil, "github.com")) and good
    good = assert_eq(name .. " on by default", Config.normalize({}).tls_verify, true) and good
    good = assert_eq(name .. " explicit opt-out", Config.normalize({ tls_verify = false }).tls_verify, false) and good
    good = assert_eq(name .. " other values keep it on", Config.normalize({ tls_verify = "no" }).tls_verify, true) and good

    local modules = { "socket", "ssl", "ssl.https", "socket.http", "ltn12", "socketutil" }
    local originals = {}
    for i = 1, #modules do
        originals[modules[i]] = package.loaded[modules[i]]
    end
    local orig_is_file = Fs.is_file

    local wrapped, served_cert, response
    local tcp = setmetatable({}, { __index = {
        settimeout = function() return 1 end,
        connect = function() return 1 end,
        close = function() return 1 end,
    } })
    local tls = setmetatable({}, { __index = {
        sni = function() return 1 end,
        settimeout = function() return 1 end,
        dohandshake = function() return true end,
        getpeercertificate = function() return served_cert end,
    } })
    local fake_socket = {
        tcp = function() return tcp end,
        try = function(value, err)
            if not value then
                error(err, 0)
            end
            return value
        end,
    }
    local fake_http = {
        request = function(req)
            local conn = req.create()
            local connected, err = pcall(conn.connect, conn, "api.github.com", req.port)
            if not connected then
                return nil, err
            end
            return 1, response.code, response.headers or {}, "HTTP/1.1"
        end,
    }
    package.loaded["socket"] = fake_socket
    package.loaded["ssl"] = { wrap = function(_, params) wrapped = params return tls end }
    package.loaded["ssl.https"] = { request = function() return nil, "unverified transport used" end }
    package.loaded["socket.http"] = fake_http
    package.loaded["ltn12"] = { sink = { table = function() return function() return 1 end end } }
    package.loaded["socketutil"] = nil
    Fs.is_file = function() return true end

    served_cert, response = cert("api.github.com"), { code = 200 }
    local code = GitHubAPI.default_http_request({ url = "https://api.github.com/user" })
    good = assert_eq(name .. " verified request", code, 200) and good
    good = assert_eq(name .. " verifies peer", wrapped and wrapped.verify[1], "peer") and good
    good = assert_true(name .. " uses a CA bundle", wrapped and wrapped.cafile) and good

    served_cert = cert("attacker.example")
    local code2, err2 = GitHubAPI.default_http_request({ url = "https://api.github.com/user" })
    good = assert_eq(name .. " wrong host rejected", code2, nil) and good
    good = assert_contains(name .. " wrong host message", err2, "not valid for api.github.com") and good

    served_cert = cert("api.github.com")
    response = { code = 302, headers = { location = "http://api.github.com/user" } }
    local code3, err3 = GitHubAPI.default_http_request({ url = "https://api.github.com/user" })
    good = assert_eq(name .. " downgrade rejected", code3, nil) and good
    good = assert_contains(name .. " downgrade message", err3, "refusing redirect") and good

    Fs.is_file = function() return false end
    local code4, err4 = GitHubAPI.default_http_request({ url = "https://api.github.com/user" })
    good = assert_eq(name .. " fails closed without CA bundle", code4, nil) and good
    good = assert_contains(name .. " CA bundle message", err4, "no CA bundle") and good

    Fs.is_file = orig_is_file
    for i = 1, #modules do
        package.loaded[modules[i]] = originals[modules[i]]
    end
    if good then
        ok(name)
    end
end

local function test_default_http_request_luasec_and_redirects()
    local name = "default_http_request_luasec_and_redirects"
    local tmp = tempdir()
    local orig_https = package.loaded["ssl.https"]
    local orig_ltn12 = package.loaded["ltn12"]
    local orig_socketutil = package.loaded["socketutil"]

    -- Certificate verification has its own test; this one covers redirects.
    local function unverified_request(opts)
        opts.tls_verify = false
        return GitHubAPI.default_http_request(opts)
    end

    local calls = {}
    local responder = function()
        return nil, "unconfigured"
    end

    local fake_ltn12 = {
        sink = {
            table = function(t)
                return function(chunk)
                    if chunk then
                        t[#t + 1] = chunk
                    end
                    return 1
                end
            end,
            file = function(fh)
                return function(chunk)
                    if chunk then
                        fh:write(chunk)
                    else
                        fh:close()
                    end
                    return 1
                end
            end,
        },
        source = {
            string = function(s)
                local done
                return function()
                    if done then
                        return nil
                    end
                    done = true
                    return s
                end
            end,
        },
    }

    local fake_https = {
        request = function(req)
            local req_body = nil
            if req.source then
                local chunks = {}
                while true do
                    local c = req.source()
                    if not c then
                        break
                    end
                    chunks[#chunks + 1] = c
                end
                req_body = table.concat(chunks)
            end
            calls[#calls + 1] = {
                url = req.url,
                method = req.method,
                headers = req.headers,
                redirect = req.redirect,
                maxredirects = req.maxredirects,
                body = req_body,
            }
            return responder(req, #calls)
        end,
    }

    package.loaded["ssl.https"] = fake_https
    package.loaded["ltn12"] = fake_ltn12
    package.loaded["socketutil"] = nil

    local good = true

    -- 1. Transport error returns nil, err (never string status code) and redirect is omitted
    calls = {}
    responder = function(req)
        if req.redirect then
            return nil, "redirect not supported"
        end
        return nil, "some error"
    end
    local err_dest = tmp .. "/err_dest.bin"
    local code1, err1 = unverified_request({
        url = "https://github.com/login/device/code",
        method = "POST",
        headers = { ["Accept"] = "application/json" },
        body = "client_id=test",
        dest_path = err_dest,
    })
    good = assert_eq(name .. " error returns nil code", code1, nil) and good
    good = assert_eq(name .. " error returns message", err1, "some error") and good
    good = assert_eq(name .. " redirect key is nil", calls[1].redirect, nil) and good
    good = assert_eq(name .. " LuaSocket auto-redirect disabled", calls[1].maxredirects, 0) and good
    good = assert_true(name .. " error cleans up dest_path", not Fs.exists(err_dest)) and good

    -- 2. 302 cross-host redirect strips Authorization, preserves caller headers, and works with dest_path
    calls = {}
    responder = function(req, idx)
        if idx == 1 then
            req.sink("redirecting...")
            req.sink(nil)
            return 1, 302, { Location = "https://objects.githubusercontent.com/release/plugin.zip" }, "HTTP/1.1 302 Found"
        end
        req.sink("FINAL_ZIP_BYTES")
        req.sink(nil)
        return 1, 200, { ["Content-Type"] = "application/zip" }, "HTTP/1.1 200 OK"
    end
    local caller_headers = {
        ["Authorization"] = "Bearer ghu_secret",
        ["Accept"] = "application/octet-stream",
    }
    local code2, body2 = unverified_request({
        url = "https://api.github.com/repos/owner/repo/releases/assets/1",
        method = "GET",
        headers = caller_headers,
    })
    good = assert_eq(name .. " 302 final code", code2, 200) and good
    good = assert_eq(name .. " 302 final body", body2, "FINAL_ZIP_BYTES") and good
    good = assert_eq(name .. " 302 hop count", #calls, 2) and good
    good = assert_eq(name .. " 302 hop1 has auth", calls[1].headers["Authorization"], "Bearer ghu_secret") and good
    good = assert_eq(name .. " 302 hop2 stripped auth", calls[2].headers["Authorization"], nil) and good
    good = assert_eq(name .. " caller headers untouched", caller_headers["Authorization"], "Bearer ghu_secret") and good

    -- Same 302 flow with dest_path ensures redirect body is truncated
    calls = {}
    local ok_dest = tmp .. "/asset.zip"
    local code2b, body2b = unverified_request({
        url = "https://api.github.com/repos/owner/repo/releases/assets/1",
        method = "GET",
        headers = caller_headers,
        dest_path = ok_dest,
    })
    good = assert_eq(name .. " 302 dest_path code", code2b, 200) and good
    good = assert_eq(name .. " 302 dest_path empty return body", body2b, "") and good
    good = assert_eq(name .. " 302 dest_path contents", Fs.read(ok_dest), "FINAL_ZIP_BYTES") and good

    -- 3. 307 preserves method + body and resolves relative Location
    calls = {}
    responder = function(req, idx)
        if idx == 1 then
            req.sink("")
            req.sink(nil)
            return 1, 307, { location = "/v2/upload" }, "HTTP/1.1 307 Temporary Redirect"
        end
        req.sink("uploaded")
        req.sink(nil)
        return 1, 201, {}, "HTTP/1.1 201 Created"
    end
    local code3, body3 = unverified_request({
        url = "https://api.github.com/v1/upload",
        method = "POST",
        headers = { ["Authorization"] = "Bearer ghu_same_host" },
        body = '{"hello":"world"}',
    })
    good = assert_eq(name .. " 307 final code", code3, 201) and good
    good = assert_eq(name .. " 307 final body", body3, "uploaded") and good
    good = assert_eq(name .. " 307 hop2 url", calls[2].url, "https://api.github.com/v2/upload") and good
    good = assert_eq(name .. " 307 hop2 method", calls[2].method, "POST") and good
    good = assert_eq(name .. " 307 hop2 body", calls[2].body, '{"hello":"world"}') and good
    good = assert_eq(name .. " 307 same-host keeps auth", calls[2].headers["Authorization"], "Bearer ghu_same_host") and good

    -- 4. Redirect loop > 5 hops fails cleanly
    calls = {}
    responder = function(req)
        req.sink("loop")
        req.sink(nil)
        return 1, 302, { Location = "https://api.github.com/loop" }, "HTTP/1.1 302 Found"
    end
    local loop_dest = tmp .. "/loop.bin"
    local code4, err4 = unverified_request({
        url = "https://api.github.com/loop",
        method = "GET",
        dest_path = loop_dest,
    })
    good = assert_eq(name .. " loop returns nil", code4, nil) and good
    good = assert_eq(name .. " loop error message", err4, "too many redirects") and good
    good = assert_eq(name .. " loop hop count", #calls, 6) and good
    good = assert_true(name .. " loop cleans up dest_path", not Fs.exists(loop_dest)) and good

    package.loaded["ssl.https"] = orig_https
    package.loaded["ltn12"] = orig_ltn12
    package.loaded["socketutil"] = orig_socketutil
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_repo_404_error_formatting()
    local name = "repo 404 error formatting for device flow, custom app, PAT, and non-404 passthrough"
    local good = true

    -- 1. Auth install URL helpers
    good = assert_eq(name .. " default url nil", Auth.app_install_url(nil), Auth.DEFAULT_GITHUB_APP_URL) and good
    good = assert_eq(name .. " default url empty", Auth.app_install_url(""), Auth.DEFAULT_GITHUB_APP_URL) and good
    good = assert_eq(
        name .. " default url explicit",
        Auth.app_install_url(Auth.DEFAULT_GITHUB_APP_CLIENT_ID),
        Auth.DEFAULT_GITHUB_APP_URL
    ) and good
    good = assert_eq(
        name .. " default display url",
        Auth.install_url_for_display(nil),
        "github.com/apps/koreader-github-sync"
    ) and good
    good = assert_eq(
        name .. " custom app url",
        Auth.app_install_url("Iv23liCustomAppId"),
        Auth.INSTALLATIONS_SETTINGS_URL
    ) and good
    good = assert_eq(
        name .. " custom app display url",
        Auth.install_url_for_display("Iv23liCustomAppId"),
        "github.com/settings/installations"
    ) and good

    -- Helper to create a mock HTTP responder returning a fixed status
    local function make_status_engine(cfg_overrides, status_code, body_json)
        local cfg = Config.normalize(cfg_overrides or {})
        cfg._auth_mode = cfg_overrides._auth_mode
        local api = GitHubAPI:new(cfg, function()
            return status_code, body_json or '{"message":"Not Found"}', {}
        end)
        return SyncEngine:new({
            config = cfg,
            api = api,
        })
    end

    -- 2. Device flow 404 with default GitHub App
    local df_engine = make_status_engine({
        owner = "alice",
        repo = "reading-repo",
        token = "ghu_device_token",
        _auth_mode = "device_flow",
    }, 404)
    local df_info, df_err = df_engine:test_connection()
    good = assert_eq(name .. " df 404 nil info", df_info, nil) and good
    good = assert_true(name .. " df 404 names repo", tostring(df_err):find("alice/reading-repo", 1, true) ~= nil) and good
    good = assert_true(
        name .. " df 404 mentions app url",
        tostring(df_err):find("github.com/apps/koreader-github-sync", 1, true) ~= nil
    ) and good
    good = assert_true(
        name .. " df 404 mentions Select repository",
        tostring(df_err):find("Select repository", 1, true) ~= nil
    ) and good

    -- 3. Device flow 404 with custom github_app_client_id
    local custom_engine = make_status_engine({
        owner = "alice",
        repo = "reading-repo",
        token = "ghu_device_token",
        github_app_client_id = "Iv23liCustomAppId",
        _auth_mode = "device_flow",
    }, 404)
    local custom_info, custom_err = custom_engine:test_connection()
    good = assert_eq(name .. " custom 404 nil info", custom_info, nil) and good
    good = assert_true(
        name .. " custom 404 falls back to settings/installations",
        tostring(custom_err):find("github.com/settings/installations", 1, true) ~= nil
    ) and good

    -- 4. PAT 404
    local pat_engine = make_status_engine({
        owner = "bob",
        repo = "private-books",
        token = "github_pat_123",
        _auth_mode = "pat",
    }, 404)
    local pat_info, pat_err = pat_engine:test_connection()
    good = assert_eq(name .. " pat 404 nil info", pat_info, nil) and good
    good = assert_true(name .. " pat 404 names repo", tostring(pat_err):find("bob/private-books", 1, true) ~= nil) and good
    good = assert_true(
        name .. " pat 404 mentions Personal Access Token",
        tostring(pat_err):find("Personal Access Token", 1, true) ~= nil
    ) and good
    good = assert_true(
        name .. " pat 404 mentions Contents: Read and write",
        tostring(pat_err):find("Contents: Read and write", 1, true) ~= nil
    ) and good

    -- 5. Non-404 errors remain unchanged
    local err_403_engine = make_status_engine({
        owner = "alice",
        repo = "reading-repo",
        token = "ghu_device_token",
        _auth_mode = "device_flow",
    }, 403, '{"message":"Resource not accessible by integration"}')
    local _, err_403 = err_403_engine:test_connection()
    good = assert_eq(name .. " 403 unchanged", err_403, "GitHub HTTP 403: Resource not accessible by integration") and good
    good = assert_eq(
        name .. " network error unchanged",
        SyncEngine.format_repo_error({ owner = "a", repo = "b", _auth_mode = "device_flow" }, "timeout"),
        "timeout"
    ) and good

    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Progress reporting and manual sync UI
-- ---------------------------------------------------------------------------

local function describe_events(events)
    local out = {}
    for i = 1, #events do
        local e = events[i]
        local text = e.stage
        if e.current then
            text = text .. " " .. e.current .. "/" .. e.total .. " " .. e.file
        end
        out[i] = text
    end
    return table.concat(out, "; ")
end

local function test_sync_progress_events()
    local name = "sync on_progress reports ordered stages and real download counts"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/a.epub", "A")
    mock:put_local("epubs/b.epub", "B")
    mock:put_local("epubs/c.epub", "C")
    local engine, _, download_dir = make_engine(tmp, mock)
    local good = true

    local events, requests_at = {}, {}
    local function record(info)
        events[#events + 1] = info
        requests_at[#requests_at + 1] = #mock.requests
    end
    engine:sync({ on_progress = record })
    good = assert_eq(name .. " first run", describe_events(events),
        "listing; downloading 1/3 a.epub; downloading 2/3 b.epub; downloading 3/3 c.epub; notes; highlights; stats") and good
    good = assert_eq(name .. " listing precedes requests", requests_at[1], 0) and good
    good = assert_true(name .. " each download is announced first", requests_at[2] < requests_at[3]) and good

    -- a: finished, b: gone remotely, c: unchanged, d: new, e: new but failing.
    attach_sidecar(download_dir, "a.epub", "metadata_complete.lua")
    mock.files["epubs/b.epub"] = nil
    mock:put_local("epubs/d.epub", "D")
    mock:put_local("epubs/e.epub", "E")
    mock.fail_download_paths["epubs/e.epub"] = true
    events = {}
    local result = engine:sync({ on_progress = record })
    good = assert_eq(name .. " mixed run", describe_events(events),
        "listing; downloading 1/2 d.epub; downloading 2/2 e.epub; notes; highlights; "
        .. "archiving 1/1 a.epub; deleting 1/1 b.epub; stats") and good
    good = assert_eq(name .. " skipped", result.skipped, 2) and good
    good = assert_eq(name .. " downloaded", result.downloaded, 1) and good
    good = assert_eq(name .. " error count", #result.errors, 1) and good
    good = assert_contains(name .. " error names file", result.errors[1], "e.epub: ") and good

    mock.fail_download_paths = {}
    local thrown = engine:sync({ on_progress = function() error("ui broke") end })
    good = assert_true(name .. " throwing callback is harmless", thrown.ok, thrown.last_error) and good
    good = assert_eq(name .. " throwing callback still downloads", thrown.downloaded, 1) and good
    good = assert_true(name .. " callback optional", engine:sync({}).ok and engine:sync().ok) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

-- ---------------------------------------------------------------------------
-- Highlights & notes export (notes/)
-- ---------------------------------------------------------------------------

local function test_git_blob_sha()
    local name = "sha1 and git blob sha"
    local good = true
    good = assert_eq(name .. " abc", Hash.sha1("abc"), "a9993e364706816aba3e25717850c26c9cd0d89d") and good
    good = assert_eq(name .. " two blocks", Hash.sha1("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1") and good
    -- Expected values come from `git hash-object`.
    good = assert_eq(name .. " empty blob", Hash.git_blob_sha(""), "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391") and good
    good = assert_eq(name .. " 100 KB blob", Hash.git_blob_sha(string.rep("x", 100000)),
        "56e0448612acbb706b96b7e8e46a210f15386a38") and good
    if good then ok(name) end
end

local function test_notes_rendering()
    local name = "notes Markdown rendering"
    local good = true

    local meta = {
        doc_props = { title = "The\nDaily Edition", authors = "Ann\nBob" },
        percent_finished = 0.4,
        annotations = {
            { drawer = "lighten", chapter = "Two", pageno = 9, datetime = "2026-12-25 09:00:00",
                text = "first line\r\n\r\nsecond line  ", note = "my\nnote" },
            { drawer = "lighten", chapter = "One", pageno = 2, datetime = "2026-12-25 10:00:00", text = "b first" },
            { drawer = "lighten", chapter = "One", pageno = 2, datetime = "2026-12-25 08:00:00", text = "a second" },
            { chapter = "One", pageno = 1, datetime = "2026-12-25 07:00:00", text = "in One" },
            { chapter = "One", pageno = 3, datetime = "2026-12-25 07:30:00", text = "in One", note = "note only" },
        },
    }
    local expected = table.concat({
        "# The Daily Edition",
        "",
        "- **Author:** Ann, Bob",
        "- **File:** Daily.epub",
        "",
        "## One · Page 2 · 2026-12-25 10:00:00",
        "",
        "> b first",
        "",
        "## One · Page 2 · 2026-12-25 08:00:00",
        "",
        "> a second",
        "",
        "## One · Page 3 · 2026-12-25 07:30:00",
        "",
        "**Note:** note only",
        "",
        "## Two · Page 9 · 2026-12-25 09:00:00",
        "",
        "> first line",
        ">",
        "> second line",
        "",
        "**Note:** my\nnote",
        "",
    }, "\n")
    good = assert_eq(name .. " exact output", NotesExport.render(meta, "/books/Daily.epub"), expected) and good

    -- Reading on or restyling a highlight must not change the file.
    meta.percent_finished = 0.9
    meta.annotations[1].color = "red"
    meta.annotations[1].datetime_updated = "2027-01-01 00:00:00"
    good = assert_eq(name .. " ignores progress and style", NotesExport.render(meta, "/books/Daily.epub"), expected) and good

    good = assert_eq(name .. " no metadata", NotesExport.render({}, "/a.epub"), nil) and good
    good = assert_eq(name .. " only a page bookmark",
        NotesExport.render({ annotations = { { pageno = 1, text = "in One" } } }, "/a.epub"), nil) and good
    good = assert_eq(name .. " deleted highlights stay deleted", NotesExport.render({
        annotations = {},
        highlight = { [3] = { { text = "old" } } },
    }, "/a.epub"), nil) and good
    if good then ok(name) end
end

local function test_notes_legacy_format()
    local name = "notes from legacy highlight and bookmarks tables"
    local good = true
    local legacy = assert(Parser.parse_file(TESTS_DIR .. "/fixtures/metadata_legacy.lua"))
    local entries = NotesExport.entries(legacy)
    good = assert_eq(name .. " highlight, note, and bookmark note", #entries, 1) and good
    good = assert_eq(name .. " quote", entries[1].quote, "I sighed. What is it, mon ami?") and good
    good = assert_eq(name .. " note", entries[1].note, "A useful clue") and good
    good = assert_eq(name .. " page", entries[1].page, 264) and good
    good = assert_eq(name .. " chapter", entries[1].chapter, "XIII: Poirot Explains") and good

    entries = NotesExport.entries({ highlight = {
        [30] = { { text = "later", datetime = "2024-01-01 00:00:00", drawer = "lighten" } },
        [4] = { { text = "early", datetime = "2024-01-02 00:00:00", drawer = "lighten" } },
    } })
    good = assert_eq(name .. " highlight only count", #entries, 2) and good
    good = assert_eq(name .. " highlight only order", entries[1].quote .. entries[1].page, "early4") and good

    -- Generated bookmark text is not a note, whatever the UI language.
    entries = NotesExport.entries({ bookmarks = {
        { highlighted = true, page = 5, notes = "Zitat", text = "Seite 5 Zitat @ 2024-01-01 00:00:00",
            datetime = "2024-01-01 00:00:00" },
        { highlighted = true, page = 2, notes = "quoted", text = "typed", datetime = "2024-01-02 00:00:00" },
    } })
    good = assert_eq(name .. " bookmarks only count", #entries, 2) and good
    good = assert_eq(name .. " typed note kept", entries[1].note, "typed") and good
    good = assert_eq(name .. " generated text dropped", entries[2].note, nil) and good
    if good then ok(name) end
end

local function test_notes_remote_path()
    local name = "notes remote path"
    local good = true
    local tmp = tempdir()
    write(Fs.join(tmp, "same.epub"), "x")
    local function path(doc) return NotesExport.remote_path(doc, tmp, "notes") end
    good = assert_eq(name .. " readable stem", path(tmp .. "/2026-12-25 — The Daily Edition.epub"),
        "notes/2026-12-25 — The Daily Edition.md") and good
    good = assert_eq(name .. " hostile characters", path(tmp .. "/ ..What? A: \"B\".epub"), "notes/What A B.md") and good
    good = assert_eq(name .. " subfolder kept", path(tmp .. "/news/same.epub"), "notes/news/same.md") and good
    good = assert_eq(name .. " outside", path("/elsewhere/paper.pdf"), "notes/paper.md") and good
    good = assert_true(name .. " outside does not overwrite a synced book",
        path("/elsewhere/same.epub"):match("^notes/same%-%x+%.md$")) and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function puts_under(mock, prefix, from)
    local out = {}
    for i = from or 1, #mock.requests do
        local put = mock.requests[i].put
        if put and put.path:sub(1, #prefix) == prefix then
            out[#out + 1] = put
        end
    end
    return out
end

local function test_notes_sync_create_update_skip()
    local name = "sync pushes only changed note files"
    local good = true
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/habits.epub", "EPUB")
    mock:put_local("epubs/plain.epub", "EPUB2")
    local engine, cfg, download_dir, settings_dir = make_engine(tmp, mock)
    engine:sync()
    good = assert_eq(name .. " no notes, no files", #puts_under(mock, "notes/"), 0) and good

    attach_sidecar(download_dir, "habits.epub", "metadata_modern.lua")
    local result = engine:sync()
    good = assert_true(name .. " ok", result.ok, result.last_error) and good
    good = assert_eq(name .. " created", result.notes_pushed, 1) and good
    local puts = puts_under(mock, "notes/")
    good = assert_eq(name .. " create path", puts[1] and puts[1].path, "notes/habits.md") and good
    good = assert_eq(name .. " create without sha", puts[1] and puts[1].sha, nil) and good
    good = assert_contains(name .. " content", mock:get("notes/habits.md"), "**Note:** Remember this on hard days.") and good

    -- A fresh engine without saved state still skips by comparing blob SHAs.
    Fs.remove(Fs.join(settings_dir, "githubsync_state.json"))
    local before = #mock.requests
    result = make_engine(tmp, mock):sync()
    good = assert_eq(name .. " unchanged", result.notes_pushed, 0) and good
    good = assert_eq(name .. " unchanged sends nothing", #puts_under(mock, "notes/", before + 1), 0) and good

    local old_sha = mock.files["notes/habits.md"].sha
    local sidecar = Highlights.find_sidecar(Fs.join(download_dir, "habits.epub"))
    write(sidecar, (Fs.read(sidecar):gsub("Remember this on hard days%.", "Edited.")))
    result = engine:sync()
    puts = puts_under(mock, "notes/")
    good = assert_eq(name .. " updated", result.notes_pushed, 1) and good
    good = assert_eq(name .. " update passes the old sha", puts[2] and puts[2].sha, old_sha) and good
    good = assert_contains(name .. " updated content", mock:get("notes/habits.md"), "**Note:** Edited.") and good

    -- A file removed on GitHub comes back, although this device pushed it before.
    mock.files["notes/habits.md"] = nil
    good = assert_eq(name .. " restored", engine:sync().notes_pushed, 1) and good

    cfg.notes_path = "kindle/notes"
    good = assert_eq(name .. " custom folder", engine:sync().notes_pushed, 1) and good
    good = assert_true(name .. " custom folder file", mock:get("kindle/notes/habits.md")) and good

    cfg.sync_notes = false -- pragma: allowlist secret
    mock.files["kindle/notes/habits.md"] = nil
    good = assert_eq(name .. " disabled", engine:sync().notes_pushed, 0) and good
    good = assert_eq(name .. " disabled pushes nothing", mock:get("kindle/notes/habits.md"), nil) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_put_file_sha_handling()
    local name = "put_file create, update, and stale sha"
    local good = true
    local tmp = tempdir()
    local mock = MockGitHub:new()
    local engine = make_engine(tmp, mock)
    local api = engine.api
    good = assert_true(name .. " create", api:put_file("notes/a.md", "one", "m", false)) and good -- pragma: allowlist secret
    good = assert_eq(name .. " create needs one request", #mock.requests, 1) and good
    -- The file appeared after the listing (422), then changed again (409).
    good = assert_true(name .. " exists after all", api:put_file("notes/a.md", "two", "m", false)) and good -- pragma: allowlist secret
    good = assert_true(name .. " stale sha", api:put_file("notes/a.md", "three", "m", ("0"):rep(40))) and good
    good = assert_eq(name .. " content", mock:get("notes/a.md"), "three") and good
    mock.deny_put = { 403, "Resource not accessible by integration" }
    local res, err, code = api:put_file("notes/a.md", "four", "m", false) -- pragma: allowlist secret
    good = assert_eq(name .. " denied", res, nil) and good
    good = assert_eq(name .. " denied status", code, 403) and good
    good = assert_contains(name .. " denied message", err, "Resource not accessible") and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_notes_permission_errors()
    local name = "missing write access is explained and does not stop downloads"
    local good = true
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/a.epub", "A")
    mock:put_local("epubs/b.epub", "B")
    local engine, cfg, download_dir = make_engine(tmp, mock,
        { _auth_mode = "device_flow", sync_highlights = false, sync_stats = false }) -- pragma: allowlist secret
    engine:sync()
    attach_sidecar(download_dir, "a.epub", "metadata_complete.lua")
    attach_sidecar(download_dir, "b.epub", "metadata_modern.lua")
    mock:put_local("epubs/new.epub", "NEW")
    cfg.archive_on_read = false -- pragma: allowlist secret

    mock.deny_put = { 403, "Resource not accessible by integration" }
    local result = engine:sync()
    good = assert_eq(name .. " still downloads", result.downloaded, 1) and good
    good = assert_eq(name .. " book on device", Fs.read(Fs.join(download_dir, "new.epub")), "NEW") and good
    good = assert_eq(name .. " reported once", #result.errors, 1) and good
    good = assert_contains(name .. " names the permission", result.errors[1], "Contents: Read and write") and good
    good = assert_contains(name .. " asks to sign in again", result.errors[1], "sign in again") and good
    good = assert_eq(name .. " not synced", result.notes_synced, false) and good -- pragma: allowlist secret

    cfg._auth_mode = "pat"
    mock.deny_put = { 404, "Not Found" }
    result = engine:sync()
    good = assert_contains(name .. " PAT hint", result.errors[1], "Personal Access Token") and good

    mock.deny_put = { 403, "API rate limit exceeded for user" }
    result = engine:sync()
    good = assert_eq(name .. " rate limit is not a permission problem",
        result.errors[1]:find("Read and write", 1, true), nil) and good

    -- A finished book stays until its notes are on GitHub.
    cfg.archive_on_read = true
    mock.deny_put = nil
    mock.fail_put_paths["notes/a.md"] = true
    result = engine:sync()
    good = assert_eq(name .. " not archived", result.archived, 0) and good
    good = assert_true(name .. " kept locally", Fs.is_file(Fs.join(download_dir, "a.epub"))) and good
    mock.fail_put_paths = {}
    result = engine:sync()
    good = assert_eq(name .. " archived after recovery", result.archived, 1) and good
    good = assert_true(name .. " notes kept", mock:get("notes/a.md")) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_progress_events()
    local name = "updater on_progress reports versions, files, and applying"
    local tmp = tempdir()
    local sha = "abcdef1234567890abcdef1234567890abcdef12"
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
        latest_release = { tag_name = "v0.2.2" },
    })
    populate_remote_plugin(mock, 2)
    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock, { update_channel = "releases" })
    write(Fs.join(plugin_dir, "_meta.lua"), 'return { version = "0.2.1" }\n')

    local events = {}
    local main_at_apply
    local function record(info)
        events[#events + 1] = info
        if info.stage == "applying" then
            main_at_apply = Fs.read(Fs.join(plugin_dir, "main.lua"))
        end
    end
    local good = true
    local res = updater:check_and_update({ on_progress = record })
    good = assert_true(name .. " updated", res.updated, res.error) and good
    good = assert_eq(name .. " result from_version", res.from_version, "v0.2.1") and good
    good = assert_eq(name .. " result version", res.version, "v0.2.2") and good
    good = assert_eq(name .. " events", describe_events(events),
        "checking; resolved; downloading 1/3 _meta.lua; downloading 2/3 helper.lua; downloading 3/3 main.lua; applying") and good
    good = assert_eq(name .. " checking version", events[1].current_version, "0.2.1") and good
    for i = 2, #events do
        good = assert_eq(name .. " from " .. i, events[i].from_version, "v0.2.1") and good
        good = assert_eq(name .. " to " .. i, events[i].to_version, "v0.2.2") and good
    end
    good = assert_contains(name .. " applying precedes swap", main_at_apply, "version = 1") and good

    events = {}
    updater:check_and_update({ on_progress = record })
    good = assert_eq(name .. " up to date only checks", describe_events(events), "checking") and good

    -- The main channel extracts semantic versions from _meta.lua and never exposes a commit SHA.
    write(Fs.join(plugin_dir, "_meta.lua"), 'return { version = "0.3.0" }\n')
    mock:put_local("githubsync.koplugin/_meta.lua", 'return { fullname = "GitHub Sync", version = "0.3.1" }\n')
    write(state_path, Json.encode({ plugin_commit_sha = "1111111111111111111111111111111111111111" }))
    updater.config.update_channel = "main"
    local main_res = updater:check_and_update({ on_progress = function() error("ui broke") end })
    good = assert_true(name .. " throwing callback is harmless", main_res.updated, main_res.error) and good
    good = assert_eq(name .. " main from_version", main_res.from_version, "v0.3.0") and good
    good = assert_eq(name .. " main version", main_res.version, "v0.3.1") and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

-- Load main.lua against minimal KOReader stubs. Calls fn(plugin, ui) and
-- restores package.loaded afterwards.
local function with_plugin(fn)
    local ui = { open = {}, shown = {}, toasts = {}, repaints = 0, refreshes = 0 }
    local function widget_class(kind)
        return {
            new = function(_, o)
                o.kind = kind
                return o
            end,
        }
    end
    local UIManager = {}
    function UIManager.show(_, widget)
        if widget.kind == "toast" then
            ui.toasts[#ui.toasts + 1] = widget.text
            return
        end
        ui.open[#ui.open + 1] = widget
        ui.shown[#ui.shown + 1] = widget.text
        ui.max_open = math.max(ui.max_open or 0, #ui.open)
    end
    function UIManager.close(_, widget)
        for i = #ui.open, 1, -1 do
            if ui.open[i] == widget then
                table.remove(ui.open, i)
            end
        end
    end
    function UIManager.forceRePaint()
        ui.repaints = ui.repaints + 1
        if ui.repaint_error then
            error("repaint failed")
        end
    end
    function UIManager.askForRestart(_, text)
        ui.restart_text = text
    end
    local file_manager = {
        instance = {
            onRefresh = function()
                ui.refreshes = ui.refreshes + 1
            end,
        },
    }
    local function noop() end
    local stubs = {
        ["ui/widget/container/widgetcontainer"] = { extend = function(_, o) return o end },
        ["ui/uimanager"] = UIManager,
        ["ui/widget/infomessage"] = widget_class("info"),
        ["ui/widget/notification"] = widget_class("toast"),
        ["ui/widget/confirmbox"] = widget_class("confirm"),
        ["ui/event"] = {new = function(_, action, value) return {action = action, value = value} end},
        ["ui/widget/inputdialog"] = widget_class("input"),
        ["ui/widget/pathchooser"] = widget_class("path"),
        ["datastorage"] = {},
        ["luasettings"] = {},
        ["ui/network/manager"] = { runWhenOnline = function(_, cb) cb() end },
        ["logger"] = { dbg = noop, info = noop, warn = noop, err = noop },
        ["gettext"] = function(text) return text end,
        ["ffi/util"] = {
            template = function(text, ...)
                local args = { ... }
                return (text:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
            end,
        },
        ["apps/filemanager/filemanager"] = file_manager,
    }
    local saved = {}
    for mod, stub in pairs(stubs) do
        saved[mod] = package.loaded[mod] or false -- pragma: allowlist secret
        package.loaded[mod] = stub
    end
    local success, err = pcall(function()
        local plugin = assert(loadfile(PLUGIN .. "/main.lua"))()
        plugin.path = PLUGIN
        ui.file_manager = file_manager
        fn(plugin, ui)
    end)
    for mod, previous in pairs(saved) do
        package.loaded[mod] = previous or nil
    end
    return success, err
end

local function test_manual_sync_ui()
    local name = "manual sync shows progress, finishes quietly on success, and refreshes the File Browser"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/AI Computers.epub", "AI")
    local engine, cfg = make_engine(tmp, mock, { auto_update = false }) -- pragma: allowlist secret
    local good = true
    local success, err = with_plugin(function(plugin, ui)
        plugin.makeEngine = function() return engine end

        ui.repaint_error = true -- A failing repaint must not break the sync.
        plugin:onSyncNow()
        good = assert_eq(name .. " initial text", ui.shown[1], "GitHub Sync\nChecking connection…") and good
        good = assert_eq(name .. " listing text", ui.shown[2], "GitHub Sync\nListing books…") and good
        good = assert_eq(name .. " download text", ui.shown[3], "GitHub Sync\nSyncing… (1/1)") and good
        for i = 1, #ui.shown do
            good = assert_eq(name .. " no filename in progress " .. i,
                ui.shown[i]:find("AI Computers", 1, true), nil) and good
        end
        good = assert_true(name .. " every step repainted", ui.repaints >= #ui.shown) and good
        good = assert_eq(name .. " one dialog at a time", ui.max_open, 1) and good
        good = assert_eq(name .. " no result dialog stays open on success", #ui.open, 0) and good
        good = assert_eq(name .. " refreshed", ui.refreshes, 1) and good
        good = assert_eq(name .. " no toast", #ui.toasts, 0) and good
        local state = engine:load_state()
        good = assert_true(name .. " recorded last_sync", state.last_sync ~= nil) and good
        good = assert_contains(name .. " recorded last_result", state.last_result or "", "Downloaded 1") and good

        -- Per-file errors on manual sync still show the error summary dialog.
        ui.open, ui.shown = {}, {}
        mock:put_local("epubs/broken.epub", "BROKEN")
        local orig_download = engine.api.download_file
        engine.api.download_file = function() return false, "download failed" end -- pragma: allowlist secret
        plugin:onSyncNow()
        engine.api.download_file = orig_download
        good = assert_eq(name .. " per-file error opens result dialog", #ui.open, 1) and good
        good = assert_contains(name .. " per-file error header",
            ui.open[1].text, "GitHub Sync finished with errors.") and good
        good = assert_contains(name .. " per-file error detail",
            ui.open[1].text, "download failed") and good
        mock.files["epubs/broken.epub"] = nil
        ui.refreshes = 1

        -- Automatic sync: silent, and refreshes only when files changed.
        ui.open, ui.shown = {}, {}
        plugin:runSync({ manual = false }) -- pragma: allowlist secret
        good = assert_eq(name .. " unchanged auto sync does not refresh", ui.refreshes, 1) and good
        mock:put_local("epubs/new.epub", "NEW")
        plugin:runSync({ manual = false }) -- pragma: allowlist secret
        good = assert_eq(name .. " changed auto sync refreshes", ui.refreshes, 2) and good
        good = assert_eq(name .. " auto sync is silent", #ui.shown + #ui.toasts, 0) and good

        -- Without onRefresh, fall back to the file chooser. A closed browser is fine.
        local fallback = 0
        ui.file_manager.instance = { file_chooser = { refreshPath = function() fallback = fallback + 1 end } }
        plugin:refreshFileBrowser()
        ui.file_manager.instance = nil
        plugin:refreshFileBrowser()
        good = assert_eq(name .. " file chooser fallback", fallback, 1) and good

        -- A listing failure is fatal and keeps the enriched 404 message.
        ui.open = {}
        engine.api.list_epubs = function() return nil, "GitHub HTTP 404: Not Found" end
        plugin:onSyncNow()
        good = assert_eq(name .. " fatal closes progress", #ui.open, 1) and good
        good = assert_contains(name .. " fatal prefix", ui.open[1].text, "GitHub Sync failed:\nRepository ") and good
        good = assert_contains(name .. " fatal 404 repo", ui.open[1].text, cfg.owner .. "/" .. cfg.repo) and good

        -- A crash closes the progress dialog and does not block later syncs.
        ui.open = {}
        engine.api.list_epubs = function() error("boom") end
        plugin:onSyncNow()
        good = assert_eq(name .. " crash closes progress", #ui.open, 1) and good
        good = assert_contains(name .. " crash message", ui.open[1].text, "boom") and good
        good = assert_eq(name .. " crash resets syncing", plugin.syncing, false) and good -- pragma: allowlist secret
    end)
    good = assert_true(name .. " runs", success, tostring(err)) and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_auto_sync_notes()
    local name = "auto-sync notes on save"
    local good = true
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/open.epub", "EPUB")
    local engine, cfg, download_dir, settings_dir = make_engine(tmp, mock,
        { auto_update = false, auto_sync = false, sync_highlights = false, sync_stats = false }) -- pragma: allowlist secret
    engine:sync()
    local success, err = with_plugin(function(plugin, ui)
        local UIManager = package.loaded["ui/uimanager"]
        local NetworkMgr = package.loaded["ui/network/manager"]
        local tasks, online, top = {}, true, nil
        function UIManager.scheduleIn(_, delay, cb) tasks[#tasks + 1] = { delay = delay, cb = cb } end
        function UIManager.unschedule(_, cb)
            for i = #tasks, 1, -1 do
                if tasks[i].cb == cb then table.remove(tasks, i) end
            end
        end
        function UIManager.getTopmostVisibleWidget() return top end
        function NetworkMgr.isConnected() return online end
        function NetworkMgr.isOnline() return online end
        package.loaded["datastorage"].getSettingsDir = function() return settings_dir end
        local function run_tasks()
            local due = tasks
            tasks = {}
            for i = 1, #due do due[i].cb() end
        end

        local GitHubAPIClass = package.loaded["github_api"]
        local orig_new = GitHubAPIClass.new
        GitHubAPIClass.new = function(class, c, _, auth)
            return orig_new(class, c, function(opts) return mock:request(opts) end, auth)
        end

        local annotations = {}
        local reader = {
            document = { file = Fs.join(download_dir, "open.epub") },
            annotation = { annotations = annotations },
            doc_settings = { data = { doc_props = { title = "Open Book" }, annotations = {} } },
            bookmark = {
                setBookmarkNote = function(_, index, _, note, callback)
                    annotations[index].note = note
                    callback()
                end,
            },
        }
        top = reader
        plugin.ui = reader
        plugin.state_path = Fs.join(settings_dir, "githubsync_state.json")
        plugin.loadConfig = function() return cfg end
        plugin:onReaderReady()

        local function highlight(text, page)
            annotations[#annotations + 1] = { drawer = "lighten", pageno = page, text = text,
                datetime = "2026-12-25 12:00:0" .. page }
            good = assert_eq(name .. " event is not consumed", plugin:onAnnotationsModified(), nil) and good
        end

        -- A burst of edits becomes one upload of the unsaved, live annotations.
        local before = #mock.requests
        highlight("one", 1)
        highlight("two", 2)
        good = assert_eq(name .. " debounced", #tasks, 1) and good
        good = assert_eq(name .. " waits", tasks[1].delay >= 3, true) and good
        good = assert_eq(name .. " nothing sent yet", #mock.requests, before) and good
        run_tasks()
        good = assert_eq(name .. " one upload", #puts_under(mock, "notes/", before + 1), 1) and good
        good = assert_eq(name .. " only this book is touched", #mock.requests - before, 2) and good
        good = assert_contains(name .. " live content", mock:get("notes/open.md"), "> two") and good

        -- Editing the text of a note sends no KOReader event.
        local called = false -- pragma: allowlist secret
        reader.bookmark:setBookmarkNote(1, nil, "thought", function() called = true end)
        good = assert_true(name .. " original callback runs", called) and good
        run_tasks()
        good = assert_contains(name .. " edited note", mock:get("notes/open.md"), "**Note:** thought") and good

        -- Unchanged notes (closing the book, restyling) cost no request at all.
        before = #mock.requests
        plugin:onAnnotationsModified()
        run_tasks()
        good = assert_eq(name .. " unchanged sends no request", #mock.requests, before) and good

        -- An open dialog, such as the note editor, postpones the upload.
        top = { name = "InputDialog" }
        highlight("three", 3)
        run_tasks()
        good = assert_eq(name .. " postponed under a dialog", #mock.requests, before) and good
        good = assert_eq(name .. " rescheduled", #tasks, 1) and good
        top = reader
        run_tasks()
        good = assert_contains(name .. " pushed after the dialog", mock:get("notes/open.md"), "> three") and good

        -- Offline: silent, no retry loop, and pushed on reconnect.
        online = false -- pragma: allowlist secret
        before = #mock.requests
        highlight("four", 4)
        run_tasks()
        good = assert_eq(name .. " offline sends nothing", #mock.requests, before) and good
        good = assert_eq(name .. " offline does not loop", #tasks, 0) and good
        online = true
        plugin:onNetworkConnected()
        run_tasks()
        good = assert_contains(name .. " pushed on reconnect", mock:get("notes/open.md"), "> four") and good
        good = assert_eq(name .. " never shows anything", #ui.shown + #ui.toasts, 0) and good

        -- Offline, then Sync now.
        online = false -- pragma: allowlist secret
        highlight("five", 5)
        run_tasks()
        online = true
        plugin:onSyncNow()
        good = assert_contains(name .. " Sync now catches up", mock:get("notes/open.md"), "> five") and good
        good = assert_eq(name .. " Sync now finishes quietly", #ui.open, 0) and good
        good = assert_contains(name .. " Sync now records state",
            SyncEngine:new{ state_path = plugin.state_path }:load_state().last_result or "",
            "note files pushed 1") and good

        -- No write access: explained once, then quiet until a sync succeeds.
        ui.shown = {}
        mock.deny_put = { 403, "Resource not accessible by integration" }
        highlight("six", 6)
        run_tasks()
        highlight("seven", 7)
        run_tasks()
        good = assert_eq(name .. " denied shown once", #ui.shown, 1) and good
        good = assert_contains(name .. " denied text", ui.shown[1], "Contents: Read and write") and good
        mock.deny_put = nil
        plugin:onSyncNow()
        highlight("eight", 8)
        run_tasks()
        good = assert_contains(name .. " works again", mock:get("notes/open.md"), "> eight") and good

        -- Closed before the delay passed: the saved sidecar is used.
        highlight("nine", 9)
        local sdr = Highlights.sidecar_file_for(reader.document.file)
        write(sdr, 'return { doc_props = { title = "Open Book" }, annotations = { '
            .. '{ drawer = "lighten", pageno = 9, text = "from sidecar" } } }')
        plugin:onCloseDocument()
        reader.document = nil
        run_tasks()
        good = assert_contains(name .. " pushed after closing", mock:get("notes/open.md"), "> from sidecar") and good

        -- Switched off.
        reader.document = { file = Fs.join(download_dir, "open.epub") }
        cfg.auto_sync_notes = false -- pragma: allowlist secret
        highlight("ten", 1)
        good = assert_eq(name .. " disabled", #tasks, 0) and good

        GitHubAPIClass.new = orig_new
    end)
    good = assert_true(name .. " runs", success, tostring(err)) and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_sync_result_formatting()
    local name = "sync result dialog lists errors and truncates long lists"
    local good = true
    local success, err = with_plugin(function(plugin)
        local errors = {}
        for i = 1, 6 do
            errors[i] = "book" .. i .. ".epub: failed\nbadly"
        end
        local result = { downloaded = 2, skipped = 3, errors = errors }
        local text = plugin.formatSyncResult(result, "/books")
        good = assert_contains(name .. " header", text, "GitHub Sync finished with errors.") and good
        good = assert_contains(name .. " unchanged", text, "Downloaded: 2\nUnchanged: 3\n") and good
        good = assert_contains(name .. " errors one per line", text,
            "Errors (6):\nbook1.epub: failed badly\nbook2.epub: failed badly\n") and good
        good = assert_eq(name .. " six errors are not truncated", text:find("more", 1, true), nil) and good
        errors[7] = "book7.epub: failed"
        errors[8] = "book8.epub: failed"
        text = plugin.formatSyncResult(result, "/books")
        good = assert_contains(name .. " truncated", text, "book6.epub: failed badly\n…and 2 more") and good
        good = assert_eq(name .. " seventh hidden", text:find("book7", 1, true), nil) and good
    end)
    good = assert_true(name .. " runs", success, tostring(err)) and good
    if good then ok(name) end
end

local function test_manual_update_ui()
    local name = "manual update check shows progress, version change, and menu version without commit hashes"
    local good = true
    local success, err = with_plugin(function(plugin, ui)
        local behavior
        plugin.makeUpdater = function()
            return {
                config = { auto_update = true },
                check_and_update = function(_, opts) return behavior(opts) end,
            }
        end
        behavior = function(opts)
            local report = opts.on_progress or function() end
            report({ stage = "checking", current_version = "0.3.0" })
            report({ stage = "resolved", from_version = "v0.3.0", to_version = "v0.3.1" })
            report({ stage = "downloading", from_version = "v0.3.0", to_version = "v0.3.1",
                current = 1, total = 2, file = "main.lua" })
            report({ stage = "applying", from_version = "v0.3.0", to_version = "v0.3.1" })
            return { ok = true, updated = true, sha = "5aedb90123456789", from_version = "v0.3.0", version = "v0.3.1" }
        end
        plugin:onCheckForUpdate()
        good = assert_eq(name .. " initial checking", ui.shown[1], "GitHub Sync\nChecking for updates…") and good
        good = assert_eq(name .. " resolved", ui.shown[3], "GitHub Sync\nUpdating v0.3.0 → v0.3.1…") and good
        good = assert_eq(name .. " downloading no filename", ui.shown[4],
            "GitHub Sync\nUpdating v0.3.0 → v0.3.1… (1/2)") and good
        good = assert_eq(name .. " applying", ui.shown[5], "GitHub Sync\nInstalling update…") and good
        good = assert_eq(name .. " done", ui.shown[6], "GitHub Sync\nUpdated to v0.3.1") and good
        for i = 1, #ui.shown do
            good = assert_eq(name .. " no filename in update progress " .. i,
                ui.shown[i]:find("main.lua", 1, true), nil) and good
            good = assert_eq(name .. " no sha in update progress " .. i,
                ui.shown[i]:find("5aedb90", 1, true), nil) and good
        end
        good = assert_eq(name .. " progress closed", #ui.open, 0) and good
        good = assert_eq(name .. " restart prompt", ui.restart_text,
            "GitHub Sync updated: v0.3.0 → v0.3.1.\n\nRestart KOReader now to apply the update?") and good
        good = assert_eq(name .. " no sha in restart", ui.restart_text:find("5aedb90", 1, true), nil) and good

        -- Even if only a SHA is passed (no version), never display a commit hash.
        plugin:promptRestart({ sha = "5aedb90123456" })
        good = assert_eq(name .. " no sha fallback", ui.restart_text:find("5aedb90", 1, true), nil) and good
        good = assert_eq(name .. " generic restart text", ui.restart_text,
            "GitHub Sync was updated.\n\nRestart KOReader now to apply the update?") and good

        -- Already up to date shows version only, never a commit hash.
        plugin.update_applied = nil
        ui.open, ui.shown = {}, {}
        behavior = function()
            return { ok = true, updated = false, up_to_date = true, sha = "5aedb90123456", version = "v0.3.1" } -- pragma: allowlist secret
        end
        plugin:onCheckForUpdate()
        good = assert_eq(name .. " up to date closes progress", #ui.open, 1) and good
        good = assert_eq(name .. " up to date message", ui.open[1].text,
            "GitHub Sync is already up to date (v0.3.1).") and good
        good = assert_eq(name .. " up to date hides sha", ui.open[1].text:find("5aedb90", 1, true), nil) and good

        -- Background checks never report progress.
        plugin.update_applied = nil
        ui.shown = {}
        plugin:checkForPluginUpdate({ manual = false }) -- pragma: allowlist secret
        good = assert_eq(name .. " background is silent", #ui.shown + #ui.toasts, 0) and good

        plugin.update_applied = nil
        ui.open = {}
        behavior = function(opts)
            opts.on_progress({ stage = "checking" })
            error("boom")
        end
        plugin:onCheckForUpdate()
        good = assert_eq(name .. " crash closes progress", #ui.open, 1) and good
        good = assert_contains(name .. " crash message", ui.open[1].text, "Plugin update failed:") and good
        good = assert_eq(name .. " crash resets updating", plugin.updating, false) and good -- pragma: allowlist secret

        local function update_label()
            local items = {}
            plugin:addToMainMenu(items)
            local sub = items.githubsync.sub_item_table_func()
            for _, item in ipairs(sub) do
                local label = item.text or (item.text_func and item.text_func())
                if label:find("Check for plugin update", 1, true) then
                    return label
                end
            end
        end
        plugin.loadConfig = function() return nil end
        good = assert_eq(name .. " menu version", update_label(),
            "Check for plugin update (v" .. Updater.read_installed_version(PLUGIN) .. ")") and good
        plugin.path = "/nonexistent"
        good = assert_eq(name .. " menu without version", update_label(), "Check for plugin update") and good
    end)
    good = assert_true(name .. " runs", success, tostring(err)) and good
    if good then ok(name) end
end

local function test_dispatcher_action_and_gesture_sync()
    local name = "dispatcher registers GitHub Sync: Sync now and onGitHubSyncNow runs manual sync"
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock:put_local("epubs/Morning Read.epub", "MORNING")
    local engine = make_engine(tmp, mock, { auto_update = false }) -- pragma: allowlist secret
    local good = true

    local orig_dispatcher = package.loaded["dispatcher"]
    local registered = {}
    package.loaded["dispatcher"] = {
        registerAction = function(_, action_id, opts)
            registered[#registered + 1] = { id = action_id, opts = opts }
        end,
    }

    local success, err = with_plugin(function(plugin, ui)
        package.loaded["datastorage"].getSettingsDir = function() return tmp end
        package.loaded["luasettings"].open = function()
            return { readSetting = function() return nil end, flush = function() end }
        end
        plugin.ui = { menu = { registerToMainMenu = function() end } }

        plugin:init()
        good = assert_eq(name .. " registers both on init", #registered, 2) and good
        good = assert_eq(name .. " action id", registered[1] and registered[1].id, "githubsync_sync_now") and good
        good = assert_eq(name .. " streak event", registered[2] and registered[2].opts.event, "GitHubSyncStreak") and good
        local opts = registered[1] and registered[1].opts or {}
        good = assert_eq(name .. " category", opts.category, "none") and good
        good = assert_eq(name .. " event", opts.event, "GitHubSyncNow") and good
        good = assert_eq(name .. " title", opts.title, "GitHub Sync: Sync now") and good
        good = assert_eq(name .. " general", opts.general, true) and good

        -- Triggering the Dispatcher event runs the full interactive manual sync flow.
        plugin.makeEngine = function() return engine end
        local handled = plugin:onGitHubSyncNow()
        good = assert_eq(name .. " returns true", handled, true) and good
        good = assert_eq(name .. " progress shown", ui.shown[1], "GitHub Sync\nChecking connection…") and good
        good = assert_eq(name .. " no result dialog on success", #ui.open, 0) and good
        good = assert_eq(name .. " no toast on success", #ui.toasts, 0) and good
        good = assert_contains(name .. " downloaded 1 in state", engine:load_state().last_result or "", "Downloaded 1") and good
        good = assert_eq(name .. " refreshed file browser", ui.refreshes, 1) and good

        -- Missing dispatcher module must not throw.
        package.loaded["dispatcher"] = nil
        local no_disp_ok, no_disp_err = pcall(plugin.onDispatcherRegisterActions, plugin)
        good = assert_true(name .. " missing dispatcher safe", no_disp_ok, tostring(no_disp_err)) and good
    end)

    package.loaded["dispatcher"] = orig_dispatcher
    good = assert_true(name .. " runs", success, tostring(err)) and good
    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_updater_never_shows_commit_sha()
    local name = "updater main and releases channels never expose commit hashes in UI text"
    local tmp = tempdir()
    local sha = "5aedb90deadbeef1234567890abcdef123456789"
    local short_sha = sha:sub(1, 7)
    local mock = MockGitHub:new({
        owner = "nhoelterhoff",
        repo = "githubsync.koplugin",
        branch = "main",
        commit_sha = sha,
    })
    populate_remote_plugin(mock, 9)
    mock:put_local("githubsync.koplugin/_meta.lua", 'return { fullname = "GitHub Sync", version = "0.3.1" }\n')

    local updater, plugin_dir, state_path = setup_updater_env(tmp, mock, { update_channel = "main" })
    write(Fs.join(plugin_dir, "_meta.lua"), 'return { fullname = "GitHub Sync", version = "0.3.1" }\n')
    write(state_path, Json.encode({ plugin_commit_sha = "1111111111111111111111111111111111111111" }))

    local good = true
    -- Default update_channel must be "releases".
    good = assert_eq(name .. " default update_channel", Config.DEFAULTS.update_channel, "releases") and good
    good = assert_eq(name .. " normalize default channel", Config.normalize({}).update_channel, "releases") and good

    -- Same-version main commit: detects new SHA internally, displays v0.3.1 (never SHA).
    local res = updater:check_and_update({ force = true })
    good = assert_true(name .. " same-version main updated", res.updated, res.error) and good
    good = assert_eq(name .. " same-version main sha tracked", res.sha, sha) and good
    good = assert_eq(name .. " same-version main version", res.version, "v0.3.1") and good
    good = assert_eq(name .. " same-version main from", res.from_version, "v0.3.1") and good

    local success, err = with_plugin(function(plugin, ui)
        plugin:promptRestart(res)
        good = assert_eq(name .. " same-version restart text", ui.restart_text,
            "GitHub Sync was updated to v0.3.1.\n\nRestart KOReader now to apply the update?") and good
        good = assert_eq(name .. " restart has no sha", ui.restart_text:find(short_sha, 1, true), nil) and good

        -- Last sync status never shows commit hash either.
        plugin.path = plugin_dir
        plugin.state_path = state_path
        plugin.loadConfig = function() return nil end
        ui.open = {}
        plugin:onLastSyncStatus()
        good = assert_eq(name .. " status dialog open", #ui.open, 1) and good
        good = assert_contains(name .. " status shows version", ui.open[1].text, "Plugin version: v0.3.1") and good
        good = assert_eq(name .. " status has no sha", ui.open[1].text:find(short_sha, 1, true), nil) and good
    end)
    good = assert_true(name .. " runs", success, tostring(err)) and good

    Fs.remove_tree(tmp)
    if good then ok(name) end
end

local function test_progress_dialog_native_and_fallback()
    local name = "progress dialog renders native ProgressWidget, clamps values, closes cleanly, and falls back"
    local good = true

    -- 1. Clamp edge cases
    good = assert_eq(name .. " clamp negative", ProgressDialog.clamp(-0.5), 0) and good
    good = assert_eq(name .. " clamp over 1", ProgressDialog.clamp(1.75), 1) and good
    good = assert_eq(name .. " clamp mid", ProgressDialog.clamp(0.42), 0.42) and good
    good = assert_eq(name .. " clamp nil", ProgressDialog.clamp(nil), 0) and good
    good = assert_eq(name .. " clamp nan", ProgressDialog.clamp(0 / 0), 0) and good

    -- 2. Native KOReader widget mode
    local shown, closed, dirty_calls, repaints, layout_resets = {}, {}, 0, 0, 0
    local ui_stub = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function(_, w) closed[#closed + 1] = w end,
        setDirty = function() dirty_calls = dirty_calls + 1 end,
        forceRePaint = function() repaints = repaints + 1 end,
    }
    local function make_widget(kind)
        return {
            new = function(_, o)
                o = o or {}
                o._kind = kind
                return o
            end,
        }
    end
    local TextWidgetStub = {
        new = function(_, o)
            o = o or {}
            o._kind = "text"
            function o:setText(t)
                self.text = t
            end
            return o
        end,
    }
    local ProgressWidgetStub = {
        new = function(_, o)
            o = o or {}
            o._kind = "progress"
            function o:setPercentage(p)
                self.percentage = p
            end
            return o
        end,
    }
    local VerticalGroupStub = {
        new = function(_, o)
            o = o or {}
            o._kind = "vgroup"
            function o:resetLayout()
                layout_resets = layout_resets + 1
            end
            return o
        end,
    }
    local native_stubs = {
        ["device"] = {
            screen = {
                getWidth = function() return 1072 end,
                getHeight = function() return 1448 end,
                scaleBySize = function(_, n) return n end,
            },
        },
        ["ui/widget/container/centercontainer"] = make_widget("center"),
        ["ui/widget/container/framecontainer"] = make_widget("frame"),
        ["ui/widget/verticalgroup"] = VerticalGroupStub,
        ["ui/widget/verticalspan"] = make_widget("span"),
        ["ui/widget/textwidget"] = TextWidgetStub,
        ["ui/widget/progresswidget"] = ProgressWidgetStub,
        ["ui/size"] = {
            padding = { large = 15, default = 10 },
            span = { vertical_default = 8, vertical_large = 14 },
            border = { window = 2, thin = 1 },
            radius = { window = 8, default = 2 },
        },
        ["ui/geometry"] = make_widget("geom"),
        ["ui/font"] = { getFace = function(_, face) return face end },
        ["ffi/blitbuffer"] = { COLOR_WHITE = 0, COLOR_BLACK = 1 },
    }
    local saved = {}
    for mod, stub in pairs(native_stubs) do
        saved[mod] = package.loaded[mod] or false -- pragma: allowlist secret
        package.loaded[mod] = stub
    end

    local dlg = ProgressDialog:new{
        title = "GitHub Sync",
        text = "Checking connection…",
        fraction = 0.05,
        ui_manager = ui_stub,
    }
    dlg:show()
    good = assert_eq(name .. " native mode active", dlg.is_fallback, false) and good -- pragma: allowlist secret
    good = assert_eq(name .. " native shown once", #shown, 1) and good
    good = assert_eq(name .. " initial percentage", dlg._progress.percentage, 0.05) and good
    good = assert_eq(name .. " initial status text", dlg._status.text, "Checking connection…") and good

    dlg:update(0.6, "Syncing… (3/5)")
    good = assert_eq(name .. " updated percentage", dlg._progress.percentage, 0.6) and good
    good = assert_eq(name .. " updated status text", dlg._status.text, "Syncing… (3/5)") and good
    good = assert_eq(name .. " still single native dialog", #shown, 1) and good
    good = assert_eq(name .. " dirty called", dirty_calls, 1) and good
    good = assert_eq(name .. " layout reset", layout_resets, 1) and good

    dlg:update(5.0, "Sync complete")
    good = assert_eq(name .. " update clamps >1", dlg._progress.percentage, 1) and good
    dlg:update(-2.0)
    good = assert_eq(name .. " update clamps <0", dlg._progress.percentage, 0) and good

    dlg:close()
    good = assert_eq(name .. " native closed once", #closed, 1) and good
    dlg:close()
    good = assert_eq(name .. " close is idempotent", #closed, 1) and good
    good = assert_true(name .. " repaints invoked", repaints >= 4) and good

    for mod, prev in pairs(saved) do
        package.loaded[mod] = prev or nil
    end

    -- 3. Fallback mode when native widgets are unavailable
    local orig_info = package.loaded["ui/widget/infomessage"]
    package.loaded["ui/widget/infomessage"] = make_widget("info")
    shown, closed = {}, {}
    local fb = ProgressDialog:new{
        title = "GitHub Sync",
        text = "Checking for updates…",
        fraction = 0.1,
        ui_manager = ui_stub,
    }
    fb:show()
    good = assert_eq(name .. " fallback mode active", fb.is_fallback, true) and good
    good = assert_eq(name .. " fallback text", shown[1].text, "GitHub Sync\nChecking for updates…") and good
    fb:update(0.5, "Updating to v0.3.1…")
    good = assert_eq(name .. " fallback closed previous", #closed, 1) and good
    good = assert_eq(name .. " fallback updated text", shown[2].text, "GitHub Sync\nUpdating to v0.3.1…") and good
    fb:close()
    good = assert_eq(name .. " fallback closed on close", #closed, 2) and good
    package.loaded["ui/widget/infomessage"] = orig_info

    if good then ok(name) end
end

local function test_tools_menu_pinning_and_slim_menu()
    local name = "tools menu pins GitHub Sync to top of page 1 and slims top-level menu to 4 items"
    local good = true

    local orig_fm = package.loaded["ui/elements/filemanager_menu_order"]
    local orig_rd = package.loaded["ui/elements/reader_menu_order"]

    local success, err = with_plugin(function(plugin)
        -- 1. Safe when KOReader menu_order modules are absent.
        package.loaded["ui/elements/filemanager_menu_order"] = nil
        package.loaded["ui/elements/reader_menu_order"] = nil
        local ok_missing, err_missing = pcall(plugin.pinToToolsMenu)
        good = assert_true(name .. " missing menu_order safe", ok_missing, tostring(err_missing)) and good

        -- 2. Inserts at index 1 in both filemanager and reader tools tables, idempotently.
        local fm_order = { tools = { "statistics", "readtimer", "calibre" } }
        local rd_order = { tools = { "statistics", "githubsync", "readtimer" } }
        package.loaded["ui/elements/filemanager_menu_order"] = fm_order
        package.loaded["ui/elements/reader_menu_order"] = rd_order

        plugin.pinToToolsMenu()
        plugin.pinToToolsMenu()
        good = assert_eq(name .. " fm index 1", fm_order.tools[1], "githubsync") and good
        good = assert_eq(name .. " fm no duplicate", #fm_order.tools, 4) and good
        good = assert_eq(name .. " rd moved to index 1", rd_order.tools[1], "githubsync") and good
        good = assert_eq(name .. " rd no duplicate", #rd_order.tools, 3) and good

        -- 3. Slimmed-down menu when NOT configured: create, connect, Check for plugin update, Settings.
        plugin.loadConfig = function() return Config.normalize({}) end
        local items = {}
        plugin:addToMainMenu(items)
        good = assert_eq(name .. " sorting_hint tools", items.githubsync.sorting_hint, "tools") and good
        local uncfg_menu = items.githubsync.sub_item_table_func()
        good = assert_eq(name .. " unconfigured has 4 items", #uncfg_menu, 4) and good
        good = assert_eq(name .. " unconfigured item 1", uncfg_menu[1].text, "Create a new library") and good
        good = assert_eq(name .. " unconfigured item 2", uncfg_menu[2].text, "Connect my library") and good
        good = assert_contains(name .. " unconfigured item 3", uncfg_menu[3].text_func(), "Check for plugin update") and good
        good = assert_eq(name .. " unconfigured item 4", uncfg_menu[4].text, "Settings") and good

        -- With a repository in the config file, only the sign-in is missing.
        plugin.loadConfig = function() return Config.normalize({ owner = "niklas", repo = "books" }) end
        good = assert_eq(name .. " prefilled item 1",
            items.githubsync.sub_item_table_func()[1].text, "Sign in with GitHub") and good

        -- 4. Slimmed-down menu when configured: Sync now, Reading streak, Check for plugin update, Settings.
        plugin.loadConfig = function()
            return Config.normalize({ owner = "niklas", repo = "books", token = "ghu_real_token" })
        end
        local cfg_menu = items.githubsync.sub_item_table_func()
        good = assert_eq(name .. " configured has 4 items", #cfg_menu, 4) and good
        good = assert_eq(name .. " configured item 1", cfg_menu[1].text, "Sync now") and good
        good = assert_eq(name .. " configured item 2", cfg_menu[2].text, "Reading streak") and good
        good = assert_contains(name .. " configured item 3", cfg_menu[3].text_func(), "Check for plugin update") and good
        good = assert_eq(name .. " configured item 4", cfg_menu[4].text, "Settings") and good

        -- 5. Settings contains Account & repository submenu and Diagnostics submenu.
        local settings_items = cfg_menu[4].sub_item_table
        good = assert_eq(name .. " settings item 1 Account & repository", settings_items[1].text, "Account & repository") and good
        good = assert_eq(name .. " account submenu count", #settings_items[1].sub_item_table, 3) and good
        local by_text = {}
        for i = 1, #settings_items do
            by_text[settings_items[i].text] = settings_items[i]
        end
        good = assert_eq(name .. " notes toggle on", by_text["Sync highlights & notes"].checked_func(), true) and good
        good = assert_eq(name .. " auto notes toggle on", by_text["Auto-sync notes on save"].checked_func(), true) and good
        local diag = settings_items[#settings_items]
        good = assert_eq(name .. " diagnostics submenu", diag.text, "Diagnostics") and good
        good = assert_eq(name .. " diagnostics count", #diag.sub_item_table, 3) and good
        good = assert_eq(name .. " diag 1", diag.sub_item_table[1].text, "Test connection") and good
        good = assert_eq(name .. " diag 2", diag.sub_item_table[2].text, "Last sync status") and good
        good = assert_eq(name .. " diag 3", diag.sub_item_table[3].text, "Reload config file") and good
    end)

    package.loaded["ui/elements/filemanager_menu_order"] = orig_fm
    package.loaded["ui/elements/reader_menu_order"] = orig_rd
    good = assert_true(name .. " runs", success, tostring(err)) and good
    if good then ok(name) end
end

local function test_device_flow_qr_size()
    local name = "sign-in QR code is sized to 60% of the shorter screen side"
    local saved_device, saved_qr = package.loaded["device"], package.loaded["ui/widget/qrmessage"]
    local width, height = 1072, 1448
    package.loaded["device"] = {
        screen = {
            getWidth = function() return width end,
            getHeight = function() return height end,
        },
    }
    package.loaded["ui/widget/qrmessage"] = { new = function(_, o) return o end }
    local good = true
    local success, err = with_plugin(function(plugin, ui)
        plugin:showDeviceFlowQR("https://github.com/login/device")
        good = assert_eq(name .. " portrait width", ui.open[1].width, 643) and good
        good = assert_eq(name .. " portrait height", ui.open[1].height, 643) and good
        width, height = 1024, 758
        plugin:showDeviceFlowQR("https://github.com/login/device")
        good = assert_eq(name .. " replaces the open code", #ui.open, 1) and good
        good = assert_eq(name .. " landscape width", ui.open[1].width, 454) and good
    end)
    package.loaded["device"], package.loaded["ui/widget/qrmessage"] = saved_device, saved_qr
    good = assert_true(name .. " runs", success, tostring(err)) and good
    if good then ok(name) end
end

-- Run
local function test_reading_progress()
    local name = "cross-device EPUB progress, offline recovery, edition isolation and resume"
    local Progress = require("reading_progress")
    local mock = MockGitHub:new()
    mock:put_local("epubs/Books/test.epub", "Book")
    local engine, cfg, dir, settings = make_engine(tempdir(), mock)
    assert(engine:sync().ok)
    local file = Fs.join(settings, "githubsync_progress.json")
    local first = Progress.open(engine, file)
    local path = Fs.join(dir, "Books/test.epub")
    local sha = assert(first:edition(path))
    assert(not first:edition("/outside/test.epub"))
    local now = os.time()
    first:record(sha, 0.6, "/body/DocFragment[2]/body/p[1]", now - 60)
    mock.fail_put = true
    assert(not first:flush())
    mock.fail_put = false
    first = Progress.open(engine, file)
    assert(first:flush())
    local count = #mock.requests
    first:record(sha, 0.6, "/body/DocFragment[2]/body/p[1]", now)
    assert(first:flush() and #mock.requests == count)
    assert(not first:latest(sha, true))
    local second = Progress.open(engine, Fs.join(settings, "second.json"))
    local other = assert(second:latest(sha))
    assert(other.timestamp == now - 60 and other.source == "KOReader")
    local action, xp = Progress.target({isXPointerInDocument = function() return true end}, other)
    assert(action == "GotoXPointer" and xp == other.xpointer)
    second:review(sha, other.timestamp)
    assert(not second:latest(sha))
    assert(second:latest(sha, true))
    second:record(sha, 0.4, "/body/p", now - 30)
    assert(second:flush())
    assert(first:latest(sha).progress == 0.4)
    local root = "metadata/progress/" .. sha .. "/"
    local record = {schema = 1, source = "iPhone", contentSHA = sha, timestamp = now,
        passage = "A passage long enough to match.", progress = 0.7}
    mock:put_local(root .. "ab-cd.json", Json.encode(record))
    record.contentSHA = "wrong"
    record.timestamp = now + 10
    mock:put_local(root .. "aaa.json", Json.encode(record))
    mock:put_local(root .. "bbb.json", "bad json")
    local phone = assert(first:latest(sha))
    assert(phone.progress == 0.7 and phone.source == "iPhone")
    local hits = {{start = "/body/p[3]"}}
    local doc = {file = path, findAllText = function() return hits end}
    assert(Progress.target(doc, phone) == "GotoXPointer")
    hits[2] = {start = "/body/p[5]"}
    assert(Progress.target(doc, phone) == "GotoPercent")
    local success, err = with_plugin(function(plugin, ui)
        local event
        plugin.ui = {document = doc, rolling = {
            getLastProgress = function() return "/body/p[2]" end,
            getLastPercent = function() return 0.2 end,
        }, handleEvent = function(_, e) event = e end}
        plugin.loadConfig = function() return cfg end
        plugin.makeEngine = function() return engine end
        package.loaded["datastorage"].getSettingsDir = function() return settings end
        plugin:syncProgress(true, true)
        assert(not event and #ui.open == 1)
        ui.open[1].ok_callback()
        assert(event and event.action == "GotoPercent" and event.value == 70)
        plugin:saveProgress()
        assert(not Progress.open(engine, file):latest(sha))
    end)
    assert(success, err)
    cfg.branch = "different"
    assert(not next(Progress.open(engine, file).books))
    ok(name)
end

local function press(ui, text)
    for i = #ui.open, 1, -1 do
        for _, row in ipairs(ui.open[i].buttons or {}) do
            for _, button in ipairs(row) do
                if button.text == text then
                    button.callback()
                    return
                end
            end
        end
    end
    error("no button called " .. text)
end

-- fn(plugin, ui, mock, saved) with a signed-in user who has no library yet.
local function with_setup(fn)
    local LibrarySetup = require("library_setup")
    local tmp = tempdir()
    local mock = MockGitHub:new()
    mock.account = { login = "reader", installations = {
        { id = 1, account = { login = "reader" }, permissions = { contents = "write", repository_creation = "write" },
            html_url = "https://github.com/settings/installations/1" },
    } }
    local pagefold = MockGitHub:new()
    for _, file in ipairs(LibrarySetup.FILES) do
        pagefold:put_local(file.source, (file.book and "PK " or "text ") .. file.source)
    end
    mock.others["nhoelterhoff/pagefold"] = pagefold
    local settings = Fs.join(tmp, "settings")
    Fs.mkdir_p(settings)
    local original_new = GitHubAPI.new
    GitHubAPI.new = function(class, cfg, http, auth)
        return original_new(class, cfg, http or function(o) return mock:request(o) end, auth)
    end
    local success, err = with_plugin(function(plugin, ui)
        package.loaded["ui/widget/buttondialog"] = {
            new = function(_, o)
                o.kind, o.text = "buttons", o.title
                return o
            end,
        }
        package.loaded["ffi/util"].sleep = function() end
        package.loaded["datastorage"].getSettingsDir = function() return settings end
        local saved = {}
        plugin.settings = {
            readSetting = function(_, key) return saved[key] end,
            saveSetting = function(_, key, value) saved[key] = Json.decode(Json.encode({ value }))[1] end,
            delSetting = function(_, key) saved[key] = nil end,
            flush = function() end,
        }
        plugin.path = Fs.join(tmp, "plugin")
        plugin.state_path = Fs.join(settings, "state.json")
        plugin.settings_file = Fs.join(settings, "githubsync.lua")
        plugin.loadConfig = function(self)
            self.config = Config.normalize({
                token = "github_pat_test", download_dir = Fs.join(tmp, "Daily"), auto_update = false,
                owner = saved.owner, repo = saved.repo, branch = saved.branch, sync_stats = false,
            })
            return self.config
        end
        fn(plugin, ui, mock, saved, tmp)
    end)
    package.loaded["ui/widget/buttondialog"] = nil
    GitHubAPI.new = original_new
    Fs.remove_tree(tmp)
    assert(success, err)
end

local function run_setup_test(name, fn)
    local success, err = pcall(with_setup, fn)
    if success then ok(name) else fail(name, tostring(err)) end
end

local function created(mock)
    for _, request in ipairs(mock.requests) do
        if request.create then return request.create end
    end
end

local function test_new_library()
    local LibrarySetup = require("library_setup")
    run_setup_test("a new library is private and starts with the agent files and guides", function(plugin, ui, mock, saved, tmp)
        plugin:startSetup(true)
        assert(not created(mock), "nothing may be created before the user agrees")
        press(ui, "Create my library")
        local request = assert(created(mock))
        assert(request.name == "my-library" and request.private == true)
        assert(saved.owner == "reader" and saved.repo == "my-library" and saved.new_library == nil)
        local puts = {}
        for _, r in ipairs(mock.requests) do puts[#puts + 1] = r.put end
        assert(puts[1].path == "epubs/README.md" and puts[1].branch == nil, "the first commit names no branch")
        assert(#puts == #LibrarySetup.FILES + 1)
        for i, file in ipairs(LibrarySetup.FILES) do
            assert(puts[i + 1].path == (file.path or "epubs/" .. file.book) and puts[i + 1].branch == "main")
            assert(mock:get(puts[i + 1].path) == mock.others["nhoelterhoff/pagefold"]:get(file.source))
            assert(not file.book or Fs.is_file(Fs.join(tmp, "Daily", file.book)), "guide is not on the device")
        end
        for _, r in ipairs(mock.others["nhoelterhoff/pagefold"].requests) do
            assert(not r.headers["Authorization"], "the token must not be used for the public files")
        end
        assert(ui.shown[#ui.shown]:find("Your library is ready: reader/my-library", 1, true))

        -- A deleted guide does not come back.
        mock.files["epubs/Reading in Pagefold.epub"] = nil
        assert(plugin:runSync({ manual = true }).ok)
        assert(not mock:get("epubs/Reading in Pagefold.epub"))
    end)

    run_setup_test("an interrupted library setup continues with the next sync", function(plugin, ui, mock, saved)
        mock.fail_put_paths["epubs/Your Library on GitHub.epub"] = true
        plugin:startSetup(true)
        press(ui, "Create my library")
        assert(#saved.new_library.files == 2 and saved.new_library.started)
        assert(mock:get("epubs/Reading in Pagefold.epub"))
        mock.fail_put_paths = {}
        mock:put_local("AGENTS.md", "mine")
        assert(plugin:runSync({ manual = false }).ok)
        assert(saved.new_library == nil and mock:get("epubs/The Daily Edition - Sample.epub"))
        assert(mock:get("AGENTS.md") == "mine")
    end)

    run_setup_test("a file that Pagefold no longer has does not block the library", function(plugin, ui, mock, saved)
        mock.others["nhoelterhoff/pagefold"].files["app/library/CLAUDE.md"] = nil
        plugin:startSetup(true)
        press(ui, "Create my library")
        assert(saved.new_library == nil and not mock:get("CLAUDE.md"))
        assert(mock:get("epubs/The Daily Edition - Sample.epub"))
    end)

    run_setup_test("a refused library shows GitHub's answer and a way on", function(plugin, ui, mock, saved)
        local account = mock.account
        account.deny_create = { 403, { message = "Resource not accessible by integration" } }
        plugin:startSetup(true)
        press(ui, "Create my library")
        local text = ui.shown[#ui.shown]
        assert(text:find("Resource not accessible by integration", 1, true) and text:find("do it there", 1, true), text)

        account.installations[1].permissions.repository_creation = nil
        plugin:createLibrary()
        text = ui.shown[#ui.shown]
        assert(text:find("One permission is missing", 1, true) and text:find("github.com/settings/installations/1", 1, true), text)

        account.installations = {}
        plugin:createLibrary()
        assert(ui.shown[#ui.shown]:find("not installed in your account", 1, true), ui.shown[#ui.shown])

        account.deny_create = { 422, { message = "Repository creation failed.",
            errors = { { message = "name already exists on this account" } } } }
        plugin:createLibrary()
        assert(ui.shown[#ui.shown]:find("already have a repository called my-library", 1, true))
        account.deny_create = { 422, { message = "Repository creation failed.", errors = { { message = "Some reason" } } } }
        plugin:createLibrary()
        assert(ui.shown[#ui.shown]:find("Some reason", 1, true))
        assert(saved.repo == nil and saved.new_library == nil)
    end)

    run_setup_test("connecting a repository adds no guides and warns about public ones", function(plugin, ui, mock, saved)
        local repo = { full_name = "reader/books", owner = "reader", name = "books", private = false, default_branch = "main" }
        mock:put_local("epubs/mine.epub", "PK mine")
        plugin._setup_create = false
        plugin:selectRepo(repo)
        assert(saved.repo == nil and ui.shown[#ui.shown]:find("reader/books is public", 1, true))
        press(ui, "Use it although it is public")
        assert(saved.repo == "books" and saved.new_library == nil)
        assert(plugin:runSync({ manual = true }).downloaded == 1)
        assert(not mock:get("AGENTS.md") and not mock:get("epubs/README.md"))

        -- An empty one only gets the folder, without which neither app can list it.
        mock.files = {}
        repo.private = true
        plugin:selectRepo(repo)
        assert(plugin:runSync({ manual = true }).ok)
        assert(mock:get("epubs/README.md") and not mock:get("AGENTS.md"))

        -- A library made by hand has to be private too, and then gets everything.
        mock.files, repo.private, plugin._setup_create = {}, false, true
        plugin:selectRepo(repo)
        assert(not mock:get("epubs/README.md"))
        repo.private = true
        plugin:selectRepo(repo)
        assert(mock:get("AGENTS.md") and mock:get("epubs/Reading in Pagefold.epub"))
    end)
end

local function test_book_text_stays_quoted()
    local name = "line breaks in a book's text cannot pass as the reader's note"
    local evil = "x"
    for _, brk in ipairs({ "\n", "\r", "\r\n", "\v", "\f", "\194\133", "\226\128\168", "\226\128\169" }) do
        evil = evil .. brk .. "**Note:** from the book"
    end
    local meta = {
        doc_props = { title = evil, authors = evil },
        annotations = {
            { text = evil, chapter = evil, pageno = 1, drawer = "lighten", pos0 = "a", note = "mine" },
            { text = evil, chapter = evil, pageno = 2 },
        },
    }
    local good = true
    for kind, markdown in pairs({
        highlights = Highlights.render_markdown(Highlights.extract(meta), { source_file = evil }),
        notes = NotesExport.render(meta, "/books/a.epub"),
    }) do
        local notes = {}
        markdown = markdown:gsub("[\v\f\r]", "\n"):gsub("\194\133", "\n"):gsub("\226\128[\168\169]", "\n")
        for line in markdown:gmatch("[^\n]+") do
            if line:match("^%s*%*%*Note") then
                notes[#notes + 1] = line
            end
        end
        good = assert_eq(name .. " " .. kind, table.concat(notes, "|"), "**Note:** mine") and good
    end
    if good then ok(name) end
end

local function test_reading_streak()
    local name = "reading streak"
    local Streak = require("reading_streak")
    local function set(days)
        local out = {}
        for _, day in ipairs(days) do out[day] = true end
        return out
    end
    -- The same days and numbers as in Pagefold's unit tests.
    local read = set({ "2026-02-26", "2026-02-27", "2026-02-28", "2026-03-01", "2026-03-03", "2026-03-04" })
    local good = true
    for today, expected in pairs({ ["2026-03-04"] = "2 4 3", ["2026-03-05"] = "2 4 3", ["2026-03-06"] = "0 4 3" }) do
        local s = Streak.summarize(read, {}, today)
        good = assert_eq(name .. " on " .. today, s.streak .. " " .. s.longest .. " " .. s.month, expected) and good
    end
    local week = {}
    for i, entry in ipairs(Streak.summarize(read, {}, "2026-03-05").week) do week[i] = entry.read and "x" or "." end
    good = assert_eq(name .. " week", table.concat(week), "xxx.xx.") and good
    good = assert_eq(name .. " empty", Streak.summarize({}, {}, "2026-03-05").streak, 0) and good
    local added = Streak.summarize({ ["2026-03-03"] = true }, { ["2026-03-04"] = 60, ["2026-03-05"] = 59 }, "2026-03-05")
    good = assert_eq(name .. " time", added.streak .. " " .. added.minutes .. " " .. tostring(added.today), "2 2 false") and good
    good = assert_eq(name .. " new year", Streak.shift("2027-01-01", -1), "2026-12-31") and good
    for _, at in ipairs({ 951782400, 1767182400, 1798761599 }) do
        good = assert_eq(name .. " local day", Streak.local_day(os.date("!%Y-%m-%dT%H:%M:%SZ", at)), os.date("%Y-%m-%d", at)) and good
    end

    -- Phone days: only Pagefold's commits, kept in a file, and later only what is new.
    local file = Fs.join(tempdir(), "streak.json")
    local cfg = { owner = "o", repo = "r", branch = "main", metadata_path = "metadata", stats_path = "stats", token = "t" }
    local commits, urls, contents = {}, {}, {}
    local function commit(message, date) return { commit = { message = message, author = { date = date } } } end
    for i = 1, 100 do commits[i] = commit("Save iPhone reading position", "2026-03-04T12:00:00Z") end
    commits[101] = commit("Save iPhone reading position", "2026-03-03T12:00:00Z")
    commits[102] = commit("Save KOReader reading position", "2026-03-01T12:00:00Z")
    local status = 200
    local api = GitHubAPI:new(cfg, function(opts)
        local folder = opts.url:match("/contents/([^?]+)")
        if folder then return status, Json.encode(contents[folder] or {}) end
        urls[#urls + 1] = opts.url
        local page, out = tonumber(opts.url:match("[?&]page=(%d+)")), {}
        for i = (page - 1) * 100 + 1, math.min(page * 100, #commits) do out[#out + 1] = commits[i] end
        return status, #out > 0 and Json.encode(out) or "[]"
    end)
    good = assert_eq(name .. " nothing known yet", Streak.phone_data(cfg, file), nil) and good
    good = assert_true(name .. " fetch", Streak.fetch(api, cfg, file)) and good
    good = assert_eq(name .. " phone days", table.concat(Streak.phone_data(cfg, file).days, " "), "2026-03-03 2026-03-04") and good
    good = assert_eq(name .. " two pages", #urls, 2) and good
    commits = { commit("Save iPhone reading position", "2026-03-05T12:00:00Z") }
    good = assert_true(name .. " fetch again", Streak.fetch(api, cfg, file)) and good
    good = assert_contains(name .. " only new ones", urls[3], "since=2026-03-03T00%3A00%3A00Z") and good
    status = 500
    good = assert_eq(name .. " refused", Streak.fetch(api, cfg, file), nil) and good
    good = assert_eq(name .. " kept", #Streak.phone_data(cfg, file).days, 3) and good

    -- Once Pagefold saves time, commits only count until that day, and only changed files are read.
    status = 200
    local read_seconds, reads = Streak.read_seconds, 0
    Streak.read_seconds = function()
        reads = reads + 1
        return { ["2026-03-06"] = 90 }
    end
    contents["stats/iphone"] = { { type = "dir", name = "abc" } }
    contents["stats/iphone/abc"] = { { type = "file", name = "2026-03.sqlite3", sha = "one" } }
    commits = { commit("Save iPhone reading position", "2026-03-08T12:00:00Z"), commit("Save iPhone reading position", "2026-03-06T12:00:00Z") }
    for _ = 1, 2 do good = assert_true(name .. " time", Streak.fetch(api, cfg, file)) and good end
    Streak.read_seconds = read_seconds
    local data = Streak.phone_data(cfg, file)
    good = assert_eq(name .. " read once", reads, 1) and good
    good = assert_eq(name .. " seconds", data.phones["stats/iphone/abc/2026-03.sqlite3"].seconds["2026-03-06"], 90) and good
    good = assert_eq(name .. " late commit", table.concat(data.days, " "), "2026-03-03 2026-03-04 2026-03-05 2026-03-06") and good
    cfg.repo = "other"
    good = assert_eq(name .. " other library", Streak.phone_data(cfg, file), nil) and good
    good = assert_eq(name .. " no statistics", next(Streak.read_seconds("/nonexistent/statistics.sqlite3")), nil) and good
    if good then ok(name) end
end

test_reading_streak()
test_book_text_stays_quoted()
test_new_library()
test_reading_progress()
test_config_defaults_and_override()
test_config_plugin_fallback()
test_base64()
test_parser_and_highlights()
test_sha256()
test_api_base_override()
test_sha256_large_payloads()
test_json_roundtrip()
test_github_api_and_diff()
test_mirror_delete_safety()
test_archive_on_read_happy_path()
test_archive_on_read_percent_threshold()
test_archive_upload_failure_rolls_back()
test_archive_remote_delete_failure_rolls_back()
test_archive_disabled_leaves_finished_books()
test_stats_backup()
test_updater_up_to_date_noop()
test_updater_downloads_swaps_and_preserves_config()
test_updater_aborts_on_lua_syntax_error()
test_updater_aborts_on_http_failure()
test_updater_auto_update_disabled()
test_updater_releases_channel()
test_updater_releases_channel_no_release_yet()
test_auth_device_flow_start_and_polling()
test_auth_silent_refresh_proactive_and_reactive()
test_config_prefilled_plus_device_flow_and_pat_precedence()
test_updater_preserves_auth_json()
test_repo_listing_and_selection()
test_default_http_request_luasec_and_redirects()
test_tls_certificate_verification()
test_repo_404_error_formatting()
test_sync_progress_events()
test_git_blob_sha()
test_notes_rendering()
test_notes_legacy_format()
test_notes_remote_path()
test_notes_sync_create_update_skip()
test_put_file_sha_handling()
test_notes_permission_errors()
test_auto_sync_notes()
test_updater_progress_events()
test_manual_sync_ui()
test_sync_result_formatting()
test_manual_update_ui()
test_dispatcher_action_and_gesture_sync()
test_updater_never_shows_commit_sha()
test_progress_dialog_native_and_fallback()
test_tools_menu_pinning_and_slim_menu()
test_device_flow_qr_size()

io.stdout:write(string.format("\n%d passed, %d failed\n", passed, failed))
if failed > 0 then
    os.exit(1)
end
