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
local T = require("ffi/util").template

-- Plugin directory is on package.path while this file is loading.
local Config = require("config")
local SyncEngine = require("sync_engine")
local Updater = require("updater")
local Fs = require("fsutil")

local GitHubSync = WidgetContainer:extend{
    name = "githubsync",
    is_doc_only = false,
}

local function safe_call(fn, ...)
    local ok, a, b, c = pcall(fn, ...)
    if not ok then
        logger.err("GitHub Sync:", a)
        return nil, a
    end
    return a, b, c
end

function GitHubSync:init()
    self.settings_file = Fs.join(DataStorage:getSettingsDir(), "githubsync.lua")
    self.state_path = Fs.join(DataStorage:getSettingsDir(), "githubsync_state.json")
    self.settings = LuaSettings:open(self.settings_file)
    self.ui.menu:registerToMainMenu(self)
    self.syncing = false
    self.updating = false
    self.update_applied_sha = nil
end

function GitHubSync:getOverrides()
    return {
        auto_sync = self.settings:readSetting("auto_sync"),
        auto_update = self.settings:readSetting("auto_update"),
        mirror_delete = self.settings:readSetting("mirror_delete"),
        archive_on_read = self.settings:readSetting("archive_on_read"),
        sync_highlights = self.settings:readSetting("sync_highlights"),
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
        plugin_dir = self.path,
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

function GitHubSync:makeEngine()
    local cfg, err = self:loadConfig()
    if not cfg then
        return nil, err
    end
    local extra = {}
    local current = self:currentDocPath()
    if current then
        extra[1] = current
    end
    return SyncEngine:new{
        config = cfg,
        state_path = self.state_path,
        settings_dir = DataStorage:getSettingsDir(),
        extra_docs = extra,
    }
end

function GitHubSync:isOnlineSilent()
    local ok, online = pcall(function()
        return NetworkMgr:isOnline()
    end)
    return ok and online and true or false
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
                .. "Copy config.example.lua to settings/githubsync_config.lua and edit it on a computer."
            )
            self:showInfo(T(msg, tostring(cerr)))
        else
            logger.info("GitHub Sync: skipping auto sync,", cerr)
        end
        return
    end

    self.syncing = true
    if opts.manual then
        self:showToast(_("Syncing with GitHub…"))
    end

    local result, sync_err = engine:sync(opts)
    self.syncing = false

    if not result then
        local message = tostring(sync_err or "unknown error")
        logger.err("GitHub Sync failed:", message)
        if opts.manual then
            self:showInfo(T(_("GitHub Sync failed:\n%1"), message))
        end
        return
    end

    if not result.ok then
        local message = result.last_error or sync_err or "sync finished with errors"
        logger.warn("GitHub Sync finished with errors:", message)
        if opts.manual then
            self:showInfo(T(_("GitHub Sync finished with errors:\n%1\n\n%2"), result.summary or "", message))
        end
        return result
    end

    logger.info("GitHub Sync:", result.summary)
    if opts.manual then
        self:showToast(result.summary)
    end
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
        plugin_dir = self.path,
        state_path = self.state_path,
    }
end

function GitHubSync:promptRestart(sha)
    local short_sha = sha and sha:sub(1, 7) or ""
    local text
    if short_sha ~= "" then
        text = T(_("GitHub Sync was updated to %1.\n\nRestart KOReader now to apply the update?"), short_sha)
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
    if self.update_applied_sha then
        if opts.manual then
            self:promptRestart(self.update_applied_sha)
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
    if opts.manual then
        self:showToast(_("Checking for GitHub Sync updates…"))
    end
    local min_interval = opts.manual and 0 or (updater.config.min_sync_interval_sec or 1800)
    local res = updater:check_and_update({
        force = opts.manual and true or false,
        min_interval = min_interval,
    })
    self.updating = false

    if not res then
        return
    end
    if res.updated then
        self.update_applied_sha = res.sha
        logger.info("GitHub Sync: updated plugin to", res.sha)
        self:promptRestart(res.sha)
        return res
    end
    if res.skipped then
        if res.up_to_date and opts.manual then
            local label = res.version or _("unknown")
            self:showInfo(T(_("GitHub Sync is up to date (%1)."), label))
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
        local short_sha = res.sha and res.sha:sub(1, 7) or "unknown"
        local label = res.version and (res.version .. " / " .. short_sha) or short_sha
        self:showInfo(T(_("GitHub Sync is already up to date (%1)."), label))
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

function GitHubSync:onNetworkConnected()
    UIManager:scheduleIn(2, function()
        safe_call(self.maybeAutoSync, self, "network")
    end)
end

function GitHubSync:onResume()
    UIManager:scheduleIn(3, function()
        safe_call(self.maybeAutoSync, self, "resume")
    end)
end

function GitHubSync:onCloseDocument()
    UIManager:scheduleIn(1, function()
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
    local installed_ver = Updater.read_installed_version(self.plugin_dir)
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
        text = text .. "\n\n" .. T(_("Config: %1"), cfg._source or "defaults")
        text = text .. "\n" .. T(_("Download folder: %1"), cfg.download_dir)
    end
    local version_label = state.plugin_version or (installed_ver and ("v" .. installed_ver))
    if version_label and state.plugin_commit_sha then
        version_label = version_label .. " (" .. tostring(state.plugin_commit_sha):sub(1, 7) .. ")"
    elseif not version_label and state.plugin_commit_sha then
        version_label = tostring(state.plugin_commit_sha):sub(1, 7)
    end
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

function GitHubSync:addToMainMenu(menu_items)
    menu_items.githubsync = {
        text = _("GitHub Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync now"),
                callback = function()
                    self:onSyncNow()
                end,
            },
            {
                text = _("Test connection"),
                callback = function()
                    self:onTestConnection()
                end,
            },
            {
                text = _("Settings"),
                sub_item_table = {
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
                        text = _("Reload config file"),
                        callback = function()
                            self:reloadConfig()
                        end,
                    },
                },
            },
            {
                text = _("Check for plugin update"),
                callback = function()
                    self:onCheckForUpdate()
                end,
            },
            {
                text = _("Last sync status"),
                callback = function()
                    self:onLastSyncStatus()
                end,
            },
        },
    }
end

return GitHubSync
