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
local Base64 = require("base64")
local Hash = require("hash")
local Parser = require("lua_parser")
local Highlights = require("highlights")
local Fs = require("fsutil")
local GitHubAPI = require("github_api")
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

-- Run
test_config_defaults_and_override()
test_config_plugin_fallback()
test_base64()
test_parser_and_highlights()
test_sha256()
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

io.stdout:write(string.format("\n%d passed, %d failed\n", passed, failed))
if failed > 0 then
    os.exit(1)
end
