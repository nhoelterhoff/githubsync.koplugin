--[[--
Self-updater for githubsync.koplugin.

Checks a GitHub repository/branch for new commits, downloads all files under
githubsync.koplugin/ except githubsync_config.lua and githubsync_auth.json into
a staging directory, validates every .lua file with loadfile() before swapping
them into place, and records the installed commit SHA in plugin state.
]]

local Compat = require("compat")
local Config = require("config")
local Fs = require("fsutil")
local GitHubAPI = require("github_api")

local Updater = {}
Updater.__index = Updater

Updater.PLUGIN_PREFIX = "githubsync.koplugin"
Updater.STAGE_DIRNAME = ".githubsync_update_stage"
Updater.PROTECTED_FILES = {
    ["githubsync_config.lua"] = true,
    ["githubsync_auth.json"] = true,
}

local logger = Compat.logger()

local function now()
    return os.time()
end

local function is_protected(rel)
    if not rel then
        return true
    end
    if Updater.PROTECTED_FILES[rel] then
        return true
    end
    local base = Fs.basename(rel)
    return Updater.PROTECTED_FILES[base] and true or false
end

function Updater.parse_repo(repo_str)
    if type(repo_str) ~= "string" then
        return nil, nil, "plugin_repo must be a string"
    end
    local cleaned = repo_str:gsub("^/+", ""):gsub("/+$", "")
    local owner, repo = cleaned:match("^([^/]+)/([^/]+)$")
    if not owner or not repo or owner == "" or repo == "" then
        return nil, nil, "invalid plugin_repo (expected owner/repo): " .. tostring(repo_str)
    end
    return owner, repo
end

function Updater:new(opts)
    opts = opts or {}
    local obj = {
        config = opts.config or Config.normalize({}),
        plugin_dir = opts.plugin_dir,
        state_path = opts.state_path,
        api = opts.api,
        http_request = opts.http_request,
        json = Compat.json(),
    }
    return setmetatable(obj, self)
end

function Updater:load_state()
    local state = {}
    if self.state_path and Fs.is_file(self.state_path) then
        local raw = Fs.read(self.state_path)
        if raw and raw ~= "" then
            local decoded = self.json.decode(raw)
            if type(decoded) == "table" then
                state = decoded
            end
        end
    end
    return state
end

function Updater:save_state(state)
    if not self.state_path then
        return true
    end
    local encoded, err = self.json.encode(state)
    if not encoded then
        return nil, err
    end
    return Fs.atomic_write(self.state_path, encoded)
end

function Updater:make_api(use_token)
    if self.api then
        return self.api
    end
    local owner, repo, err = Updater.parse_repo(self.config.plugin_repo or Config.DEFAULTS.plugin_repo)
    if not owner then
        return nil, err
    end
    local branch = self.config.plugin_branch or Config.DEFAULTS.plugin_branch
    local token = use_token and self.config.token or ""
    return GitHubAPI:new({
        owner = owner,
        repo = repo,
        branch = branch,
        token = token,
        api_base = self.config.api_base,
        tls_verify = self.config.tls_verify,
    }, self.http_request)
end

function Updater.parse_version(raw)
    if type(raw) ~= "string" then
        return nil
    end
    return raw:match('version%s*=%s*"([^"]+)"') or raw:match("version%s*=%s*'([^']+)'")
end

function Updater.read_installed_version(plugin_dir)
    if not plugin_dir or plugin_dir == "" then
        return nil
    end
    local meta_path = Fs.join(plugin_dir, "_meta.lua")
    if not Fs.is_file(meta_path) then
        return nil
    end
    local raw = Fs.read(meta_path)
    return Updater.parse_version(raw)
end

function Updater:fetch_latest_release()
    local has_token = self.config and self.config.token and self.config.token ~= ""
    local api, err = self:make_api(has_token)
    if not api then
        return nil, nil, err
    end
    local release, rerr, code = api:get_latest_release()
    if release then
        return release, api
    end
    if not self.api and has_token and rerr and (tostring(rerr):find("401") or tostring(rerr):find("403")) then
        local public_api, perr = self:make_api(false)
        if public_api then
            local pub_rel, pub_err, pub_code = public_api:get_latest_release()
            if pub_rel then
                return pub_rel, public_api
            end
            return nil, nil, pub_err or rerr, pub_code or code
        end
        return nil, nil, perr or rerr, code
    end
    return nil, nil, rerr, code
end

function Updater:fetch_latest_sha(branch)
    local has_token = self.config and self.config.token and self.config.token ~= ""
    local api, err = self:make_api(has_token)
    if not api then
        return nil, nil, err
    end
    local sha, serr = api:get_branch_sha(branch)
    if sha then
        return sha, api
    end
    -- If the user's token is scoped to another repository (or invalid for a
    -- public plugin repo), retry unauthenticated before failing.
    if not self.api and has_token and serr and (tostring(serr):find("401") or tostring(serr):find("403")) then
        local public_api, perr = self:make_api(false)
        if public_api then
            local pub_sha, pub_err = public_api:get_branch_sha(branch)
            if pub_sha then
                return pub_sha, public_api
            end
            return nil, nil, pub_err or serr
        end
        return nil, nil, perr or serr
    end
    return nil, nil, serr
end

function Updater:list_plugin_files(api, commit_sha)
    local tree, err = api:get_tree(commit_sha)
    if not tree then
        return nil, err
    end
    if tree.truncated then
        return nil, "remote repository tree is truncated"
    end
    if type(tree.tree) ~= "table" then
        return nil, "unexpected tree response from GitHub"
    end

    local prefix = Updater.PLUGIN_PREFIX .. "/"
    local files = {}
    local has_meta = false
    local has_main = false

    for i = 1, #tree.tree do
        local entry = tree.tree[i]
        if entry.type == "blob" and type(entry.path) == "string" then
            if entry.path:sub(1, #prefix) == prefix then
                local rel = entry.path:sub(#prefix + 1)
                if rel ~= "" and not is_protected(rel) then
                    if rel:sub(1, 1) == "/" or rel:find("..", 1, true) then
                        return nil, "refusing unsafe plugin path: " .. rel
                    end
                    files[#files + 1] = {
                        path = entry.path,
                        rel = rel,
                        sha = entry.sha,
                        size = entry.size,
                    }
                    if rel == "_meta.lua" then
                        has_meta = true
                    elseif rel == "main.lua" then
                        has_main = true
                    end
                end
            end
        end
    end

    if #files == 0 or not has_meta or not has_main then
        return nil, "remote commit does not contain a valid githubsync.koplugin/ directory"
    end

    table.sort(files, function(a, b)
        return a.rel < b.rel
    end)
    return files
end

function Updater.validate_lua_files(stage_dir, files)
    for i = 1, #files do
        local rel = files[i].rel
        if rel:lower():match("%.lua$") then
            local staged_path = Fs.join(stage_dir, rel)
            local chunk, lerr = loadfile(staged_path)
            if not chunk then
                return nil, "syntax check failed for " .. rel .. ": " .. tostring(lerr)
            end
        end
    end
    return true
end

local function version_label(version)
    if not version or version == "" then
        return nil
    end
    return (tostring(version):gsub("^(%d)", "v%1"))
end

Updater.format_version = version_label

--- opts.on_progress (optional) receives { stage, ... } tables while an update runs.
function Updater:check_and_update(opts)
    opts = opts or {}
    local report = Compat.progress_reporter(opts.on_progress)
    local cfg = self.config or {}

    if not opts.force and not cfg.auto_update then
        return {
            ok = true,
            updated = false,
            skipped = true,
            reason = "auto_update disabled",
        }
    end

    if not self.plugin_dir or self.plugin_dir == "" or not Fs.is_dir(self.plugin_dir) then
        return {
            ok = false,
            updated = false,
            error = "plugin directory is not available",
        }
    end

    local state = self:load_state()
    if not opts.force and opts.min_interval and opts.min_interval > 0 then
        if state.last_update_check and (now() - state.last_update_check) < opts.min_interval then
            return {
                ok = true,
                updated = false,
                skipped = true,
                reason = "rate limited",
            }
        end
    end

    local installed_ver = Updater.read_installed_version(self.plugin_dir)
    local from_label = version_label(installed_ver)
    report({ stage = "checking", current_version = installed_ver })

    local channel = (cfg.update_channel or Config.DEFAULTS.update_channel or "releases"):lower()
    local latest_sha, api, sha_err, release_tag

    if channel == "releases" then
        local release, rel_api, rel_err, rel_code = self:fetch_latest_release()
        if not release then
            if rel_code == 404 then
                state.last_update_check = now()
                self:save_state(state)
                return {
                    ok = true,
                    updated = false,
                    up_to_date = true,
                    skipped = true,
                    reason = "no published release yet",
                    version = from_label,
                }
            end
            return {
                ok = false,
                updated = false,
                error = rel_err or "failed to fetch latest release",
            }
        end
        release_tag = release.tag_name
        local tag_sha, terr = rel_api:get_branch_sha(release_tag)
        if not tag_sha then
            return {
                ok = false,
                updated = false,
                error = terr or ("failed to resolve release tag " .. tostring(release_tag)),
            }
        end
        latest_sha = tag_sha
        api = rel_api
    else
        local branch = cfg.plugin_branch or Config.DEFAULTS.plugin_branch
        latest_sha, api, sha_err = self:fetch_latest_sha(branch)
        if not latest_sha then
            return {
                ok = false,
                updated = false,
                error = sha_err or "failed to fetch latest commit SHA",
            }
        end
    end

    if state.plugin_commit_sha and state.plugin_commit_sha == latest_sha then
        local current_label = version_label(release_tag or installed_ver)
        state.last_update_check = now()
        if current_label then
            state.plugin_version = current_label
        end
        self:save_state(state)
        return {
            ok = true,
            updated = false,
            up_to_date = true,
            sha = latest_sha,
            version = current_label,
        }
    end

    local to_label = version_label(release_tag)

    local files, list_err = self:list_plugin_files(api, latest_sha)
    if not files then
        return {
            ok = false,
            updated = false,
            error = list_err or "failed to list plugin files",
        }
    end

    local stage_dir = Fs.join(self.plugin_dir, Updater.STAGE_DIRNAME)
    Fs.remove_tree(stage_dir, self.plugin_dir)
    local mk_ok, mk_err = Fs.mkdir_p(stage_dir)
    if not mk_ok then
        return {
            ok = false,
            updated = false,
            error = "cannot create staging directory: " .. tostring(mk_err),
        }
    end

    local function abort(err_msg)
        Fs.remove_tree(stage_dir, self.plugin_dir)
        logger.warn("GitHub Sync: plugin update aborted:", err_msg)
        return {
            ok = false,
            updated = false,
            error = err_msg,
        }
    end

    -- On the main channel, pre-fetch _meta.lua into staging so UI progress and
    -- restart prompts show the semantic version (vX.Y.Z) rather than a commit SHA.
    local meta_pre_downloaded = false -- pragma: allowlist secret
    if not to_label then
        for i = 1, #files do
            if files[i].rel == "_meta.lua" then
                local staged_meta = Fs.join(stage_dir, "_meta.lua")
                if not Fs.is_within(staged_meta, stage_dir) then
                    return abort("unsafe staging path: _meta.lua")
                end
                local dl_ok, dl_err = api:download_file(files[i].path, staged_meta, latest_sha)
                if not dl_ok then
                    return abort("download failed for _meta.lua: " .. tostring(dl_err))
                end
                meta_pre_downloaded = true
                to_label = version_label(Updater.read_installed_version(stage_dir)) or from_label
                break
            end
        end
    end

    report({
        stage = "resolved",
        from_version = from_label,
        to_version = to_label,
    })

    -- 1. Download all plugin files into the staging directory at the exact commit SHA.
    for i = 1, #files do
        local file = files[i]
        local staged_path = Fs.join(stage_dir, file.rel)
        if not Fs.is_within(staged_path, stage_dir) then
            return abort("unsafe staging path: " .. file.rel)
        end
        report({
            stage = "downloading",
            from_version = from_label,
            to_version = to_label,
            current = i,
            total = #files,
            file = file.rel,
        })
        if not (meta_pre_downloaded and file.rel == "_meta.lua") then
            local dl_ok, dl_err = api:download_file(file.path, staged_path, latest_sha)
            if not dl_ok then
                return abort("download failed for " .. file.rel .. ": " .. tostring(dl_err))
            end
        end
    end

    -- 2. Validate every .lua file with loadfile() before touching live files.
    local valid, verr = Updater.validate_lua_files(stage_dir, files)
    if not valid then
        return abort(verr)
    end

    -- 3. Swap validated files into place, never touching githubsync_config.lua.
    report({ stage = "applying", from_version = from_label, to_version = to_label })
    for i = 1, #files do
        local file = files[i]
        if not is_protected(file.rel) then
            local staged_path = Fs.join(stage_dir, file.rel)
            local dest_path = Fs.join(self.plugin_dir, file.rel)
            if not Fs.is_within(dest_path, self.plugin_dir) then
                return abort("unsafe destination path: " .. file.rel)
            end
            local parent_ok, parent_err = Fs.mkdir_p(Fs.dirname(dest_path))
            if not parent_ok then
                return abort("cannot create directory for " .. file.rel .. ": " .. tostring(parent_err))
            end
            local mv_ok, mv_err = Fs.atomic_write_file_from(staged_path, dest_path)
            if not mv_ok then
                return abort("failed to install " .. file.rel .. ": " .. tostring(mv_err))
            end
        end
    end

    Fs.remove_tree(stage_dir, self.plugin_dir)

    local previous_sha = state.plugin_commit_sha
    state.plugin_commit_sha = latest_sha
    local installed_after = to_label or version_label(Updater.read_installed_version(self.plugin_dir))
    if installed_after then
        state.plugin_version = installed_after
    end
    state.last_update_check = now()
    self:save_state(state)

    return {
        ok = true,
        updated = true,
        sha = latest_sha,
        from_version = from_label,
        version = installed_after,
        previous_sha = previous_sha,
        files_updated = #files,
    }
end

return Updater
