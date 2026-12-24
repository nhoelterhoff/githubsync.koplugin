---
name: install-githubsync
description: Step-by-step playbook for AI agents to install and configure githubsync.koplugin on a user's KOReader e-reader (Kindle, Kobo, PocketBook, or Android).
---

# Install `githubsync.koplugin` for KOReader

Follow these steps to set up a user's GitHub reading repository, install `githubsync.koplugin` on their e-reader, and verify the first sync.

## Step 1: Create the user's private GitHub reading repository

Ask the user for their GitHub username and desired repository name (for example `<user>/kindle-reading` or `<user>/koreader-library`), then create a **private** repository (via `gh repo create` if authenticated, or guide them to create it on GitHub) with these top-level folders:

```text
epubs/         active books to sync to the reader
archive/       finished books moved off the active shelf
highlights/    Markdown highlight exports
metadata/      raw KOReader sidecar backups
stats/         statistics.sqlite3 backups
```

If creating the folders via git, add a `.gitkeep` in each folder (or let the plugin create `archive/`, `highlights/`, `metadata/`, and `stats/` automatically on first sync, while creating `epubs/` with at least one `.epub` to test).

## Step 2: Create a least-privilege fine-grained PAT

Guide the user to create a fine-grained Personal Access Token at:
`https://github.com/settings/personal-access-tokens/new`

- **Repository access**: **Only select repositories** → choose *only* the reading repository created in Step 1.
- **Permissions → Repository permissions**: **Contents: Read and write** (no other permissions needed).
- **Expiration**: choose an expiration date the user is comfortable rotating.

**Security rules for the agent:**
- Never echo, print, log, or commit the user's token.
- Never write `githubsync_config.lua` inside a git-tracked directory or commit it.

## Step 3: Download the latest release zip

Download `githubsync.koplugin.zip` from the latest GitHub Release:

```sh
curl -fL \
  https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest/download/githubsync.koplugin.zip \
  -o /tmp/githubsync.koplugin.zip
```

(Or download it from `https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest`.)

## Step 4: Detect the connected e-reader over USB

Ask the user to connect their e-reader via USB, then check common mount points:

| OS | Typical mount paths |
| --- | --- |
| macOS | `/Volumes/Kindle`, `/Volumes/KOBOeReader`, `/Volumes/PB*` |
| Linux | `/media/$USER/Kindle`, `/media/$USER/KOBOeReader`, `/run/media/$USER/...` |
| Windows | Drive letter (e.g. `D:\`, `E:\`) |

Target KOReader paths on the device:

| Device | Plugins folder | Settings folder (preferred for config) |
| --- | --- | --- |
| Kindle | `<device>/koreader/plugins/` | `<device>/koreader/settings/` |
| Kobo | `<device>/.adds/koreader/plugins/` | `<device>/.adds/koreader/settings/` |
| PocketBook | `<device>/applications/koreader/plugins/` | `<device>/applications/koreader/settings/` |
| Android | `/sdcard/koreader/plugins/` | `/sdcard/koreader/settings/` |

If the e-reader is not connected yet, give the user the exact target paths for their device.

## Step 5: Unzip the plugin and write `githubsync_config.lua`

1. Extract `githubsync.koplugin.zip` into the device's KOReader `plugins/` folder so that `<plugins>/githubsync.koplugin/_meta.lua` and `<plugins>/githubsync.koplugin/main.lua` exist:

   ```sh
   unzip -o /tmp/githubsync.koplugin.zip -d "<PLUGINS_DIR>"
   ```

2. Write `githubsync_config.lua` into KOReader's `settings/` folder (preferred, so it stays separate from plugin files) or into `<PLUGINS_DIR>/githubsync.koplugin/githubsync_config.lua`:

   ```lua
   return {
       owner = "<github-username>",
       repo = "<reading-repo-name>",
       branch = "main",
       token = "<fine-grained-pat>",

       auto_update = true,
       update_channel = "releases",

       archive_on_read = true,
       archive_path = "archive",
   }
   ```

3. Remove `/tmp/githubsync.koplugin.zip` once installed.

## Step 6: Eject, restart KOReader, and verify

1. Safely eject the e-reader (`diskutil eject /Volumes/...` on macOS, `umount` on Linux, or Safely Remove Hardware on Windows).
2. Restart KOReader fully.
3. On the device, open **Tools → GitHub Sync → Test connection** to confirm the token and repository.
4. Run **Tools → GitHub Sync → Sync now** to verify the first sync.

## Convert articles & documents to EPUB (`scripts/to_epub.py`)

This skill bundles a standalone EPUB 3 converter at `scripts/to_epub.py` so you can turn web articles, newsletters, HTML, Markdown, or plain text into clean e-ink EPUBs and drop them straight into `epubs/` in the user's reading repo — both during initial setup (to seed a first book) and for ongoing reading pipelines.

Install its Python dependencies once:

```sh
pip install -r scripts/requirements.txt
```

### Direct conversion (`convert`)

Convert one or more web URLs or local files (`.html`, `.htm`, `.md`, `.txt`, or existing `.epub` passthrough) directly into the reading repo's `epubs/` directory:

```sh
python3 scripts/to_epub.py convert \
  https://example.com/long-article \
  ./notes.md \
  ./newsletter.html \
  --out /path/to/reading-repo/epubs
```

Then commit and push `epubs/` so KOReader picks them up on the next sync.

### Automated / recurring reading pipelines (`state`, `prepare`, `record`)

For recurring jobs (e.g., syncing bookmarks, RSS items, or newsletters without duplicates), use the stateful pipeline subcommands with `--state-file` (default `./sent.json`) and `--out-dir` (default `./out`):

```sh
# 1. Inspect previously delivered URLs and IDs for fast early-exit scanning
python3 scripts/to_epub.py state --state-file ./sent.json

# 2. Deduplicate a JSON manifest (items of kind "url", "content", or "epub") and build EPUBs
python3 scripts/to_epub.py prepare \
  --manifest ./manifest.json \
  --state-file ./sent.json \
  --out-dir /path/to/reading-repo/epubs

# 3. After committing/pushing the generated EPUBs, record them idempotently
python3 scripts/to_epub.py record \
  --prepared /path/to/reading-repo/epubs/prepared.json \
  --state-file ./sent.json \
  --tz UTC
```

Remove `prepared.json` from `epubs/` (or write `--out-dir` to a staging directory and copy only `*.epub` into `epubs/`) so only `.epub` files are committed to the reading repo.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| **GitHub Sync** missing from **Tools** menu | Wrong folder nesting (e.g. `plugins/githubsync.koplugin/githubsync.koplugin/`) | Ensure `<plugins>/githubsync.koplugin/_meta.lua` exists and restart KOReader. |
| Sync skipped or fails immediately | Device Wi-Fi is off | Turn on Wi-Fi on the e-reader and run **Tools → GitHub Sync → Sync now**. |
| `404 Not Found` on a private repo | Token is not scoped to the repo, or `owner`/`repo` has a typo | Check `owner`/`repo` in `githubsync_config.lua` and verify the fine-grained PAT includes that exact repository. |
| `403 Forbidden` when uploading highlights or archiving | Token only has read-only access | Update the fine-grained PAT to grant **Contents: Read and write** and update `githubsync_config.lua`. |
| Config changes not picked up | KOReader cached the old config | Run **Tools → GitHub Sync → Settings → Reload config file** or restart KOReader. |
