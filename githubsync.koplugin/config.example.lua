--[[--
GitHub Sync configuration template.

Copy this file to one of:
  * koreader/settings/githubsync_config.lua     (preferred)
  * koreader/plugins/githubsync.koplugin/githubsync_config.lua

Edit it on a computer, then copy it to the device. Do not type the token
on the e-reader keyboard.

Create a fine-grained personal access token scoped to this one repository:
  GitHub → Settings → Developer settings → Fine-grained tokens
  Repository access: only the sync repository
  Permissions: Contents = Read and write
]]

return {
    -- GitHub user or organization that owns the repository.
    owner = "your-github-username",

    -- Repository name, without the .git suffix.
    repo = "koreader-library",

    -- Branch to read EPUBs from and write metadata to.
    branch = "main",

    -- Fine-grained personal access token. Keep this file private.
    token = "github_pat_xxx",

    -- Folders inside the repository.
    epubs_path = "epubs",
    highlights_path = "highlights",
    metadata_path = "metadata",
    stats_path = "stats",
    archive_path = "archive",

    -- Where downloaded EPUBs are stored on the device.
    -- Leave unset to use a platform default:
    --   Kindle:     /mnt/us/documents/Daily
    --   Kobo:       /mnt/onboard/Daily
    --   PocketBook: /mnt/ext1/Books/Daily
    --   Android:    /sdcard/Books/Daily
    -- download_dir = "/mnt/us/documents/Daily",

    -- After a book is finished, copy it from epubs/ to archive/ on GitHub,
    -- then remove the local copy. Unread and in-progress books stay put.
    archive_on_read = true,

    -- A book counts as finished when summary.status == "complete", or when
    -- percent_finished is at least this value (0.95 = 95%).
    archive_percent_threshold = 0.95,

    -- If an EPUB disappears from the remote epubs folder (archived on another
    -- device, or moved by hand), back up local highlights/metadata and then
    -- remove the local copy.
    mirror_delete = true,

    -- Upload Markdown highlights and raw metadata sidecars.
    sync_highlights = true,

    -- Upload KOReader's statistics.sqlite3 when it changes.
    sync_stats = true,

    -- Sync automatically on Wi-Fi connect, resume, and book close.
    auto_sync = true,

    -- Minimum seconds between automatic syncs. Wake events are ignored
    -- until this interval has passed.
    min_sync_interval_sec = 1800,

    -- Automatically check for plugin updates during sync.
    auto_update = true,

    -- Plugin update channel:
    --   "releases" (default): track the latest published GitHub Release tag
    --   "main": track the latest commit on plugin_branch (bleeding-edge)
    update_channel = "releases",

    -- GitHub repository and branch used for plugin self-updates.
    -- Point this at your own fork if you maintain a custom version.
    plugin_repo = "nhoelterhoff/githubsync.koplugin",
    plugin_branch = "main",
}
