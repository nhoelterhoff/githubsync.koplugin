--[[--
GitHub Sync configuration template.

Zero-USB quickstart (recommended):
  You do not need this file to sign in! Install githubsync.koplugin, restart
  KOReader, and open:
    Tools → GitHub Sync → Sign in with GitHub
  The plugin uses GitHub App Device Flow (with automatic silent token refresh)
  and lets you pick your reading repository directly on the e-reader.

Optional prefilled config (or manual PAT fallback):
  Copy this file to one of:
    * koreader/settings/githubsync_config.lua     (preferred)
    * koreader/plugins/githubsync.koplugin/githubsync_config.lua

  You can prefill owner, repo, branch, and preferences here while omitting
  `token` (or leaving it empty) so Device Flow supplies the OAuth token without
  needing a PAT. Or set `token` to a fine-grained PAT to override Device Flow:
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

    -- Optional fine-grained personal access token.
    -- Omit or leave empty to authenticate via Tools → GitHub Sync → Sign in with GitHub.
    -- When set, this token takes precedence over Device Flow auth.
    token = "",

    -- HTTPS certificates are checked against KOReader's CA bundle. If sync
    -- reports a certificate error, check the device's date and time first.
    -- Setting this to false exposes your token and plugin updates to anyone
    -- who can intercept the network.
    -- tls_verify = true,

    -- Optional GitHub App Client ID override for self-hosted GitHub Apps.
    -- Leave empty to use the built-in public githubsync.koplugin GitHub App.
    -- github_app_client_id = "Iv23li...",

    -- Folders inside the repository.
    epubs_path = "epubs",
    highlights_path = "highlights",
    metadata_path = "metadata",
    stats_path = "stats",
    archive_path = "archive",
    notes_path = "notes",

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
    sync_progress = false, -- Opt in to per-device EPUB positions in metadata/progress/.

    -- Keep one Markdown file per book with highlights and notes in notes_path.
    sync_notes = true,

    -- Push that file a few seconds after a highlight or note is saved, if the
    -- device is already online. Otherwise it waits for Wi-Fi or the next sync.
    auto_sync_notes = true,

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
