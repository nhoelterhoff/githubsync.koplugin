--[[--
GitHub Sync plugin for KOReader.

Syncs EPUBs and reading metadata with a GitHub repository the user owns.
Automatic sync never prompts for Wi-Fi; it waits until the device is online.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local InputDialog = require("ui/widget/inputdialog")
local PathChooser = require("ui/widget/pathchooser")
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local logger = require("logger")
local _ = require("gettext")
local ffiUtil = require("ffi/util")
local T = ffiUtil.template

-- Plugin directory is on package.path while this file is loading.
local Auth = require("auth")
local Compat = require("compat")
local Config = require("config")
local GitHubAPI = require("github_api")
local LibrarySetup = require("library_setup")
local ReadingProgress = require("reading_progress")
local Streak = require("reading_streak")
local ProgressDialog = require("progress_dialog")
local SyncEngine = require("sync_engine")
local Updater = require("updater")
local Fs = require("fsutil")

local GitHubSync = WidgetContainer:extend{
    name = "githubsync",
    is_doc_only = false,
}

local MAX_ERRORS_SHOWN = 6
local MENU_KEY = "githubsync"

-- Edits come in bursts, and uploads block the UI: wait until the reader pauses.
local NOTES_PUSH_DELAY = 5
local NOTES_PUSH_TIMEOUT = 10
local NOTES_PUSH_MAXTIME = 20

-- Shared by the File Browser and Reader instances of the plugin, so notes taken
-- offline can still be pushed after the book is closed.
local pending_notes = {}
-- Set after GitHub refused a write, until a sync succeeds.
local notes_write_denied = false -- pragma: allowlist secret

local function pin_in_order_table(mod_name, key)
    local ok, order = pcall(require, mod_name)
    if not ok or type(order) ~= "table" or type(order.tools) ~= "table" then
        return false -- pragma: allowlist secret
    end
    for i = 1, #order.tools do
        if order.tools[i] == key then
            if i ~= 1 then
                table.remove(order.tools, i)
                table.insert(order.tools, 1, key)
            end
            return true
        end
    end
    table.insert(order.tools, 1, key)
    return true
end

function GitHubSync.pinToToolsMenu()
    pin_in_order_table("ui/elements/filemanager_menu_order", MENU_KEY)
    pin_in_order_table("ui/elements/reader_menu_order", MENU_KEY)
end

local function safe_call(fn, ...)
    local ok, a, b, c = pcall(fn, ...)
    if not ok then
        logger.err("GitHub Sync:", a)
        return nil, a
    end
    return a, b, c
end

function GitHubSync:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or type(Dispatcher) ~= "table" or type(Dispatcher.registerAction) ~= "function" then
        return
    end
    Dispatcher:registerAction("githubsync_sync_now", {
        category = "none",
        event = "GitHubSyncNow",
        title = _("GitHub Sync: Sync now"),
        general = true,
    })
    Dispatcher:registerAction("githubsync_streak", {
        category = "none",
        event = "GitHubSyncStreak",
        title = _("GitHub Sync: Reading streak"),
        general = true,
    })
end

function GitHubSync:init()
    self.settings_file = Fs.join(DataStorage:getSettingsDir(), "githubsync.lua")
    self.state_path = Fs.join(DataStorage:getSettingsDir(), "githubsync_state.json")
    self.settings = LuaSettings:open(self.settings_file)
    self.ui.menu:registerToMainMenu(self)
    self.pinToToolsMenu()
    self:onDispatcherRegisterActions()
    self.syncing = false
    self.updating = false
    self.update_applied = nil
    self._progress_dialog = nil
    self._auth_session = nil
    self._auth_cancelled = false
    self._auth_poll_cb = nil
    self._auth_dialog = nil
    self._qr_dialog = nil
end

function GitHubSync:pluginDir()
    return self.path or self.plugin_dir
end

function GitHubSync:makeAuth(cfg)
    local client_id = cfg and cfg.github_app_client_id
    if not client_id or client_id == "" then
        client_id = Auth.DEFAULT_GITHUB_APP_CLIENT_ID
    end
    return Auth:new({
        plugin_dir = self:pluginDir(),
        client_id = client_id,
        tls_verify = cfg and cfg.tls_verify,
    })
end

function GitHubSync:getOverrides()
    return {
        owner = self.settings:readSetting("owner"),
        repo = self.settings:readSetting("repo"),
        branch = self.settings:readSetting("branch"),
        auto_sync = self.settings:readSetting("auto_sync"),
        auto_update = self.settings:readSetting("auto_update"),
        mirror_delete = self.settings:readSetting("mirror_delete"),
        archive_on_read = self.settings:readSetting("archive_on_read"),
        sync_highlights = self.settings:readSetting("sync_highlights"),
        sync_notes = self.settings:readSetting("sync_notes"),
        auto_sync_notes = self.settings:readSetting("auto_sync_notes"),
        sync_progress = self.settings:readSetting("sync_progress"),
        sync_stats = self.settings:readSetting("sync_stats"),
        download_dir = self.settings:readSetting("download_dir"),
    }
end

function GitHubSync:saveOverride(key, value)
    if value == nil then
        self.settings:delSetting(key)
    else
        self.settings:saveSetting(key, value)
    end
    self.settings:flush()
end

function GitHubSync:loadConfig()
    local cfg, err = Config.load({
        plugin_dir = self:pluginDir(),
        settings_dir = DataStorage:getSettingsDir(),
        overrides = self:getOverrides(),
    })
    if not cfg then
        return nil, err
    end
    self.config = cfg
    return cfg
end

function GitHubSync:currentDocPath()
    if self.ui and self.ui.document and self.ui.document.file then
        return self.ui.document.file
    end
    return nil
end

--- Metadata of the open book. Its sidecar is only written now and then.
function GitHubSync:currentDocMeta()
    local annotation = self.ui and self.ui.annotation
    local doc_settings = self.ui and self.ui.doc_settings
    if not annotation or type(annotation.annotations) ~= "table" or not doc_settings then
        return nil
    end
    if annotation.updatePageNumbers then
        pcall(annotation.updatePageNumbers, annotation)
    end
    local meta = {}
    for k, v in pairs(doc_settings.data or {}) do
        meta[k] = v
    end
    meta.annotations = annotation.annotations
    return meta
end

function GitHubSync:makeEngine()
    local cfg, err = self:loadConfig()
    if not cfg then
        return nil, err
    end
    local auth
    if cfg._auth_mode == "device_flow" then
        auth = self:makeAuth(cfg)
    end
    local extra = {}
    local current = self:currentDocPath()
    local live_meta = {}
    if current then
        extra[1] = current
        live_meta[current] = self:currentDocMeta()
    end
    local notes_docs = {}
    for path in pairs(pending_notes) do
        notes_docs[#notes_docs + 1] = path
    end
    table.sort(notes_docs)
    return SyncEngine:new{
        config = cfg,
        auth = auth,
        state_path = self.state_path,
        settings_dir = DataStorage:getSettingsDir(),
        extra_docs = extra,
        notes_docs = notes_docs,
        live_meta = live_meta,
    }
end

function GitHubSync:isOnlineSilent()
    local ok, online = pcall(function()
        return NetworkMgr:isOnline()
    end)
    return ok and online and true or false
end

--- Like isOnlineSilent, but skips the blocking DNS lookup while Wi-Fi is off.
function GitHubSync:isConnectedSilent()
    local ok, connected = pcall(function()
        return NetworkMgr:isConnected()
    end)
    return ok and connected and self:isOnlineSilent() or false -- pragma: allowlist secret
end

function GitHubSync:intervalElapsed()
    local cfg = self.config or select(1, self:loadConfig())
    local min_interval = (cfg and cfg.min_sync_interval_sec) or 1800
    local engine = SyncEngine:new{ state_path = self.state_path }
    local state = engine:load_state()
    if not state.last_sync then
        return true
    end
    return (os.time() - state.last_sync) >= min_interval
end

function GitHubSync:showToast(text)
    UIManager:show(Notification:new{
        text = text,
        timeout = 4,
    })
end

function GitHubSync:showInfo(text)
    UIManager:show(InfoMessage:new{ text = text })
end

--- Paint now: synchronous network calls would otherwise block the UI loop.
function GitHubSync:forceRePaint()
    pcall(UIManager.forceRePaint, UIManager)
end

function GitHubSync:closeProgress()
    if self._progress_dialog then
        pcall(self._progress_dialog.close, self._progress_dialog)
        self._progress_dialog = nil
    end
end

function GitHubSync:showProgress(fraction, text, title)
    if not self._progress_dialog then
        self._progress_dialog = ProgressDialog:new{
            title = title or _("GitHub Sync"),
            text = text or "",
            fraction = fraction or 0,
            ui_manager = UIManager,
        }
        self._progress_dialog:show()
        return
    end
    self._progress_dialog:update(fraction, text)
end

--- Run fn(on_progress, dialog) and always close the progress dialog, even if fn throws.
-- on_progress is nil unless visible is set. Returns the same values as pcall.
function GitHubSync:runWithProgress(visible, progress_opts, fn)
    local on_progress
    local dialog
    if visible then
        local title = progress_opts.title or _("GitHub Sync")
        self:showProgress(progress_opts.initial_fraction or 0, progress_opts.initial_text or "", title)
        dialog = self._progress_dialog
        local formatter = progress_opts.formatter
        on_progress = function(info)
            local fraction, text = formatter(info)
            if fraction ~= nil or text ~= nil then
                self:showProgress(fraction, text, title)
            end
        end
    end
    local ok, a, b = pcall(fn, on_progress, dialog)
    self:closeProgress()
    return ok, a, b
end

--- Show a final result. Taps made while the UI was blocked must not dismiss it.
function GitHubSync:showResult(text)
    UIManager:show(InfoMessage:new{ text = text, flush_events_on_show = true })
    self:forceRePaint()
end

function GitHubSync.formatSyncProgress(info)
    if type(info) ~= "table" then
        return nil, nil
    end
    local total = math.max(tonumber(info.total) or 1, 1)
    local current = math.min(math.max(tonumber(info.current) or 0, 0), total)
    if info.stage == "library" then
        return 0.05 + 0.10 * (current / total), T(_("Filling your library… (%1/%2)"), current, total)
    elseif info.stage == "listing" then
        return 0.15, _("Listing books…")
    elseif info.stage == "downloading" then
        local fraction = 0.20 + 0.45 * (current / total)
        return fraction, T(_("Syncing… (%1/%2)"), current, total)
    elseif info.stage == "notes" then
        return 0.68, _("Syncing notes…")
    elseif info.stage == "highlights" then
        return 0.72, _("Backing up highlights…")
    elseif info.stage == "archiving" then
        local fraction = 0.75 + 0.10 * (current / total)
        return fraction, T(_("Archiving books… (%1/%2)"), current, total)
    elseif info.stage == "deleting" then
        local fraction = 0.85 + 0.05 * (current / total)
        return fraction, T(_("Removing local books… (%1/%2)"), current, total)
    elseif info.stage == "stats" then
        return 0.94, _("Backing up reading stats…")
    elseif info.stage == "done" then
        return 1.0, _("Sync complete")
    end
    return nil, nil
end

local function format_update_target(from_ver, to_ver)
    local from_label = Updater.format_version(from_ver)
    local to_label = Updater.format_version(to_ver)
    if from_label and to_label and from_label ~= to_label then
        return T(_("Updating %1 → %2…"), from_label, to_label)
    elseif to_label then
        return T(_("Updating to %1…"), to_label)
    end
    return _("Updating…")
end

function GitHubSync.formatUpdateProgress(info)
    if type(info) ~= "table" then
        return nil, nil
    end
    if info.stage == "checking" then
        return 0.10, _("Checking for updates…")
    elseif info.stage == "resolved" then
        return 0.25, format_update_target(info.from_version, info.to_version)
    elseif info.stage == "downloading" then
        local total = math.max(tonumber(info.total) or 1, 1)
        local current = math.min(math.max(tonumber(info.current) or 0, 0), total)
        local fraction = 0.30 + 0.55 * (current / total)
        local base = format_update_target(info.from_version, info.to_version)
        return fraction, T(_("%1 (%2/%3)"), base, current, total)
    elseif info.stage == "applying" then
        return 0.95, _("Installing update…")
    elseif info.stage == "done" then
        local to_label = Updater.format_version(info.to_version)
        if to_label then
            return 1.0, T(_("Updated to %1"), to_label)
        end
        return 1.0, _("Update complete")
    end
    return nil, nil
end

function GitHubSync.formatSyncResult(result, download_dir)
    local errors = result.errors or {}
    local lines = {
        #errors > 0 and _("GitHub Sync finished with errors.") or _("GitHub Sync finished."),
        "",
        T(_("Downloaded: %1"), result.downloaded or 0),
    }
    if (result.skipped or 0) > 0 then
        lines[#lines + 1] = T(_("Unchanged: %1"), result.skipped)
    end
    lines[#lines + 1] = T(_("Archived: %1"), result.archived or 0)
    lines[#lines + 1] = T(_("Deleted: %1"), result.deleted or 0)
    lines[#lines + 1] = T(_("Note files pushed: %1"), result.notes_pushed or 0)
    lines[#lines + 1] = T(_("Highlights backed up: %1"), result.highlights_backed_up or 0)
    lines[#lines + 1] = T(_("Reading stats backed up: %1"), result.stats_backed_up and _("yes") or _("no"))
    lines[#lines + 1] = T(_("Download folder: %1"), download_dir or "")
    if #errors > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = T(_("Errors (%1):"), #errors)
        for i = 1, math.min(#errors, MAX_ERRORS_SHOWN) do
            lines[#lines + 1] = (tostring(errors[i]):gsub("%s*\n%s*", " "))
        end
        if #errors > MAX_ERRORS_SHOWN then
            lines[#lines + 1] = T(_("…and %1 more"), #errors - MAX_ERRORS_SHOWN)
        end
    end
    return table.concat(lines, "\n")
end

--- Reload the File Browser listing if it is open, so synced books show up.
function GitHubSync:refreshFileBrowser()
    local FileManager = Compat.try_require("apps/filemanager/filemanager")
    local instance = type(FileManager) == "table" and FileManager.instance
    if not instance then
        return
    end
    local ok, err = true, nil
    if instance.onRefresh then
        ok, err = pcall(instance.onRefresh, instance)
    elseif instance.file_chooser and instance.file_chooser.refreshPath then
        ok, err = pcall(instance.file_chooser.refreshPath, instance.file_chooser)
    end
    if not ok then
        logger.warn("GitHub Sync: could not refresh the File Browser:", err)
    end
end

--- Finish a library that was just created, or one that was empty when it was selected.
-- Only a missing first commit stops the sync. Other files that fail are tried again next time.
function GitHubSync:fillNewLibrary(engine, on_progress)
    local cfg = engine.config
    local pending = self.settings and self.settings:readSetting("new_library")
    if type(pending) ~= "table" or pending.repo ~= cfg.owner .. "/" .. cfg.repo then
        return true
    end
    pending.files = type(pending.files) == "table" and pending.files or {}
    local api = engine:ensure_api()
    local opts = {
        on_progress = on_progress,
        tmp_path = Fs.join(DataStorage:getSettingsDir(), "githubsync_library.tmp"),
        sleep = ffiUtil.sleep,
        save = function(value) self:saveOverride("new_library", value) end,
    }
    local ok, err, code = LibrarySetup.start(api, pending, opts)
    if not ok then
        if code == 403 then
            err = SyncEngine.format_write_error(cfg, err, code)
        end
        return nil, SyncEngine.format_repo_error(cfg, err)
    end
    ok, err = LibrarySetup.add_files(api, pending, opts)
    if ok then
        self:saveOverride("new_library", nil)
    else
        logger.warn("GitHub Sync: could not add all files:", err)
        if on_progress then
            self:showToast(_("Your library is not complete yet. The next sync continues."))
        end
    end
    return true
end

function GitHubSync:runSync(opts)
    opts = opts or {}
    if self.syncing then
        if opts.manual then
            self:showToast(_("GitHub Sync is already running"))
        end
        return
    end

    local engine, err = self:makeEngine()
    if not engine then
        if opts.manual then
            self:showInfo(T(_("GitHub Sync could not load configuration:\n%1"), tostring(err)))
        else
            logger.warn("GitHub Sync: config error", err)
        end
        return
    end

    local configured, cerr = Config.is_configured(engine.config)
    if not configured then
        if opts.manual then
            local msg = _(
                "GitHub Sync is not configured yet.\n\n%1\n\n"
                .. "Use Tools → GitHub Sync → Create a new library or Connect my library, "
                .. "or copy config.example.lua to settings/githubsync_config.lua."
            )
            self:showInfo(T(msg, tostring(cerr)))
        else
            logger.info("GitHub Sync: skipping auto sync,", cerr)
        end
        return
    end

    if opts.manual then safe_call(self.syncProgress, self, true) end
    self.syncing = true
    local sync_progress = {
        title = _("GitHub Sync"),
        initial_fraction = 0.05,
        initial_text = _("Checking connection…"),
        formatter = self.formatSyncProgress,
    }
    local ok, result, sync_err = self:runWithProgress(opts.manual, sync_progress, function(on_progress, dialog)
        local ready, ready_err = self:fillNewLibrary(engine, on_progress)
        if not ready then
            return nil, ready_err
        end
        local res, serr = engine:sync({ manual = opts.manual, reason = opts.reason, on_progress = on_progress })
        if dialog and res and (res.ok or #res.errors > 0) then
            dialog:update(1.0, _("Sync complete"))
        end
        return res, serr
    end)
    self.syncing = false
    if not ok then
        result, sync_err = nil, result
    end

    if result and result.notes_synced then
        pending_notes = {}
        notes_write_denied = false -- pragma: allowlist secret
    end

    -- Aborted runs (listing failure, bad download folder) carry no per-file errors.
    if not result or (not result.ok and #result.errors == 0) then
        local message = tostring(sync_err or (result and result.last_error) or "unknown error")
        logger.err("GitHub Sync failed:", message)
        if opts.manual then
            self:showResult(T(_("GitHub Sync failed:\n%1"), message))
        end
        return result
    end

    if opts.manual or result.downloaded + result.archived + result.deleted > 0 then
        self:refreshFileBrowser()
    end
    if not result.ok then
        logger.warn("GitHub Sync finished with errors:", result.last_error)
        if opts.manual then
            self:showResult(self.formatSyncResult(result, engine.config.download_dir))
        end
        return result
    end

    logger.info("GitHub Sync:", result.summary)
    if engine.config.auto_update then
        safe_call(self.checkForPluginUpdate, self, { manual = false })
    end
    return result
end

function GitHubSync:makeUpdater()
    local cfg, err = self:loadConfig()
    if not cfg then
        return nil, err
    end
    return Updater:new{
        config = cfg,
        plugin_dir = self:pluginDir(),
        state_path = self.state_path,
    }
end

function GitHubSync:promptRestart(update)
    local to = Updater.format_version(update and update.version)
    local from = Updater.format_version(update and update.from_version)
    local text
    if from and to and from ~= to then
        text = T(_("GitHub Sync updated: %1 → %2.\n\nRestart KOReader now to apply the update?"), from, to)
    elseif to then
        text = T(_("GitHub Sync was updated to %1.\n\nRestart KOReader now to apply the update?"), to)
    else
        text = _("GitHub Sync was updated.\n\nRestart KOReader now to apply the update?")
    end
    if UIManager.askForRestart then
        local ok, err = pcall(function()
            UIManager:askForRestart(text)
        end)
        if ok then
            return
        end
        logger.warn("GitHub Sync: askForRestart failed:", err)
    end
    self:showInfo(text)
end

function GitHubSync:checkForPluginUpdate(opts)
    opts = opts or {}
    if self.updating then
        if opts.manual then
            self:showToast(_("Plugin update check is already running"))
        end
        return
    end
    if self.update_applied then
        if opts.manual then
            self:promptRestart(self.update_applied)
        end
        return
    end

    local updater, err = self:makeUpdater()
    if not updater then
        if opts.manual then
            self:showInfo(T(_("Could not load configuration:\n%1"), tostring(err)))
        else
            logger.warn("GitHub Sync: updater config error", err)
        end
        return
    end

    if not opts.manual and not updater.config.auto_update then
        return
    end

    self.updating = true
    local min_interval = opts.manual and 0 or (updater.config.min_sync_interval_sec or 1800)
    local update_progress = {
        title = _("GitHub Sync"),
        initial_fraction = 0.10,
        initial_text = _("Checking for updates…"),
        formatter = self.formatUpdateProgress,
    }
    local ok, res = self:runWithProgress(opts.manual, update_progress, function(on_progress, dialog)
        local ures = updater:check_and_update({
            force = opts.manual and true or false, -- pragma: allowlist secret
            min_interval = min_interval,
            on_progress = on_progress,
        })
        if dialog and ures and ures.updated then
            local to_label = Updater.format_version(ures.version)
            local done_text = to_label and T(_("Updated to %1"), to_label) or _("Update complete")
            dialog:update(1.0, done_text)
        end
        return ures
    end)
    self.updating = false
    if not ok then
        res = { ok = false, updated = false, error = res } -- pragma: allowlist secret
    end

    if not res then
        return
    end
    if res.updated then
        self.update_applied = res
        logger.info("GitHub Sync: updated plugin to", res.version or res.sha)
        self:promptRestart(res)
        return res
    end
    if res.skipped then
        if res.up_to_date and opts.manual then
            local label = Updater.format_version(res.version or Updater.read_installed_version(self:pluginDir()))
            if label then
                self:showInfo(T(_("GitHub Sync is up to date (%1)."), label))
            else
                self:showInfo(_("GitHub Sync is up to date."))
            end
        end
        return res
    end
    if not res.ok then
        logger.warn("GitHub Sync: plugin update failed:", res.error)
        if opts.manual then
            self:showInfo(T(_("Plugin update failed:\n%1"), tostring(res.error or "unknown error")))
        end
        return res
    end
    if res.up_to_date and opts.manual then
        local label = Updater.format_version(res.version or Updater.read_installed_version(self:pluginDir()))
        if label then
            self:showInfo(T(_("GitHub Sync is already up to date (%1)."), label))
        else
            self:showInfo(_("GitHub Sync is already up to date."))
        end
    end
    return res
end

function GitHubSync:onCheckForUpdate()
    local function start()
        local ok, err = pcall(self.checkForPluginUpdate, self, { manual = true })
        if not ok then
            logger.err("GitHub Sync update check crashed:", err)
            self:showInfo(T(_("Plugin update failed:\n%1"), tostring(err)))
        end
    end
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(start)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        start()
    end
end

function GitHubSync:maybeAutoSync(reason)
    local ok, err = pcall(function()
        local cfg = self:loadConfig()
        if not cfg or not cfg.auto_sync then
            return
        end
        if not self:isOnlineSilent() then
            logger.dbg("GitHub Sync: offline, skipping", reason)
            return
        end
        if reason ~= "close" and not self:intervalElapsed() then
            logger.dbg("GitHub Sync: debounce, skipping", reason)
            return
        end
        -- Closing a book should still respect the debounce so page-close
        -- storms cannot spam the GitHub API, unless nothing has synced yet.
        if reason == "close" and not self:intervalElapsed() then
            -- Still back up the closed book if highlights changed? Keep it
            -- quiet and wait for the next eligible sync window.
            return
        end
        self:runSync{ manual = false, reason = reason }
    end)
    if not ok then
        logger.err("GitHub Sync auto-sync crashed:", err)
    end
end

--- Push the notes of one book soon. Restarts the wait if a push is already due.
function GitHubSync:queueNotesPush(doc_path)
    if not doc_path then
        return
    end
    local cfg = self:loadConfig()
    if not cfg or not cfg.sync_notes or not cfg.auto_sync_notes then
        return
    end
    pending_notes[doc_path] = true
    self:scheduleNotesPush()
end

function GitHubSync:scheduleNotesPush()
    if not self._notes_push_cb then
        self._notes_push_cb = function()
            local ok, err = pcall(self.pushPendingNotes, self)
            if not ok then
                logger.err("GitHub Sync: pushing notes crashed:", err)
            end
        end
    end
    UIManager:unschedule(self._notes_push_cb)
    UIManager:scheduleIn(NOTES_PUSH_DELAY, self._notes_push_cb)
end

--- True while a dialog, menu, or keyboard covers the open book.
function GitHubSync:isReaderBusy()
    if not self:currentDocPath() or not UIManager.getTopmostVisibleWidget then
        return false -- pragma: allowlist secret
    end
    local top = UIManager:getTopmostVisibleWidget()
    return top ~= nil and top ~= self.ui and top ~= self.ui.dialog
end

--- Upload pending notes without any UI, unless GitHub refuses write access.
-- Anything that cannot be pushed now stays pending for the next edit,
-- connection, or sync.
function GitHubSync:pushPendingNotes()
    if next(pending_notes) == nil or notes_write_denied then
        return
    end
    if self.syncing or self:isReaderBusy() then
        self:scheduleNotesPush()
        return
    end
    local engine, err = self:makeEngine()
    if not engine then
        logger.warn("GitHub Sync: config error", err)
        return
    end
    local cfg = engine.config
    if not cfg.sync_notes or not cfg.auto_sync_notes or not Config.is_configured(cfg) then
        return
    end

    local items, errors = engine:collect_notes(engine.notes_docs)
    items = engine:changed_notes(items)
    if #items > 0 then
        if not self:isConnectedSilent() then
            logger.dbg("GitHub Sync: offline, notes stay pending")
            return
        end
        local api = engine:ensure_api()
        api.timeout, api.maxtime = NOTES_PUSH_TIMEOUT, NOTES_PUSH_MAXTIME
        self.syncing = true
        local ok, pushed, push_errors, denied = pcall(engine.push_notes, engine, items)
        self.syncing = false -- pragma: allowlist secret
        if not ok then
            error(pushed, 0)
        end
        engine:save_state()
        logger.info("GitHub Sync: note files pushed:", pushed)
        for i = 1, #push_errors do
            errors[#errors + 1] = push_errors[i]
        end
        if denied then
            notes_write_denied = true
            self:showInfo(push_errors[#push_errors])
        end
    end
    for i = 1, #errors do
        logger.warn("GitHub Sync: notes not pushed:", errors[i])
    end
    for path in pairs(pending_notes) do
        if not engine.unsynced_notes[path] then
            pending_notes[path] = nil
        end
    end
end

--- Sent by KOReader when a highlight or note is added or removed, or when a
-- highlight is restyled or resized.
function GitHubSync:onAnnotationsModified()
    self:queueNotesPush(self:currentDocPath())
end

local unpack = unpack or table.unpack -- luacheck: ignore 143

-- KOReader sends no event when the text of an existing note or highlight is
-- edited. Both methods take a callback as last argument that runs after saving.
local function after_saving(module, method, on_saved)
    local original = type(module) == "table" and module[method]
    if type(original) ~= "function" then
        return
    end
    module[method] = function(this, ...)
        local count = select("#", ...)
        local args = { ... }
        local callback = args[count]
        if type(callback) == "function" then
            args[count] = function(...)
                on_saved()
                return callback(...)
            end
        end
        return original(this, unpack(args, 1, count))
    end
end

function GitHubSync:progressStore()
    local cfg = self:loadConfig()
    if not cfg or not cfg.sync_progress or not Config.is_configured(cfg) then return end
    local engine = self:makeEngine()
    if engine then
        return ReadingProgress.open(engine, Fs.join(DataStorage:getSettingsDir(), "githubsync_progress.json"))
    end
end

-- Merely opening a book must not promote a stale local position over a newer remote one.
function GitHubSync:captureProgress(store, baseline)
    local rolling = self.ui and self.ui.rolling
    if not rolling or not store then return end
    local sha = store:edition(self:currentDocPath())
    if not sha then return end
    local xp = rolling:getLastProgress()
    local fraction = rolling:getLastPercent()
    local previous = self.progress_location
    if previous and (previous.sha ~= sha or previous.scope ~= store.scope) then return end
    if not baseline and (not previous or previous.xp ~= xp or previous.fraction ~= fraction) then
        store:record(sha, fraction, xp, os.time())
    end
    self.progress_location = {sha = sha, scope = store.scope, xp = xp, fraction = fraction}
    return sha
end

function GitHubSync:saveProgress()
    if self.progress_location then self:captureProgress(self:progressStore()) end
end

function GitHubSync:syncProgress(manual, opening, closing)
    local store = self:progressStore()
    if not store then return end
    local sha
    if not closing then sha = self:captureProgress(store, opening) end
    if not manual and (not store.engine.config.auto_sync or not self:isConnectedSilent()) then return end
    local api = store.engine:ensure_api()
    api.timeout, api.maxtime = NOTES_PUSH_TIMEOUT, NOTES_PUSH_MAXTIME
    local ok, err = store:flush()
    if not ok then
        if manual then self:showInfo(T(_("Progress upload failed: %1"), tostring(err))) end
        return
    end
    if not sha then return end
    local data, failure = store:latest(sha, manual)
    if not data then
        if failure and manual then self:showInfo(T(_("Progress check failed: %1"), tostring(failure))) end
        return
    end
    local doc = self.ui.document
    local action, value = ReadingProgress.target(doc, data)
    local function review(jump)
        -- Re-open the queue so a late response cannot undo another save.
        local fresh = self:progressStore()
        if not fresh or fresh.scope ~= store.scope or self.ui.document ~= doc then return end
        fresh:review(sha, data.timestamp)
        if jump then
            self.ui:handleEvent(require("ui/event"):new(action, value))
            self:captureProgress(fresh, true)
        end
    end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = T(_("Resume from %1 at about %2%?\n%3"), data.source,
            math.floor(data.progress * 100 + 0.5), os.date("%Y-%m-%d %H:%M", data.timestamp)),
        ok_text = _("Resume"),
        cancel_text = _("Keep current position"),
        ok_callback = function() safe_call(review, true) end,
        cancel_callback = function() safe_call(review, false) end,
    })
end

function GitHubSync:onSaveSettings()
    safe_call(self.saveProgress, self)
end

function GitHubSync:onSuspend()
    safe_call(self.saveProgress, self)
end

function GitHubSync:onReaderReady()
    local doc = self.ui.document
    self.progress_location = nil
    if self.ui.rolling then
        UIManager:scheduleIn(0.5, function()
            if doc and self.ui.document == doc then safe_call(self.syncProgress, self, false, true) end
        end)
    end
    local function on_saved()
        safe_call(self.onAnnotationsModified, self)
    end
    after_saving(self.ui.bookmark, "setBookmarkNote", on_saved)
    after_saving(self.ui.bookmark, "setHighlightedText", on_saved)
end

function GitHubSync:onNetworkConnected()
    UIManager:scheduleIn(2, function()
        safe_call(self.syncProgress, self, false)
        safe_call(self.maybeAutoSync, self, "network")
        safe_call(self.pushPendingNotes, self)
    end)
end

function GitHubSync:onResume()
    UIManager:scheduleIn(3, function()
        safe_call(self.syncProgress, self, false)
        safe_call(self.maybeAutoSync, self, "resume")
    end)
end

function GitHubSync:onCloseDocument()
    safe_call(self.saveProgress, self)
    self.progress_location = nil
    -- Catches changes made without an event. Costs no request if there are none.
    self:queueNotesPush(self:currentDocPath())
    UIManager:scheduleIn(1, function()
        safe_call(self.syncProgress, self, false, false, true)
        safe_call(self.maybeAutoSync, self, "close")
    end)
end

function GitHubSync:onSyncNow()
    local function start()
        local ok, err = pcall(self.runSync, self, { manual = true, reason = "manual" })
        if not ok then
            logger.err("GitHub Sync manual sync crashed:", err)
            self:showInfo(T(_("GitHub Sync failed:\n%1"), tostring(err)))
        end
    end
    -- Manual sync may prompt for Wi-Fi; automatic sync never does.
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(start)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        start()
    end
end

function GitHubSync:onGitHubSyncNow()
    self:onSyncNow()
    return true
end

--- Counts this e-reader's days from KOReader's statistics, and the phone's from GitHub when online.
function GitHubSync:onGitHubSyncStreak()
    local settings_dir = DataStorage:getSettingsDir()
    local file = Fs.join(settings_dir, "githubsync_streak.json")
    local read, seconds, notes = {}, {}, {}
    local function add(time)
        for day, n in pairs(time) do seconds[day] = (seconds[day] or 0) + n end
    end

    -- KOReader keeps the last pages in memory for a while.
    local statistics = self.ui and self.ui.statistics
    if statistics and type(statistics.insertDB) == "function" then
        safe_call(statistics.insertDB, statistics)
    end
    local here = safe_call(Streak.read_seconds, Fs.join(settings_dir, "statistics.sqlite3"))
    if here then
        add(here)
    else
        notes[#notes + 1] = _("KOReader's reading statistics could not be read, so this device is missing.")
    end

    local engine = self:makeEngine()
    if engine and Config.is_configured(engine.config) then
        if self:isConnectedSilent() then
            local api = engine:ensure_api()
            api.timeout, api.maxtime = NOTES_PUSH_TIMEOUT, NOTES_PUSH_MAXTIME
            local ok, err = safe_call(Streak.fetch, api, engine.config, file)
            if not ok then logger.warn("GitHub Sync: no news from the phone:", err) end
        end
        local phone = Streak.phone_data(engine.config, file)
        if phone then
            for _, day in ipairs(phone.days) do read[day] = true end
            for _, month in pairs(phone.phones) do add(month.seconds) end
        else
            notes[#notes + 1] = _("Reading on your phone is missing. Open this once with Wi-Fi on.")
        end
    end

    UIManager:show(require("streak_view"):new{
        stats = Streak.summarize(read, seconds, os.date("%Y-%m-%d")),
        note = notes[1] and table.concat(notes, "\n"),
    })
    return true
end

function GitHubSync:onTestConnection()
    local function start()
        local engine, err = self:makeEngine()
        if not engine then
            self:showInfo(T(_("Could not load configuration:\n%1"), tostring(err)))
            return
        end
        local info, terr = engine:test_connection()
        if not info then
            self:showInfo(T(_("Connection failed:\n%1"), tostring(terr)))
            return
        end
        local visibility = info.private and _("private") or _("public")
        self:showInfo(T(
            _("Connected to %1 (%2).\nDefault branch: %3"),
            info.full_name or (engine.config.owner .. "/" .. engine.config.repo),
            visibility,
            info.default_branch or engine.config.branch
        ))
    end
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(start)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        start()
    end
end

function GitHubSync:onLastSyncStatus()
    local engine = SyncEngine:new{ state_path = self.state_path }
    local state = engine:load_state()
    local installed_ver = Updater.read_installed_version(self:pluginDir())
    local text
    if not state.last_sync then
        text = _("GitHub Sync has not run yet.")
    else
        local when = os.date("%Y-%m-%d %H:%M:%S", state.last_sync)
        text = T(_("Last sync: %1\n%2"), when, state.last_result or "")
        if state.last_error then
            text = text .. "\n\n" .. T(_("Error: %1"), state.last_error)
        end
    end
    local cfg = self:loadConfig()
    if cfg then
        if cfg.owner ~= "" and cfg.repo ~= "" then
            text = text .. "\n\n" .. T(_("Repository: %1/%2 (%3)"), cfg.owner, cfg.repo, cfg.branch)
        end
        if cfg._auth_mode == "device_flow" then
            local who = cfg._auth_login and ("@" .. cfg._auth_login) or _("GitHub App")
            text = text .. "\n" .. T(_("Auth: Device Flow (%1)"), who)
        elseif cfg._auth_mode == "pat" then
            text = text .. "\n" .. _("Auth: Personal Access Token")
        end
        text = text .. "\n" .. T(_("Config: %1"), cfg._source or "defaults")
        text = text .. "\n" .. T(_("Download folder: %1"), cfg.download_dir)
    end
    local version_label = Updater.format_version(installed_ver or state.plugin_version)
    if version_label then
        text = text .. "\n" .. T(_("Plugin version: %1"), version_label)
    end
    self:showInfo(text)
end

function GitHubSync:toggleOverride(key, touchmenu_instance)
    local cfg = self:loadConfig()
    local current
    if cfg then
        current = cfg[key]
    else
        current = Config.DEFAULTS[key]
    end
    self:saveOverride(key, not current)
    if touchmenu_instance then
        touchmenu_instance:updateItems()
    end
end

function GitHubSync:chooseDownloadDir(touchmenu_instance)
    local cfg = self:loadConfig()
    local current = (cfg and cfg.download_dir) or Config.default_download_dir()
    UIManager:show(PathChooser:new{
        select_directory = true,
        select_file = false,
        path = current,
        onConfirm = function(path)
            if path and path ~= "" then
                self:saveOverride("download_dir", path)
                if touchmenu_instance then
                    touchmenu_instance:updateItems()
                end
                self:showInfo(T(_("Downloads will be saved to:\n%1"), path))
            end
        end,
    })
end

function GitHubSync:resetDownloadDir(touchmenu_instance)
    self:saveOverride("download_dir", nil)
    if touchmenu_instance then
        touchmenu_instance:updateItems()
    end
    local cfg = self:loadConfig()
    self:showInfo(T(_("Download folder reset to:\n%1"), cfg and cfg.download_dir or ""))
end

function GitHubSync:reloadConfig()
    local cfg, err = self:loadConfig()
    if not cfg then
        self:showInfo(T(_("Could not reload config:\n%1"), tostring(err)))
        return
    end
    local configured, cerr = Config.is_configured(cfg)
    if configured then
        self:showInfo(T(_("Reloaded configuration from:\n%1"), cfg._source or ""))
    else
        local msg = _("Config reloaded from %1, but it is incomplete:\n%2")
        self:showInfo(T(msg, cfg._source or "defaults", tostring(cerr)))
    end
end

function GitHubSync:editDownloadDirFallback(touchmenu_instance)
    local cfg = self:loadConfig()
    local dialog
    dialog = InputDialog:new{
        title = _("Download folder"),
        input = (cfg and cfg.download_dir) or "",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    callback = function()
                        local path = dialog:getInputText()
                        UIManager:close(dialog)
                        if path and path ~= "" then
                            self:saveOverride("download_dir", path)
                            if touchmenu_instance then
                                touchmenu_instance:updateItems()
                            end
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function GitHubSync:closeAuthDialogs()
    if self._qr_dialog then
        pcall(UIManager.close, UIManager, self._qr_dialog)
        self._qr_dialog = nil
    end
    if self._auth_dialog then
        pcall(UIManager.close, UIManager, self._auth_dialog)
        self._auth_dialog = nil
    end
end

function GitHubSync:cancelDeviceFlow(silent)
    self._auth_cancelled = true
    if self._auth_poll_cb then
        pcall(UIManager.unschedule, UIManager, self._auth_poll_cb)
        self._auth_poll_cb = nil
    end
    self._auth_session = nil
    self:closeAuthDialogs()
    if not silent then
        self:showToast(_("GitHub sign-in cancelled"))
    end
end

function GitHubSync:showDeviceFlowQR(url)
    local QRMessage = Compat.try_require("ui/widget/qrmessage")
    if not QRMessage then
        self:showInfo(T(_("Open this URL on your phone or computer:\n%1"), url))
        return
    end
    if self._qr_dialog then
        pcall(UIManager.close, UIManager, self._qr_dialog)
        self._qr_dialog = nil
    end
    local qr_size
    local Device = Compat.try_require("device")
    local screen = type(Device) == "table" and Device.screen
    if screen and screen.getWidth and screen.getHeight then
        qr_size = math.floor(math.min(screen:getWidth(), screen:getHeight()) * 0.6)
    end
    local qr_widget
    qr_widget = QRMessage:new{
        text = url,
        width = qr_size,
        height = qr_size,
        dismiss_callback = function()
            if self._qr_dialog == qr_widget then
                self._qr_dialog = nil
            end
        end,
    }
    self._qr_dialog = qr_widget
    UIManager:show(qr_widget)
end

function GitHubSync:showDeviceFlowDialog(session)
    self:closeAuthDialogs()
    local uri = session.verification_uri or "https://github.com/login/device"
    local qr_url = session.verification_uri_complete or uri
    local display_uri = uri:gsub("^https?://", "")
    local prompt = T(
        _("Sign in with GitHub\n\n1. Open on your phone or computer:\n%1\n\n"
            .. "2. Enter this code:\n\n    %2\n\nWaiting for authorization…"),
        display_uri,
        session.user_code
    )

    local QRMessage = Compat.try_require("ui/widget/qrmessage")
    local ButtonDialog = Compat.try_require("ui/widget/buttondialog")
    local ConfirmBox = Compat.try_require("ui/widget/confirmbox")

    if ButtonDialog then
        local buttons = {}
        if QRMessage then
            buttons[#buttons + 1] = {
                {
                    text = _("Show QR code"),
                    callback = function()
                        self:showDeviceFlowQR(qr_url)
                    end,
                },
            }
        end
        buttons[#buttons + 1] = {
            {
                text = _("Cancel"),
                callback = function()
                    self:cancelDeviceFlow()
                end,
            },
        }
        self._auth_dialog = ButtonDialog:new{
            title = prompt,
            buttons = buttons,
            tap_close_callback = function()
                self:cancelDeviceFlow()
            end,
        }
        UIManager:show(self._auth_dialog)
    elseif ConfirmBox then
        self._auth_dialog = ConfirmBox:new{
            text = prompt,
            ok_text = QRMessage and _("Show QR code") or _("OK"),
            cancel_text = _("Cancel"),
            ok_callback = function()
                if QRMessage then
                    self:showDeviceFlowQR(qr_url)
                end
            end,
            cancel_callback = function()
                self:cancelDeviceFlow()
            end,
        }
        UIManager:show(self._auth_dialog)
    else
        self._auth_dialog = InfoMessage:new{
            text = prompt,
            dismiss_callback = function()
                if self._auth_session then
                    self:cancelDeviceFlow(true)
                end
            end,
        }
        UIManager:show(self._auth_dialog)
    end
end

function GitHubSync:finishDeviceFlowSignIn(auth)
    local cfg = self:loadConfig()
    local api = GitHubAPI:new(cfg or Config.normalize({}), nil, auth)
    local user = safe_call(api.get_authenticated_user, api)
    local login = user and user.login or nil
    if login and login ~= "" then
        safe_call(auth.set_login, auth, login)
    end

    cfg = self:loadConfig()
    if cfg and Config.is_configured(cfg) then
        local who = login and ("@" .. login) or _("GitHub")
        self:showInfo(T(
            _("Signed in as %1.\n\nUsing configured repository: %2/%3 (%4).\n\n"
                .. "You can switch repositories anytime via "
                .. "Tools → GitHub Sync → Settings → Account & repository → Select repository."),
            who,
            cfg.owner,
            cfg.repo,
            cfg.branch
        ))
        return
    end

    if login and login ~= "" then
        self:showToast(T(_("Signed in as @%1"), login))
    else
        self:showToast(_("Signed in to GitHub"))
    end
    self:continueSetup()
end

function GitHubSync:scheduleDeviceFlowPoll(auth, session)
    local function poll()
        self._auth_poll_cb = nil
        if self._auth_cancelled or self._auth_session ~= session then
            return
        end
        if session.expires_at and os.time() >= session.expires_at then
            self._auth_session = nil
            self:closeAuthDialogs()
            self:showInfo(_("The GitHub sign-in code expired. Please try again."))
            return
        end

        local res, err = auth:poll_device_token(session)
        if self._auth_cancelled or self._auth_session ~= session then
            return
        end
        if not res then
            -- Transient network error: retry on next interval until expiry.
            logger.warn("GitHub Sync: device flow poll error:", err)
            self._auth_poll_cb = poll
            UIManager:scheduleIn(session.interval or Auth.DEFAULT_POLL_INTERVAL, poll)
            return
        end

        if res.status == "pending" or res.status == "slow_down" then
            session.interval = res.interval or session.interval or Auth.DEFAULT_POLL_INTERVAL
            self._auth_poll_cb = poll
            UIManager:scheduleIn(session.interval, poll)
            return
        end

        self._auth_session = nil
        self:closeAuthDialogs()

        if res.status == "authorized" then
            safe_call(self.finishDeviceFlowSignIn, self, auth)
            return
        end

        local msg = res.message or res.error or _("GitHub sign-in failed.")
        self:showInfo(T(_("GitHub sign-in failed:\n%1"), tostring(msg)))
    end

    self._auth_poll_cb = poll
    UIManager:scheduleIn(session.interval or Auth.DEFAULT_POLL_INTERVAL, poll)
end

--- `create` says what follows the sign-in: true makes a new library, false selects one, nil asks.
function GitHubSync:onSignInWithGitHub(create)
    self._setup_create = create
    local function start()
        if self._auth_session then
            self:cancelDeviceFlow(true)
        end
        local cfg = self:loadConfig()
        local auth = self:makeAuth(cfg)
        self:showToast(_("Requesting GitHub sign-in code…"))
        local session, err = auth:start_device_flow()
        if not session then
            self:showInfo(T(_("Could not start GitHub sign-in:\n%1"), tostring(err)))
            return
        end
        self._auth_cancelled = false
        self._auth_session = session
        self:showDeviceFlowDialog(session)
        self:scheduleDeviceFlowPoll(auth, session)
    end
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(start)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        start()
    end
end

function GitHubSync:onSignOut(touchmenu_instance)
    local cfg = self:loadConfig()
    local auth = self:makeAuth(cfg)
    if not auth:is_signed_in() then
        self:showInfo(_("Not currently signed in via GitHub Device Flow."))
        return
    end
    auth:clear()
    self:saveOverride("owner", nil)
    self:saveOverride("repo", nil)
    self:saveOverride("branch", nil)
    self:loadConfig()
    if touchmenu_instance then
        touchmenu_instance:updateItems()
    end
    self:showToast(_("Signed out of GitHub"))
end

function GitHubSync:applySelectedRepo(repo_item, quiet)
    local cfg = self:loadConfig()
    local auth = self:makeAuth(cfg)
    local branch = repo_item.default_branch or "main"
    if auth:is_signed_in() then
        auth:save_repo(repo_item.owner, repo_item.name, branch)
    end
    -- Also persist as settings overrides when githubsync_config.lua has a different
    -- owner/repo prefilled, so the user's explicit selection always takes effect.
    local base_cfg = Config.load({
        plugin_dir = self:pluginDir(),
        settings_dir = DataStorage:getSettingsDir(),
    })
    if base_cfg and (base_cfg.owner ~= repo_item.owner
        or base_cfg.repo ~= repo_item.name
        or base_cfg.branch ~= branch) then
        self:saveOverride("owner", repo_item.owner)
        self:saveOverride("repo", repo_item.name)
        self:saveOverride("branch", branch)
    else
        self:saveOverride("owner", nil)
        self:saveOverride("repo", nil)
        self:saveOverride("branch", nil)
    end
    self:loadConfig()
    if quiet then
        return
    end
    self:showInfo(T(
        _("Selected repository:\n%1 (%2)"),
        repo_item.full_name,
        branch
    ))
end

--- A dialog with one button per row: { text, callback, keep_open }.
function GitHubSync:showChoices(title, choices)
    local ButtonDialog = Compat.try_require("ui/widget/buttondialog")
    if not ButtonDialog then
        self:showInfo(title)
        return
    end
    local dialog
    local rows = {}
    for i = 1, #choices do
        local choice = choices[i]
        rows[i] = { {
            text = choice[1],
            callback = function()
                if not choice.keep_open then
                    UIManager:close(dialog)
                end
                if choice[2] then
                    choice[2]()
                end
            end,
        } }
    end
    rows[#rows + 1] = { { text = _("Cancel"), callback = function() UIManager:close(dialog) end } }
    dialog = ButtonDialog:new{ title = title, buttons = rows }
    UIManager:show(dialog)
end

local function when_online(fn)
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(function() safe_call(fn) end)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        safe_call(fn)
    end
end

--- API client for the signed-in account, or for one of its repositories.
function GitHubSync:makeAccountApi(repo_item)
    local cfg = self:loadConfig()
    if not cfg then
        return nil
    end
    local auth = cfg._auth_mode == "device_flow" and self:makeAuth(cfg) or nil
    if repo_item then
        cfg.owner, cfg.repo, cfg.branch = repo_item.owner, repo_item.name, repo_item.default_branch or "main"
    end
    return GitHubAPI:new(cfg, nil, auth), cfg
end

--- First setup starts with what the user wants. Signing in is only a step on the way.
function GitHubSync:startSetup(create)
    local cfg = self:loadConfig()
    if cfg and (cfg.token and cfg.token ~= "" or cfg._has_refresh_token) then
        self._setup_create = create
        when_online(function() self:continueSetup() end)
    else
        self:onSignInWithGitHub(create)
    end
end

function GitHubSync:continueSetup()
    if self._setup_create == true then
        self:confirmNewLibrary()
    elseif self._setup_create == false then
        self:openRepoPicker()
    else
        self:showChoices(_("Where are your books?"), {
            { _("Create a new library"), function() self:startSetup(true) end },
            { _("Connect my library"), function() self:startSetup(false) end },
        })
    end
end

function GitHubSync:confirmNewLibrary()
    self:showChoices(T(_(
        "Your books and notes live in a private repository of your own on GitHub.\n\n"
        .. "GitHub Sync creates it for you now, with a few guides in it. "
        .. "It is called %1, and only you can see it."
    ), LibrarySetup.NAME), {
        { _("Create my library"), function() when_online(function() self:createLibrary() end) end },
        { _("Connect my library instead"), function() self:startSetup(false) end },
    })
end

function GitHubSync:createLibrary()
    self._setup_create = true
    local api = self:makeAccountApi()
    if not api then
        self:showInfo(_("Could not load configuration."))
        return
    end
    self:showToast(_("Creating your library…"))
    self:forceRePaint()
    local repo, err, code = api:create_repository(LibrarySetup.NAME, LibrarySetup.DESCRIPTION)
    if repo then
        self:selectRepo(repo, true)
        return
    end
    logger.warn("GitHub Sync: could not create the library:", err)
    err = tostring(err)
    if code == 422 and err:lower():find("already exists", 1, true) then
        local repos = api:list_installation_repos() or {}
        for i = 1, #repos do
            if repos[i].name == LibrarySetup.NAME then
                self:showChoices(T(_("You already have a repository called %1."), LibrarySetup.NAME), {
                    { _("Use it"), function() self:selectRepo(repos[i]) end },
                })
                return
            end
        end
        self:showSetupByHand(T(_("You already have a repository called %1. Give GitHub Sync access to it."),
            LibrarySetup.NAME), true)
    elseif code == 403 or code == 404 then
        local own = api:own_installation()
        local permissions = own and own.permissions
        if own and type(own.html_url) == "string"
            and not (type(permissions) == "table" and permissions.repository_creation) then
            self:showChoices(T(_(
                "One permission is missing. Open this page, tap Review request and accept the new permission:\n"
                .. "%1\n\nGitHub's answer: %2"
            ), (own.html_url:gsub("^https?://", "")), err), {
                { _("Show QR code"), function() self:showDeviceFlowQR(own.html_url) end, keep_open = true },
                { _("Try again"), function() when_online(function() self:createLibrary() end) end },
                { _("Create it on GitHub myself"), function() self:showSetupByHand() end },
            })
            return
        end
        self:showSetupByHand(T(own == false
            and _("The GitHub app is not installed in your account yet, so it could not create the repository. "
                .. "Please do it on GitHub this once.\n\nGitHub's answer: %1")
            or _("GitHub did not let GitHub Sync create the repository, so please do it there.\n\nGitHub's answer: %1"),
            err))
    else
        self:showInfo(T(_("Could not create your library:\n%1"), err))
    end
end

--- The same on GitHub's own pages, without the first step when the repository is `there`.
function GitHubSync:showSetupByHand(reason, there)
    local cfg = self:loadConfig()
    local install_url = Auth.app_install_url(cfg and cfg.github_app_client_id)
    if install_url == Auth.DEFAULT_GITHUB_APP_URL then
        install_url = install_url .. "/installations/new"
    end
    local text = reason and (reason .. "\n\n") or ""
    local choices = {}
    if not there then
        text = text .. T(_("Create a private repository called %1 on GitHub.\n\n"), LibrarySetup.NAME)
        choices[1] = { _("QR code: create the repository"),
            function() self:showDeviceFlowQR(LibrarySetup.NEW_REPO_URL) end, keep_open = true }
    end
    text = text .. T(_("Then let GitHub Sync open it. Choose Only select repositories and pick it:\n%1"),
        (install_url:gsub("^https?://", "")))
    choices[#choices + 1] = { _("QR code: give access"),
        function() self:showDeviceFlowQR(install_url) end, keep_open = true }
    choices[#choices + 1] = { _("I have done this"),
        function() when_online(function() self:openRepoPicker() end) end }
    self:showChoices(text, choices)
end

--- Use a repository. An empty one gets its first file with the next sync, and the guides if it was made for this.
function GitHubSync:selectRepo(repo_item, made, public_ok)
    local create = self._setup_create == true
    if not repo_item.private and not public_ok then
        local text = T(_("%1 is public. Anyone can see the books and notes in it. "
            .. "Make it private in its settings on GitHub first."), repo_item.full_name)
        if create then
            self:showInfo(text)
        else
            self:showChoices(text, {
                { _("Use it although it is public"), function() self:selectRepo(repo_item, made, true) end },
            })
        end
        return
    end
    local empty = made
    if not made then
        local api = self:makeAccountApi(repo_item)
        empty = api and api:is_empty()
    end
    if empty then
        self:saveOverride("new_library", LibrarySetup.pending(repo_item.full_name, create))
    end
    local fill = create and empty
    self:applySelectedRepo(repo_item, fill)
    self._setup_create = nil
    if not fill then
        return
    end
    local result = self:runSync({ manual = true })
    if result and result.ok then
        self:showInfo(T(
            _("Your library is ready: %1\n\nThe guides are in %2. Add your own books to the epubs folder on GitHub."),
            repo_item.full_name,
            self:loadConfig().download_dir
        ))
    end
end

function GitHubSync:openRepoPicker()
    local cfg = self:loadConfig()
    if not cfg then
        self:showInfo(_("Could not load configuration."))
        return
    end
    local auth = cfg._auth_mode == "device_flow" and self:makeAuth(cfg) or nil
    if (not cfg.token or cfg.token == "") and not (auth and auth:is_signed_in()) then
        self:showInfo(_("Please sign in with GitHub first."))
        return
    end

    self:showToast(_("Loading accessible repositories…"))
    local api = GitHubAPI:new(cfg, nil, auth)
    -- After app sign-in, only installed repositories can be opened. A token has no installations.
    local repos, err
    if auth then
        repos, err = api:list_installation_repos()
    else
        repos, err = api:list_accessible_repos()
    end
    if not repos then
        self:showInfo(T(_("Could not load repositories:\n%1"), tostring(err)))
        return
    end
    if #repos == 0 then
        self:showSetupByHand(_("GitHub Sync cannot open any of your repositories yet."), self._setup_create == false)
        return
    end

    local Menu = Compat.try_require("ui/widget/menu")
    if Menu then
        local picker
        local items = {}
        for i = 1, #repos do
            local r = repos[i]
            items[#items + 1] = {
                text = r.full_name,
                mandatory = r.private and _("private") or _("public"),
                callback = function()
                    UIManager:close(picker)
                    self:selectRepo(r)
                end,
            }
        end
        picker = Menu:new{
            title = _("Select reading repository"),
            item_table = items,
            is_borderless = true,
            is_popout = false,
        }
        UIManager:show(picker)
        return
    end

    local ButtonDialog = Compat.try_require("ui/widget/buttondialog")
    if ButtonDialog then
        local dialog
        local buttons = {}
        for i = 1, #repos do
            local r = repos[i]
            buttons[#buttons + 1] = {
                {
                    text = r.full_name,
                    callback = function()
                        UIManager:close(dialog)
                        self:selectRepo(r)
                    end,
                },
            }
        end
        buttons[#buttons + 1] = {
            {
                text = _("Cancel"),
                callback = function()
                    UIManager:close(dialog)
                end,
            },
        }
        dialog = ButtonDialog:new{
            title = _("Select reading repository"),
            buttons = buttons,
        }
        UIManager:show(dialog)
    end
end

function GitHubSync:onSelectRepository()
    local function start()
        safe_call(self.openRepoPicker, self)
    end
    local ok, err = pcall(function()
        NetworkMgr:runWhenOnline(start)
    end)
    if not ok then
        logger.err("GitHub Sync:", err)
        start()
    end
end

function GitHubSync:buildSettingsMenuItems()
    return {
        {
            text = _("Account & repository"),
            sub_item_table = {
                {
                    text_func = function()
                        local cfg = self:loadConfig()
                        if cfg and cfg._auth_mode == "device_flow" and cfg._auth_login then
                            return T(_("Sign in with GitHub (@%1)"), cfg._auth_login)
                        end
                        return _("Sign in with GitHub")
                    end,
                    callback = function()
                        self:onSignInWithGitHub()
                    end,
                },
                {
                    text_func = function()
                        local cfg = self:loadConfig()
                        if cfg and cfg.owner ~= "" and cfg.repo ~= "" then
                            return T(_("Select repository (%1/%2)"), cfg.owner, cfg.repo)
                        end
                        return _("Select repository")
                    end,
                    callback = function()
                        self:onSelectRepository()
                    end,
                },
                {
                    text = _("Sign out"),
                    enabled_func = function()
                        local auth = self:makeAuth(self.config)
                        return auth:is_signed_in()
                    end,
                    callback = function(touchmenu_instance)
                        self:onSignOut(touchmenu_instance)
                    end,
                },
            },
        },
        {
            text = _("Auto-sync"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.auto_sync
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("auto_sync", touchmenu_instance)
            end,
        },
        {
            text = _("Sync reading progress across devices"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.sync_progress
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("sync_progress", touchmenu_instance)
            end,
        },
        {
            text = _("Auto-update plugin"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.auto_update
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("auto_update", touchmenu_instance)
            end,
        },
        {
            text = _("Archive finished books"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.archive_on_read
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("archive_on_read", touchmenu_instance)
            end,
        },
        {
            text = _("Mirror delete"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.mirror_delete
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("mirror_delete", touchmenu_instance)
            end,
        },
        {
            text = _("Back up highlights"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.sync_highlights
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("sync_highlights", touchmenu_instance)
            end,
        },
        {
            text = _("Sync highlights & notes"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.sync_notes
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("sync_notes", touchmenu_instance)
            end,
        },
        {
            text = _("Auto-sync notes on save"),
            enabled_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.sync_notes
            end,
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.auto_sync_notes
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("auto_sync_notes", touchmenu_instance)
            end,
        },
        {
            text = _("Back up reading stats"),
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg and cfg.sync_stats
            end,
            callback = function(touchmenu_instance)
                self:toggleOverride("sync_stats", touchmenu_instance)
            end,
        },
        {
            text = _("Set download folder"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ok = pcall(self.chooseDownloadDir, self, touchmenu_instance)
                if not ok then
                    self:editDownloadDirFallback(touchmenu_instance)
                end
            end,
        },
        {
            text = _("Reset download folder"),
            callback = function(touchmenu_instance)
                self:resetDownloadDir(touchmenu_instance)
            end,
        },
        {
            text = _("Diagnostics"),
            sub_item_table = {
                {
                    text = _("Test connection"),
                    callback = function()
                        self:onTestConnection()
                    end,
                },
                {
                    text = _("Last sync status"),
                    callback = function()
                        self:onLastSyncStatus()
                    end,
                },
                {
                    text = _("Reload config file"),
                    callback = function()
                        self:reloadConfig()
                    end,
                },
            },
        },
    }
end

function GitHubSync:buildMainMenuItems()
    local cfg = self:loadConfig()
    local configured, missing = Config.is_configured(cfg)
    local items = {}

    if configured then
        items[#items + 1] = {
            text = _("Sync now"),
            callback = function()
                self:onSyncNow()
            end,
        }
        items[#items + 1] = {
            text = _("Reading streak"),
            callback = function()
                self:onGitHubSyncStreak()
            end,
        }
    elseif missing == "GitHub token is not set" then
        items[#items + 1] = {
            text = _("Sign in with GitHub"),
            callback = function()
                self:onSignInWithGitHub()
            end,
        }
    else
        items[#items + 1] = {
            text = _("Create a new library"),
            callback = function()
                self:startSetup(true)
            end,
        }
        items[#items + 1] = {
            text = _("Connect my library"),
            callback = function()
                self:startSetup(false)
            end,
        }
    end

    items[#items + 1] = {
        text_func = function()
            local version = Updater.read_installed_version(self:pluginDir())
            if version then
                return T(_("Check for plugin update (%1)"), "v" .. version)
            end
            return _("Check for plugin update")
        end,
        callback = function()
            self:onCheckForUpdate()
        end,
    }

    items[#items + 1] = {
        text = _("Settings"),
        sub_item_table = self:buildSettingsMenuItems(),
    }

    return items
end

function GitHubSync:addToMainMenu(menu_items)
    self.pinToToolsMenu()
    menu_items[MENU_KEY] = {
        text = _("GitHub Sync"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return self:buildMainMenuItems()
        end,
    }
end

return GitHubSync
