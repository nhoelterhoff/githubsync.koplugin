--[[--
Load and merge GitHub Sync configuration.

Credentials live in githubsync_config.lua so they never have to be typed on
an e-ink keyboard. Search order:
  1. DataStorage:getSettingsDir()/githubsync_config.lua
  2. githubsync.koplugin/githubsync_config.lua
]]

local Compat = require("compat")
local Fs = require("fsutil")

local Config = {}

Config.FILENAME = "githubsync_config.lua"

Config.DEFAULTS = {
    owner = "",
    repo = "",
    branch = "main",
    token = "",
    epubs_path = "epubs",
    highlights_path = "highlights",
    metadata_path = "metadata",
    stats_path = "stats",
    download_dir = nil,
    mirror_delete = true,
    archive_on_read = true,
    archive_path = "archive",
    archive_percent_threshold = 0.95,
    sync_highlights = true,
    sync_stats = true,
    auto_sync = true,
    min_sync_interval_sec = 1800,
    auto_update = true,
    update_channel = "releases",
    plugin_repo = "nhoelterhoff/githubsync.koplugin",
    plugin_branch = "main",
}

local function copy_defaults()
    local t = {}
    for k, v in pairs(Config.DEFAULTS) do
        t[k] = v
    end
    return t
end

function Config.detect_platform(opts)
    opts = opts or {}
    if opts.platform then
        return opts.platform
    end
    local Device = Compat.try_require("device")
    if Device then
        if Device.isKindle and Device:isKindle() then
            return "kindle"
        elseif Device.isKobo and Device:isKobo() then
            return "kobo"
        elseif Device.isPocketBook and Device:isPocketBook() then
            return "pocketbook"
        elseif Device.isAndroid and Device:isAndroid() then
            return "android"
        end
    end
    if Fs.is_dir("/mnt/us") then
        return "kindle"
    elseif Fs.is_dir("/mnt/onboard") then
        return "kobo"
    elseif Fs.is_dir("/mnt/ext1") then
        return "pocketbook"
    elseif Fs.is_dir("/sdcard") or Fs.is_dir("/storage/emulated/0") then
        return "android"
    end
    return "generic"
end

function Config.default_download_dir(opts)
    local platform = Config.detect_platform(opts)
    if platform == "kindle" then
        return "/mnt/us/documents/Daily"
    elseif platform == "kobo" then
        return "/mnt/onboard/Daily"
    elseif platform == "pocketbook" then
        return "/mnt/ext1/Books/Daily"
    elseif platform == "android" then
        if Fs.is_dir("/sdcard") then
            return "/sdcard/Books/Daily"
        end
        return "/storage/emulated/0/Books/Daily"
    end
    local DataStorage = Compat.try_require("datastorage")
    if DataStorage and DataStorage.getFullDataDir then
        return Fs.join(DataStorage:getFullDataDir(), "Daily")
    end
    return "./Daily"
end

local function as_bool(value, default)
    if value == nil then
        return default
    end
    return value and true or false
end

local function as_string(value, default)
    if type(value) == "string" then
        return value
    end
    return default
end

local function as_number(value, default)
    local n = tonumber(value)
    if n then
        return n
    end
    return default
end

function Config.normalize(raw, opts)
    raw = raw or {}
    opts = opts or {}
    local cfg = copy_defaults()
    cfg.owner = as_string(raw.owner, cfg.owner)
    cfg.repo = as_string(raw.repo, cfg.repo)
    cfg.branch = as_string(raw.branch, cfg.branch)
    cfg.token = as_string(raw.token, cfg.token)
    cfg.epubs_path = as_string(raw.epubs_path, cfg.epubs_path):gsub("^/+", ""):gsub("/+$", "")
    cfg.highlights_path = as_string(raw.highlights_path, cfg.highlights_path):gsub("^/+", ""):gsub("/+$", "")
    cfg.metadata_path = as_string(raw.metadata_path, cfg.metadata_path):gsub("^/+", ""):gsub("/+$", "")
    cfg.stats_path = as_string(raw.stats_path, cfg.stats_path):gsub("^/+", ""):gsub("/+$", "")
    cfg.archive_path = as_string(raw.archive_path, cfg.archive_path):gsub("^/+", ""):gsub("/+$", "")
    cfg.mirror_delete = as_bool(raw.mirror_delete, cfg.mirror_delete)
    cfg.archive_on_read = as_bool(raw.archive_on_read, cfg.archive_on_read)
    cfg.archive_percent_threshold = as_number(raw.archive_percent_threshold, cfg.archive_percent_threshold)
    if cfg.archive_percent_threshold > 1 then
        cfg.archive_percent_threshold = cfg.archive_percent_threshold / 100
    end
    if cfg.archive_percent_threshold < 0 then
        cfg.archive_percent_threshold = 0
    elseif cfg.archive_percent_threshold > 1 then
        cfg.archive_percent_threshold = 1
    end
    cfg.sync_highlights = as_bool(raw.sync_highlights, cfg.sync_highlights)
    cfg.sync_stats = as_bool(raw.sync_stats, cfg.sync_stats)
    cfg.auto_sync = as_bool(raw.auto_sync, cfg.auto_sync)
    cfg.min_sync_interval_sec = as_number(raw.min_sync_interval_sec, cfg.min_sync_interval_sec)
    if cfg.min_sync_interval_sec < 0 then
        cfg.min_sync_interval_sec = 0
    end
    cfg.auto_update = as_bool(raw.auto_update, cfg.auto_update)
    local channel = as_string(raw.update_channel, cfg.update_channel):lower()
    if channel ~= "releases" and channel ~= "main" then
        channel = Config.DEFAULTS.update_channel
    end
    cfg.update_channel = channel
    cfg.plugin_repo = as_string(raw.plugin_repo, cfg.plugin_repo):gsub("^/+", ""):gsub("/+$", "")
    if cfg.plugin_repo == "" then
        cfg.plugin_repo = Config.DEFAULTS.plugin_repo
    end
    cfg.plugin_branch = as_string(raw.plugin_branch, cfg.plugin_branch)
    if cfg.plugin_branch == "" then
        cfg.plugin_branch = Config.DEFAULTS.plugin_branch
    end
    local download_dir = as_string(raw.download_dir, nil)
    if download_dir and download_dir ~= "" then
        cfg.download_dir = download_dir:gsub("/+$", "")
    else
        cfg.download_dir = Config.default_download_dir(opts)
    end
    return cfg
end

function Config.apply_overrides(cfg, overrides)
    if not overrides then
        return cfg
    end
    local merged = {}
    for k, v in pairs(cfg) do
        merged[k] = v
    end
    local keys = {
        "auto_sync",
        "auto_update",
        "mirror_delete",
        "archive_on_read",
        "sync_highlights",
        "sync_stats",
        "download_dir",
        "min_sync_interval_sec",
    }
    for i = 1, #keys do
        local key = keys[i]
        if overrides[key] ~= nil then
            merged[key] = overrides[key]
        end
    end
    if merged.download_dir then
        merged.download_dir = tostring(merged.download_dir):gsub("/+$", "")
    end
    return merged
end

function Config.is_configured(cfg)
    if not cfg then
        return false, "missing configuration"
    end
    if not cfg.owner or cfg.owner == "" or cfg.owner:find("your%-") then
        return false, "GitHub owner is not set"
    end
    if not cfg.repo or cfg.repo == "" or cfg.repo:find("your%-") then
        return false, "GitHub repository is not set"
    end
    if not cfg.token or cfg.token == "" or cfg.token:find("your_") or cfg.token:find("github_pat_xxx") then
        return false, "GitHub token is not set"
    end
    return true
end

local function load_lua_table(path)
    local chunk, err = loadfile(path)
    if not chunk then
        return nil, err
    end
    -- Config files should be plain tables. Strip the environment so a
    -- copied file cannot call os.execute or similar.
    if setfenv then
        setfenv(chunk, {})
    end
    local ok, data = pcall(chunk)
    if not ok then
        return nil, data
    end
    if type(data) ~= "table" then
        return nil, "config file must return a table"
    end
    return data
end

function Config.find_config_file(opts)
    opts = opts or {}
    local candidates = {}
    if opts.settings_dir then
        candidates[#candidates + 1] = Fs.join(opts.settings_dir, Config.FILENAME)
    else
        local DataStorage = Compat.try_require("datastorage")
        if DataStorage and DataStorage.getSettingsDir then
            candidates[#candidates + 1] = Fs.join(DataStorage:getSettingsDir(), Config.FILENAME)
        end
    end
    if opts.plugin_dir then
        candidates[#candidates + 1] = Fs.join(opts.plugin_dir, Config.FILENAME)
    end
    for i = 1, #candidates do
        if Fs.is_file(candidates[i]) then
            return candidates[i]
        end
    end
    return nil, candidates
end

function Config.load(opts)
    opts = opts or {}
    local path, candidates = Config.find_config_file(opts)
    local raw = {}
    local source = "defaults"
    if path then
        local data, err = load_lua_table(path)
        if not data then
            return nil, "failed to load " .. path .. ": " .. tostring(err)
        end
        raw = data
        source = path
    end
    local cfg = Config.normalize(raw, opts)
    cfg = Config.apply_overrides(cfg, opts.overrides)
    cfg._source = source
    cfg._candidates = candidates
    return cfg
end

return Config
