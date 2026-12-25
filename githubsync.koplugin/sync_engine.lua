--[[--
Mirror EPUBs from GitHub and back up highlights, metadata, and reading stats.

Safety rules:
  * Unchanged EPUBs (same Git blob SHA) are never re-downloaded.
  * Downloads are written to a temp file and then renamed into place.
  * Unread and in-progress books stay on the device while they remain in epubs/.
  * Finished books are archived to archive/ on GitHub, never deleted permanently.
  * Archive and mirror-delete only run after a successful remote listing.
  * A local book is removed only after highlights/metadata backup succeeds.
  * Archive also requires a successful archive upload and remote epubs/ delete.
  * Deletes never leave download_dir.
]]

local Auth = require("auth")
local Compat = require("compat")
local Config = require("config")
local Fs = require("fsutil")
local Hash = require("hash")
local Highlights = require("highlights")
local GitHubAPI = require("github_api")

local SyncEngine = {}
SyncEngine.__index = SyncEngine

local logger = Compat.logger()

local function now()
    return os.time()
end

function SyncEngine:new(opts)
    opts = opts or {}
    local obj = {
        config = opts.config,
        api = opts.api,
        auth = opts.auth,
        state_path = opts.state_path,
        settings_dir = opts.settings_dir,
        extra_docs = opts.extra_docs or {},
        json = Compat.json(),
        state = nil,
    }
    return setmetatable(obj, self)
end

function SyncEngine:load_state()
    if self.state then
        return self.state
    end
    local state = {
        files = {},
        metadata = {},
        stats = {},
        last_sync = nil,
        last_result = nil,
        last_error = nil,
        plugin_commit_sha = nil,
        plugin_version = nil,
        last_update_check = nil,
    }
    if self.state_path and Fs.is_file(self.state_path) then
        local raw = Fs.read(self.state_path)
        if raw and raw ~= "" then
            local decoded = self.json.decode(raw)
            if type(decoded) == "table" then
                state.files = decoded.files or {}
                state.metadata = decoded.metadata or {}
                state.stats = decoded.stats or {}
                state.last_sync = decoded.last_sync
                state.last_result = decoded.last_result
                state.last_error = decoded.last_error
                state.plugin_commit_sha = decoded.plugin_commit_sha
                state.plugin_version = decoded.plugin_version
                state.last_update_check = decoded.last_update_check
            end
        end
    end
    self.state = state
    return state
end

function SyncEngine:save_state()
    if not self.state_path then
        return true
    end
    local encoded, err = self.json.encode(self.state or self:load_state())
    if not encoded then
        return nil, err
    end
    return Fs.atomic_write(self.state_path, encoded)
end

function SyncEngine:summary_text(result)
    result = result or {}
    return string.format(
        "Downloaded %d, archived %d, deleted %d, highlights backed up %d, stats backed up %s",
        result.downloaded or 0,
        result.archived or 0,
        result.deleted or 0,
        result.highlights_backed_up or 0,
        result.stats_backed_up and "yes" or "no"
    )
end

local function remote_join(folder, name)
    folder = (folder or ""):gsub("^/+", ""):gsub("/+$", "")
    if folder == "" then
        return name
    end
    return folder .. "/" .. name
end

function SyncEngine.format_repo_error(cfg, err)
    if err == nil then
        return nil
    end
    local msg = tostring(err)
    if not msg:match("^GitHub HTTP 404") then
        return err
    end

    cfg = cfg or {}
    local repo_label = "the configured repository"
    if type(cfg.owner) == "string" and cfg.owner ~= ""
        and type(cfg.repo) == "string" and cfg.repo ~= "" then
        repo_label = cfg.owner .. "/" .. cfg.repo
    end

    if cfg._auth_mode == "device_flow" then
        local install_url = Auth.install_url_for_display(cfg.github_app_client_id)
        return string.format(
            "Repository %s not found (HTTP 404).\n\n"
                .. "Either it does not exist, or the GitHub Sync app is not installed on it yet. "
                .. "Install the app on %s at %s (Only select repositories), "
                .. "or pick an accessible repo via "
                .. "Tools -> GitHub Sync -> Settings -> Account & repository -> Select repository.",
            repo_label,
            repo_label,
            install_url
        )
    end

    return string.format(
        "Repository %s not found (HTTP 404).\n\n"
            .. "Either it does not exist, or your Personal Access Token does not have "
            .. "Contents: Read and write access to it.",
        repo_label
    )
end

function SyncEngine:ensure_api()
    if self.api then
        return self.api
    end
    self.api = GitHubAPI:new(self.config, nil, self.auth)
    return self.api
end

function SyncEngine:local_epub_path(rel)
    return Fs.join(self.config.download_dir, rel)
end

function SyncEngine:backup_book(doc_path, force)
    local loaded, err = Highlights.load_book(doc_path)
    if not loaded then
        -- No sidecar is a successful no-op: there is nothing to lose.
        if err == "no sidecar metadata" then
            return true, "skipped"
        end
        return nil, err
    end
    local state = self:load_state()
    local slug = loaded.slug
    local previous = state.metadata[slug]
    if not force and previous and previous.hash == loaded.hash then
        return true, "unchanged"
    end

    local markdown = Highlights.render_markdown(loaded.extracted, {
        source_file = Fs.basename(doc_path),
        exported_at = os.date("!%Y-%m-%d %H:%M:%S UTC"),
    })
    local md_path = remote_join(self.config.highlights_path, slug .. ".md")
    local meta_path = remote_join(self.config.metadata_path, slug .. ".metadata.lua")
    local api = self:ensure_api()

    local ok, uerr = api:put_text(md_path, markdown, "Back up highlights for " .. slug)
    if not ok then
        return nil, uerr
    end
    ok, uerr = api:put_text(meta_path, loaded.raw, "Back up metadata for " .. slug)
    if not ok then
        return nil, uerr
    end
    state.metadata[slug] = {
        hash = loaded.hash,
        doc_path = doc_path,
        uploaded_at = now(),
    }
    return true, "uploaded"
end

function SyncEngine:collect_docs()
    local docs = Highlights.scan_download_dir(self.config.download_dir)
    local seen = {}
    for i = 1, #docs do
        seen[docs[i]] = true
    end
    for i = 1, #self.extra_docs do
        local path = self.extra_docs[i]
        if path and not seen[path] then
            docs[#docs + 1] = path
            seen[path] = true
        end
    end
    return docs
end

function SyncEngine:backup_highlights(force)
    local docs = self:collect_docs()
    local uploaded = 0
    local errors = {}
    for i = 1, #docs do
        local ok, status = self:backup_book(docs[i], force)
        if not ok then
            errors[#errors + 1] = Fs.basename(docs[i]) .. ": " .. tostring(status)
            logger.warn("GitHub Sync: highlight backup failed", docs[i], status)
        elseif status == "uploaded" then
            uploaded = uploaded + 1
        end
    end
    return uploaded, errors
end

function SyncEngine:backup_stats()
    if not self.settings_dir then
        return false, "settings directory is unknown"
    end
    local path = Fs.join(self.settings_dir, "statistics.sqlite3")
    if not Fs.is_file(path) then
        return false, "statistics.sqlite3 not found"
    end
    local size = Fs.size(path) or 0
    if size > GitHubAPI.MAX_UPLOAD_BYTES then
        return false, "statistics.sqlite3 exceeds GitHub's 100 MB file limit"
    end
    local mtime = Fs.mtime(path)
    local hash = Hash.file(path)
    local state = self:load_state()
    local prev = state.stats or {}
    if prev.hash == hash and prev.size == size and prev.mtime == mtime then
        return false, "unchanged"
    end
    local content, err = Fs.read(path)
    if not content then
        return false, err
    end
    local remote = remote_join(self.config.stats_path, "statistics.sqlite3")
    local ok, uerr = self:ensure_api():put_file(remote, content, "Back up KOReader reading statistics")
    if not ok then
        return false, uerr
    end
    state.stats = {
        hash = hash,
        size = size,
        mtime = mtime,
        uploaded_at = now(),
    }
    return true
end

function SyncEngine:remove_local_book(rel)
    local download_dir = self.config.download_dir
    local epub_path = self:local_epub_path(rel)
    if not Fs.is_within(epub_path, download_dir) then
        return nil, "refusing to delete file outside download_dir"
    end
    if Fs.is_file(epub_path) then
        local ok, err = Fs.remove(epub_path)
        if not ok then
            return nil, err
        end
    end
    local sdr = Highlights.sidecar_dir_for(epub_path)
    if Fs.is_dir(sdr) then
        if not Fs.is_within(sdr, download_dir) then
            return nil, "refusing to delete sidecar outside download_dir"
        end
        local ok, err = Fs.remove_tree(sdr, download_dir)
        if not ok then
            return nil, err
        end
    end
    return true
end

function SyncEngine:archive_remote_path(rel)
    return remote_join(self.config.archive_path or "archive", rel)
end

function SyncEngine:book_is_finished(doc_path)
    local loaded, err = Highlights.load_book(doc_path)
    if not loaded then
        return false, err
    end
    return Highlights.is_finished(loaded.meta, self.config.archive_percent_threshold), loaded
end

function SyncEngine:archive_finished_book(rel, remote)
    local download_dir = self.config.download_dir
    local epub_path = self:local_epub_path(rel)
    if not Fs.is_within(epub_path, download_dir) then
        return nil, "refusing to archive a file outside download_dir"
    end
    if not Fs.is_file(epub_path) then
        return nil, "local EPUB is missing"
    end

    -- a. Highlights/metadata must be on GitHub before anything is moved.
    local backed, berr = self:backup_book(epub_path, true)
    if not backed then
        return nil, "highlight backup failed: " .. tostring(berr)
    end

    local content, rerr = Fs.read(epub_path)
    if not content then
        return nil, rerr
    end
    if #content > GitHubAPI.MAX_UPLOAD_BYTES then
        return nil, "EPUB exceeds GitHub's 100 MB file limit"
    end

    -- b. Copy the EPUB into archive/. put_file looks up an existing SHA.
    local archive_path = self:archive_remote_path(rel)
    local api = self:ensure_api()
    local uploaded, uerr = api:put_file(archive_path, content, "Archive finished book " .. rel)
    if not uploaded then
        return nil, "archive upload failed: " .. tostring(uerr)
    end

    -- c. Only then remove the book from epubs/.
    local remote_epub = remote and remote.path or remote_join(self.config.epubs_path, rel)
    local delete_msg = "Remove archived book from epubs: " .. rel
    local deleted, derr = api:delete_file(remote_epub, delete_msg, remote and remote.sha)
    if not deleted then
        return nil, "remote epubs delete failed: " .. tostring(derr)
    end

    -- d. Local cleanup happens last, after GitHub holds both the archive copy
    --    and the highlights backup.
    local removed, lerr = self:remove_local_book(rel)
    if not removed then
        return nil, "local cleanup failed: " .. tostring(lerr)
    end
    return true
end

function SyncEngine:delete_managed_book(rel)
    local download_dir = self.config.download_dir
    local epub_path = self:local_epub_path(rel)
    if not Fs.is_within(epub_path, download_dir) then
        return nil, "refusing to delete file outside download_dir"
    end

    -- Always back up highlights/metadata before removing a local book.
    local backed, berr = self:backup_book(epub_path, true)
    if not backed then
        return nil, "highlight backup failed: " .. tostring(berr)
    end

    return self:remove_local_book(rel)
end

--- opts.on_progress (optional) receives { stage, current, total, file } tables.
function SyncEngine:sync(opts)
    local report = Compat.progress_reporter(opts and opts.on_progress)
    local result = {
        downloaded = 0,
        archived = 0,
        deleted = 0,
        skipped = 0,
        highlights_backed_up = 0,
        stats_backed_up = false,
        errors = {},
        ok = false,
    }

    local cfg = self.config
    local configured, cerr = Config.is_configured(cfg)
    if not configured then
        result.last_error = cerr
        return result, cerr
    end

    local state = self:load_state()
    local api = self:ensure_api()

    local mkdir_ok, mkdir_err = Fs.mkdir_p(cfg.download_dir)
    if not mkdir_ok then
        result.last_error = mkdir_err
        return result, mkdir_err
    end

    -- 1. List remote EPUBs. Any failure aborts deletes.
    report({ stage = "listing" })
    local remote_files, list_err = api:list_epubs()
    if not remote_files then
        list_err = SyncEngine.format_repo_error(cfg, list_err)
        result.last_error = list_err
        state.last_error = list_err
        state.last_result = "Sync failed: " .. tostring(list_err)
        self:save_state()
        return result, list_err
    end

    local remote_by_rel = {}
    for i = 1, #remote_files do
        remote_by_rel[remote_files[i].rel] = remote_files[i]
    end

    -- 2. Download new or changed EPUBs.
    local to_download = {}
    for i = 1, #remote_files do
        local remote = remote_files[i]
        local dest = self:local_epub_path(remote.rel)
        if not Fs.is_within(dest, cfg.download_dir) then
            result.errors[#result.errors + 1] = "skipping unsafe remote path " .. remote.rel
        else
            local tracked = state.files[remote.rel]
            local unchanged = tracked and tracked.sha == remote.sha and Fs.is_file(dest)
            if unchanged then
                result.skipped = result.skipped + 1
            else
                to_download[#to_download + 1] = { remote = remote, dest = dest }
            end
        end
    end
    for i = 1, #to_download do
        local remote = to_download[i].remote
        report({ stage = "downloading", current = i, total = #to_download, file = remote.rel })
        local ok, derr = api:download_file(remote.path, to_download[i].dest)
        if not ok then
            result.errors[#result.errors + 1] = remote.rel .. ": " .. tostring(derr)
            logger.warn("GitHub Sync: download failed", remote.rel, derr)
        else
            state.files[remote.rel] = {
                sha = remote.sha,
                size = remote.size,
                downloaded_at = now(),
            }
            result.downloaded = result.downloaded + 1
        end
    end

    -- 3. Back up highlights/metadata for books still on the device.
    if cfg.sync_highlights then
        report({ stage = "highlights" })
        local uploaded, herrs = self:backup_highlights(false)
        result.highlights_backed_up = uploaded
        for i = 1, #herrs do
            result.errors[#result.errors + 1] = herrs[i]
        end
    end

    -- 4. Archive finished books: epubs/ -> archive/, then drop the local copy.
    --    Unread and in-progress books stay on the device.
    if cfg.archive_on_read then
        local to_archive = {}
        for rel, remote in pairs(remote_by_rel) do
            local dest = self:local_epub_path(rel)
            if Fs.is_file(dest) then
                local finished = self:book_is_finished(dest)
                if finished then
                    to_archive[#to_archive + 1] = { rel = rel, remote = remote }
                end
            end
        end
        table.sort(to_archive, function(a, b) return a.rel < b.rel end)
        for i = 1, #to_archive do
            local item = to_archive[i]
            report({ stage = "archiving", current = i, total = #to_archive, file = item.rel })
            local ok, aerr = self:archive_finished_book(item.rel, item.remote)
            if not ok then
                result.errors[#result.errors + 1] = "archive " .. item.rel .. ": " .. tostring(aerr)
                logger.warn("GitHub Sync: archive aborted", item.rel, aerr)
            else
                state.files[item.rel] = nil
                remote_by_rel[item.rel] = nil
                result.archived = result.archived + 1
            end
        end
    end

    -- 5. Mirror-delete managed files that disappeared remotely.
    --    Never delete if the remote listing failed (already returned above).
    if cfg.mirror_delete then
        local to_delete = {}
        for rel, _ in pairs(state.files) do
            if not remote_by_rel[rel] then
                to_delete[#to_delete + 1] = rel
            end
        end
        table.sort(to_delete)
        for i = 1, #to_delete do
            local rel = to_delete[i]
            report({ stage = "deleting", current = i, total = #to_delete, file = rel })
            local ok, derr = self:delete_managed_book(rel)
            if not ok then
                result.errors[#result.errors + 1] = "delete " .. rel .. ": " .. tostring(derr)
                logger.warn("GitHub Sync: refused delete", rel, derr)
            else
                state.files[rel] = nil
                result.deleted = result.deleted + 1
            end
        end
    end

    -- 6. Reading stats.
    if cfg.sync_stats then
        report({ stage = "stats" })
        local uploaded, serr = self:backup_stats()
        if uploaded then
            result.stats_backed_up = true
        elseif serr and serr ~= "unchanged" and serr ~= "statistics.sqlite3 not found" then
            result.errors[#result.errors + 1] = "stats: " .. tostring(serr)
        end
    end

    result.ok = #result.errors == 0
    result.summary = self:summary_text(result)
    state.last_sync = now()
    state.last_result = result.summary
    if result.ok then
        state.last_error = nil
    else
        state.last_error = table.concat(result.errors, "; ")
        result.last_error = state.last_error
    end
    self:save_state()
    return result
end

function SyncEngine:test_connection()
    local configured, cerr = Config.is_configured(self.config)
    if not configured then
        return nil, cerr
    end
    local info, err = self:ensure_api():test_connection()
    if not info then
        return nil, SyncEngine.format_repo_error(self.config, err)
    end
    return info
end

return SyncEngine
