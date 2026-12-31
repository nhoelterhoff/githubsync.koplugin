--[[--
Headless KOReader E2E test driver for githubsync.koplugin.

Installed into $KO_HOME/patches/2-e2e-driver.lua by run_koreader_e2e.sh.
Runs inside real KOReader (LuaJIT + real UIManager / FileManager / Dispatcher /
NetworkMgr / LuaSocket) under Xvfb against the local mock GitHub server.
]]

local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local FileManager = require("apps/filemanager/filemanager")
local NetworkMgr = require("ui/network/manager")
local ReaderUI = require("apps/reader/readerui")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local RESULT_FILE = os.getenv("E2E_RESULT_FILE")
local SCREENSHOT_DIR = os.getenv("E2E_SCREENSHOT_DIR")
local DOWNLOAD_DIR = os.getenv("E2E_DOWNLOAD_DIR")

-- KOReader's statistics plugin cannot open the fake statistics.sqlite3 from step 5.
G_reader_settings:saveSetting("plugins_disabled", { statistics = true }) -- luacheck: globals G_reader_settings

local results = {}
local failed = 0

local function record(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false, -- pragma: allowlist secret
        detail = detail or "",
    }
    if ok then
        logger.info("E2E PASS:", name, detail or "")
    else
        failed = failed + 1
        logger.err("E2E FAIL:", name, detail or "")
    end
end

local function write_results()
    if not RESULT_FILE or RESULT_FILE == "" then
        return
    end
    local f = io.open(RESULT_FILE, "wb")
    if not f then
        return
    end
    for i = 1, #results do
        local r = results[i]
        local status = r.ok and "PASS" or "FAIL"
        local detail = tostring(r.detail or ""):gsub("[\r\n]+", " ")
        f:write(string.format("%s\t%s\t%s\n", status, r.name, detail))
    end
    f:close()
end

local function file_exists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false -- pragma: allowlist secret
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local size = f:seek("end")
    f:close()
    return size
end

local function write_file(path, content)
    local f, err = io.open(path, "wb")
    if not f then
        return nil, err
    end
    f:write(content)
    f:close()
    return true
end

local function capture_screenshot(name)
    if not SCREENSHOT_DIR or SCREENSHOT_DIR == "" then
        return
    end
    local path = SCREENSHOT_DIR .. "/" .. name
    pcall(UIManager.forceRePaint, UIManager)
    local ok, err = pcall(function()
        Device.screen:shot(path)
    end)
    if ok then
        logger.info("E2E screenshot saved:", path)
    else
        logger.warn("E2E screenshot failed:", err)
    end
end

-- Spy on UIManager:show while still invoking the real implementation so all
-- KOReader widgets render normally on the Xvfb framebuffer.
local shown_widgets = {}
local orig_show = UIManager.show
UIManager.show = function(mgr, widget, ...)
    if widget then
        shown_widgets[#shown_widgets + 1] = {
            widget = widget,
            text = type(widget.text) == "string" and widget.text or "",
        }
    end
    return orig_show(mgr, widget, ...)
end

local function close_modals(fm)
    local stack = UIManager._window_stack
    if type(stack) == "table" then
        for i = #stack, 1, -1 do
            local entry = stack[i]
            if entry and entry.widget and entry.widget ~= fm then
                pcall(UIManager.close, UIManager, entry.widget)
            end
        end
    end
    shown_widgets = {}
end

local function find_shown_text(pattern)
    for i = #shown_widgets, 1, -1 do
        if shown_widgets[i].text:find(pattern, 1, true) then
            return shown_widgets[i].text
        end
    end
    return nil
end

-- Longer than the plugin's delay before it pushes notes.
local PUSH_WAIT = 6.5
local orig_is_connected

local function save_highlight(reader, text)
    local pos = reader.document:getXPointer()
    reader.highlight.selected_text = { text = text, pos0 = pos, pos1 = pos }
    reader.highlight:saveHighlight()
    reader.highlight:clear()
end

--- Type a note for the first annotation and press the dialog's Save button.
local function edit_note(reader, text)
    shown_widgets = {}
    reader.bookmark:setBookmarkNote(1, nil, nil, function() end)
    for i = 1, #shown_widgets do
        local dialog = shown_widgets[i].widget
        if dialog.setInputText and dialog.buttons then
            dialog:setInputText(text)
            for _, button in ipairs(dialog.buttons[1]) do
                if button.is_enter_default then
                    button.callback()
                    return
                end
            end
        end
    end
    error("note dialog not found")
end

local function run_e2e()
    local fm = FileManager.instance
    if not fm then
        record("plugin_loaded", false, "FileManager.instance is nil") -- pragma: allowlist secret
        write_results()
        UIManager:quit(1)
        return
    end
    local plugin = fm.githubsync
    if not plugin then
        record("plugin_loaded", false, "FileManager.instance.githubsync is nil") -- pragma: allowlist secret
        write_results()
        UIManager:quit(1)
        return
    end

    local small_path = DOWNLOAD_DIR .. "/hello-world.epub"
    local large_path = DOWNLOAD_DIR .. "/large-edition.epub"

    local steps = {
        -- Step 0: Dismiss first-run startup dialogs so FileManager is cleanly on top.
        function()
            close_modals(fm)
        end,

        -- Step 1: Verify plugin config, menu registration, and Dispatcher registration.
        function()
            local cfg, cerr = plugin:loadConfig()
            if not cfg then
                record("plugin_loaded", false, "loadConfig failed: " .. tostring(cerr)) -- pragma: allowlist secret
            else
                local api_ok = type(cfg.api_base) == "string" and cfg.api_base:find("^http://127%.0%.0%.1:") ~= nil
                record("plugin_loaded", api_ok, "api_base=" .. tostring(cfg.api_base))
            end

            local menu_items = {}
            plugin:addToMainMenu(menu_items)
            local root = menu_items.githubsync
            local sub_items = root
                and (root.sub_item_table or (root.sub_item_table_func and root.sub_item_table_func()))
            local menu_ok = type(root) == "table"
                and root.sorting_hint == "tools"
                and type(sub_items) == "table"
                and #sub_items == 4
            local has_sync, has_update, has_settings = false, false, false -- pragma: allowlist secret
            local has_test_conn = false -- pragma: allowlist secret
            if type(sub_items) == "table" then
                for i = 1, #sub_items do
                    local item = sub_items[i]
                    local label = item.text or (item.text_func and item.text_func()) or ""
                    if label == "Sync now" then
                        has_sync = true
                    elseif label:find("Check for plugin update", 1, true) then
                        has_update = true
                    elseif label == "Settings" and type(item.sub_item_table) == "table" then
                        has_settings = true
                        for j = 1, #item.sub_item_table do
                            local sub = item.sub_item_table[j]
                            if sub.text == "Diagnostics" and type(sub.sub_item_table) == "table" then
                                for k = 1, #sub.sub_item_table do
                                    if sub.sub_item_table[k].text == "Test connection" then
                                        has_test_conn = true
                                    end
                                end
                            end
                        end
                    end
                end
            end
            record(
                "menu_registered",
                menu_ok and has_sync and has_update and has_settings and has_test_conn,
                string.format("items=%d", type(sub_items) == "table" and #sub_items or 0)
            )

            local disp_title = Dispatcher:menuTextFunc({ githubsync_sync_now = true })
            local disp_ok = type(disp_title) == "string" and disp_title:find("GitHub Sync: Sync now", 1, true) ~= nil
            record("dispatcher_registered", disp_ok, "title=" .. tostring(disp_title))
        end,

        -- Step 2: Run Test connection against the local mock server.
        function()
            close_modals(fm)
            plugin:onTestConnection()
            local conn_text = find_shown_text("Connected to e2e-owner/e2e-library")
            record("test_connection", conn_text ~= nil, conn_text or "missing Connected dialog")
            close_modals(fm)
        end,

        -- Step 3: Run Sync now via real Dispatcher:execute (interactive flow + >256KB EPUB).
        function()
            local SyncEngine = require("sync_engine")
            shown_widgets = {}
            Dispatcher:execute({ githubsync_sync_now = true })
            local popup_text = find_shown_text("GitHub Sync finished.")
            local state = SyncEngine:new{ state_path = plugin.state_path }:load_state()
            capture_screenshot("01_sync_result.png")
            close_modals(fm)

            local small_size = file_size(small_path)
            local large_size = file_size(large_path)
            local dl_ok = popup_text == nil
                and state.last_result ~= nil
                and state.last_result:find("Downloaded 2", 1, true) ~= nil
                and small_size ~= nil and small_size > 0
                and large_size ~= nil and large_size > 256 * 1024
            record(
                "sync_now_first",
                dl_ok,
                string.format("small=%s large=%s popup=%s state=%s",
                    tostring(small_size), tostring(large_size), tostring(popup_text), tostring(state.last_result))
            )

            -- Explicitly exercise real hash.lua on the >256KB EPUB inside KOReader's LuaJIT.
            local Hash = require("hash")
            local h_ok, h_val = pcall(Hash.file, large_path)
            local hash_ok = h_ok and type(h_val) == "string" and #h_val == 64
            record("luajit_hash_large_epub", hash_ok, tostring(h_val))
        end,

        -- Step 4: Run Sync now a second time to verify idempotency (0 downloaded, quiet finish).
        function()
            local SyncEngine = require("sync_engine")
            shown_widgets = {}
            plugin:onSyncNow()
            local popup_text = find_shown_text("GitHub Sync finished.")
            local state = SyncEngine:new{ state_path = plugin.state_path }:load_state()
            close_modals(fm)
            record(
                "sync_now_idempotent",
                popup_text == nil
                    and state.last_result ~= nil
                    and state.last_result:find("Downloaded 0", 1, true) ~= nil,
                tostring(state.last_result or "missing state")
            )
        end,

        -- The streak from KOReader's statistics and from the phone: the mock has commits from one and two days ago,
        -- and a statistics file from Pagefold with 100 seconds on a day in 2099.
        function()
            local path = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
            os.remove(path)
            local conn = require("lua-ljsqlite3/init").open(path)
            conn:exec("CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, "
                .. "duration integer, total_pages integer);")
            for _, ago in ipairs({ 3, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15 }) do
                conn:exec(string.format("INSERT INTO page_stat_data VALUES (1, 1, %d, 90, 10);",
                    os.time() - ago * 86400))
            end
            conn:exec(string.format("INSERT INTO page_stat_data VALUES (1, 1, %d, 20, 10);", os.time()))
            conn:close()
            shown_widgets = {}
            Dispatcher:execute({ githubsync_streak = true })
            local shown = shown_widgets[#shown_widgets]
            local stats = shown and shown.widget.stats or {}
            local known = require("reading_streak").phone_data(plugin:loadConfig(),
                DataStorage:getSettingsDir() .. "/githubsync_streak.json") or { phones = {} }
            local _, month = next(known.phones)
            local phone_seconds = select(2, next(month and month.seconds or {}))
            capture_screenshot("06_reading_streak.png")
            record("reading_streak", stats.streak == 5 and stats.longest == 8
                and stats.minutes == 5 and phone_seconds == 100 and stats.today == false
                and shown.widget.note == nil,
                string.format("streak=%s longest=%s min=%s phone=%s note=%s", tostring(stats.streak),
                    tostring(stats.longest), tostring(stats.minutes), tostring(phone_seconds),
                    tostring(shown and shown.widget.note)))
            close_modals(fm)
            os.remove(path)
        end,

        -- Step 5: Exercise highlights backup, archive-on-read (PUT + DELETE), and stats upload.
        function()
            local sdr_dir = DOWNLOAD_DIR .. "/hello-world.sdr"
            local lfs = require("libs/libkoreader-lfs")
            lfs.mkdir(sdr_dir)
            local meta_lua = [[return {
    ["annotations"] = {
        [1] = {
            ["chapter"] = "Chapter 1",
            ["datetime"] = "2026-12-25 12:00:00",
            ["drawer"] = "lighten",
            ["pageno"] = 1,
            ["text"] = "E2E verified highlight text.",
        },
    },
    ["doc_props"] = {
        ["authors"] = "E2E Author",
        ["title"] = "Hello World",
    },
    ["percent_finished"] = 1,
    ["summary"] = {
        ["status"] = "complete",
    },
}
]]
            write_file(sdr_dir .. "/metadata.epub.lua", meta_lua)
            write_file(DataStorage:getSettingsDir() .. "/statistics.sqlite3", "SQLite format 3\0e2e-stats-payload")

            local SyncEngine = require("sync_engine")
            shown_widgets = {}
            plugin:onSyncNow()
            local popup_text = find_shown_text("GitHub Sync finished.")
            local state = SyncEngine:new{ state_path = plugin.state_path }:load_state()
            local summary = state.last_result or ""
            capture_screenshot("02_archive_and_stats.png")
            close_modals(fm)

            local arch_ok = popup_text == nil
                and summary:find("archived 1", 1, true) ~= nil
                and summary:find("highlights backed up 1", 1, true) ~= nil
                and summary:find("note files pushed 1", 1, true) ~= nil
                and summary:find("stats backed up yes", 1, true) ~= nil
                and not file_exists(small_path)
                and file_exists(large_path)
            record("archive_highlights_stats", arch_ok, summary ~= "" and summary or "archive/stats mismatch")
        end,

        -- Step 6: Run Check for plugin update against mock /releases/latest.
        function()
            plugin:onCheckForUpdate()
            local upd_ok = plugin.update_applied ~= nil
                and plugin.update_applied.ok == true
                and plugin.update_applied.updated == true
            capture_screenshot("03_plugin_update.png")
            close_modals(fm)

            local cfg_preserved = file_exists(DataStorage:getSettingsDir() .. "/githubsync_config.lua")
            record(
                "check_for_plugin_update",
                upd_ok and cfg_preserved,
                string.format(
                    "updated=%s version=%s config_preserved=%s",
                    tostring(upd_ok),
                    tostring(plugin.update_applied and plugin.update_applied.version),
                    tostring(cfg_preserved)
                )
            )
        end,

        -- Step 7: Second Check for plugin update should report already up to date.
        function()
            plugin.update_applied = nil
            plugin:onCheckForUpdate()
            local up_to_date_text = find_shown_text("up to date")
            close_modals(fm)
            record(
                "check_for_plugin_update_idempotent",
                up_to_date_text ~= nil,
                up_to_date_text or "expected up to date"
            )
        end,

        -- Step 8: Open a real book in the Reader.
        function()
            ReaderUI:showReader(large_path)
            return 3
        end,

        -- Step 9: Save a highlight through KOReader's own code, which sends AnnotationsModified.
        function()
            local reader = ReaderUI.instance
            local loaded = reader ~= nil and reader.githubsync ~= nil
            record("reader_plugin_loaded", loaded, loaded and reader.document.file or "no reader or plugin")
            if not loaded then
                error("reader did not open")
            end
            close_modals(reader)
            save_highlight(reader, "E2E auto-synced highlight.")
            return PUSH_WAIT
        end,

        -- Step 10: Edit the note twice. The second edit keeps the annotation type, so KOReader sends no event.
        function()
            edit_note(ReaderUI.instance, "E2E first note.")
            return PUSH_WAIT
        end,
        function()
            edit_note(ReaderUI.instance, "E2E edited note.")
            capture_screenshot("04_reader_edited_note.png")
            return PUSH_WAIT
        end,

        -- Step 11: Offline edits stay silent and are pushed on reconnect.
        function()
            orig_is_connected = NetworkMgr.isConnected
            NetworkMgr.isConnected = function() return false end -- pragma: allowlist secret
            shown_widgets = {}
            save_highlight(ReaderUI.instance, "E2E offline highlight.")
            return PUSH_WAIT
        end,
        function()
            record("offline_is_silent", #shown_widgets == 0, "widgets shown: " .. #shown_widgets)
            NetworkMgr.isConnected = orig_is_connected
            UIManager:broadcastEvent(Event:new("NetworkConnected"))
            return 3
        end,

        -- Step 12: Close the book right after a highlight, before the delay has passed.
        function()
            local reader = ReaderUI.instance
            save_highlight(reader, "E2E highlight before closing.")
            reader:onClose()
            reader:showFileManager(large_path)
            return PUSH_WAIT
        end,

        -- Step 13: Everything is on GitHub, so Sync now compares blob SHAs and uploads no note.
        function()
            local SyncEngine = require("sync_engine")
            close_modals(FileManager.instance)
            shown_widgets = {}
            local gs = FileManager.instance.githubsync
            gs:onSyncNow()
            local popup_text = find_shown_text("GitHub Sync finished.")
            local state = SyncEngine:new{ state_path = gs.state_path }:load_state()
            local summary = state.last_result or ""
            capture_screenshot("05_notes_in_sync.png")
            close_modals(FileManager.instance)
            record(
                "notes_in_sync",
                popup_text == nil and summary:find("note files pushed 0", 1, true) ~= nil,
                summary ~= "" and summary or "missing sync state"
            )
        end,
    }

    local idx = 1
    local function next_step()
        if idx > #steps then
            write_results()
            UIManager:quit(failed == 0 and 0 or 1)
            return
        end
        local step = steps[idx]
        idx = idx + 1
        -- A step returns the seconds to wait for scheduled work before the next one.
        local ok, err = pcall(step)
        if not ok then
            record(
                "unhandled_exception_step_" .. tostring(idx - 1),
                false, -- pragma: allowlist secret
                tostring(err)
            )
            write_results()
            UIManager:quit(1)
            return
        end
        UIManager:scheduleIn(tonumber(err) or 0, next_step)
    end

    UIManager:nextTick(next_step)
end

UIManager:scheduleIn(0.5, run_e2e)
