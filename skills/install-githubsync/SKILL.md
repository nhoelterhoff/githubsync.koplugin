---
name: install-githubsync
description: Step-by-step playbook for AI agents to install and configure githubsync.koplugin on a user's KOReader e-reader (Kindle, Kobo, PocketBook, or Android), then connect newsletters, X bookmarks and RSS feeds and schedule a daily edition in Grok Bot, Claude Code, Codex, Langdock or GitHub Actions.
---

# Install `githubsync.koplugin` for KOReader

Follow these steps to set up a user's GitHub reading repository, install `githubsync.koplugin` on their e-reader, and verify the first sync.

**Default recommended auth path:** **GitHub App Device Flow** (**Tools → GitHub Sync → Sign in with GitHub**). No Personal Access Token (PAT) needs to be created or copied over USB, and tokens refresh silently in the background. You can still prefill `githubsync_config.lua` with `owner`, `repo`, `branch`, and preferences while omitting `token`.

## Step 1: Create or scaffold the user's private GitHub reading repository (optional for existing repos)

Ask the user for their GitHub username and desired repository name (for example `<user>/kindle-reading` or `<user>/koreader-library`).

- **If the user does not have a reading repo yet (or has an empty repo with no initial commit):** offer to create and initialize a **private** repository (via `gh repo create --private`, GitHub API, or `git init` + push) with:
  - A short `README.md` explaining the folder layout and where to drop `.epub` files.
  - The standard folder structure so `main` has an initial commit and the layout is immediately clear:

    ```text
    epubs/.gitkeep         active books to sync to the reader
    archive/.gitkeep       finished books moved off the active shelf
    highlights/.gitkeep    Markdown highlight exports
    notes/.gitkeep         Highlights and notes, one Markdown file per book
    metadata/.gitkeep      raw KOReader sidecar backups
    stats/.gitkeep         statistics.sqlite3 backups
    ```

- **If the repository is already initialized:** scaffolding is optional — the plugin automatically creates `archive/`, `highlights/`, `metadata/`, `notes/`, and `stats/` on first write. Only `epubs/` (with at least one `.epub` to test) is needed to start syncing.

## Step 2: Import existing books & docs (optional)

Ask the user where they currently keep their books or documents — for example:
- A local folder (e.g. `~/Books`, `~/Downloads`)
- A Calibre library
- iCloud Drive / Google Drive / Dropbox
- Existing files already on the connected e-reader

Offer to copy and commit supported files (`.epub`, `.pdf`, `.mobi`, `.azw3`, `.cbz`, etc.) into `epubs/` in their reading repository so their library is ready on first sync.

- **Confirm the exact list of files** with the user before copying or pushing anything to GitHub.
- **Privacy reminder:** confirm the reading repository is **private** if importing copyrighted books or personal documents.
- **Size limits:** respect GitHub's **100 MB per-file limit** and warn the user about any large files (e.g. > 50 MB) before committing.
- Note that `githubsync.koplugin` currently syncs `.epub` files from `epubs/` automatically; other formats can still be stored in the repo or converted (e.g. via Calibre) if the user wants them synced.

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

## Step 5: Unzip the plugin and optionally prefill `githubsync_config.lua`

1. Extract `githubsync.koplugin.zip` into the device's KOReader `plugins/` folder so that `<plugins>/githubsync.koplugin/_meta.lua` and `<plugins>/githubsync.koplugin/main.lua` exist:

   ```sh
   unzip -o /tmp/githubsync.koplugin.zip -d "<PLUGINS_DIR>"
   ```

2. **Recommended — Prefilled preferences with Device Flow (no PAT needed):**
   Offer to write `githubsync_config.lua` into KOReader's `settings/` folder (preferred, so it stays separate from plugin files) with `owner`, `repo`, `branch`, and any preferences the user wants — **leaving `token` omitted or empty**:

   ```lua
   return {
       owner = "<github-username>",
       repo = "<reading-repo-name>",
       branch = "main",

       -- Optional preferences (adjust or omit to use defaults):
       epubs_path = "epubs",
       archive_path = "archive",
       -- download_dir = "/mnt/us/documents/Daily",
       archive_on_read = true,
       archive_percent_threshold = 0.95,
       mirror_delete = true,
       sync_highlights = true,
       sync_notes = true,
       auto_sync_notes = true,
       sync_stats = true,
       auto_sync = true,
       min_sync_interval_sec = 1800,
       auto_update = true,
       update_channel = "releases",
   }
   ```

   When the user signs in via **Tools → GitHub Sync → Sign in with GitHub** on the e-reader, the OAuth token is saved to `githubsync_auth.json` and immediately merged with these prefilled `owner`/`repo` and preferences (no need to pick the repo again on e-ink, though they can still switch anytime via **Settings → Account & repository → Select repository**).

   *(You can also skip `githubsync_config.lua` completely for a pure zero-USB-config setup — the user will simply pick their repository on the e-reader right after signing in.)*

3. **Optional advanced/manual fallback — Fine-grained PAT:**
   If the user prefers a fine-grained Personal Access Token instead of GitHub App Device Flow:
   - Guide them to `https://github.com/settings/personal-access-tokens/new`
   - **Repository access:** **Only select repositories** → choose *only* the reading repository.
   - **Permissions → Repository permissions:** **Contents: Read and write**.
   - Add `token = "<fine-grained-pat>"` to `githubsync_config.lua`. A non-empty `token` in `githubsync_config.lua` always takes precedence over Device Flow.

   **Security rules for the agent:**
   - Never echo, print, log, or commit the user's token.
   - Never write `githubsync_config.lua` or `githubsync_auth.json` inside a git-tracked directory or commit them.

4. Remove `/tmp/githubsync.koplugin.zip` once installed.

5. **macOS only:** FAT32 USB volumes may get AppleDouble `._*` sidecar files. Clean them up before ejecting:

   ```sh
   find "<PLUGINS_DIR>/githubsync.koplugin" -name '._*' -delete
   rm -f "<SETTINGS_DIR>/._githubsync_config.lua"
   ```

## Step 6: Eject, install the GitHub App on the reading repo, sign in, and verify

1. Safely eject the e-reader (`diskutil eject /Volumes/...` on macOS, `umount` on Linux, or Safely Remove Hardware on Windows).
2. Restart KOReader fully.
3. *(Device Flow — recommended)* **Install the GitHub App on `<owner>/<repo>`** (required for private repositories):
   - Open [https://github.com/apps/koreader-github-sync](https://github.com/apps/koreader-github-sync) (or [https://github.com/apps/koreader-github-sync/installations/new](https://github.com/apps/koreader-github-sync/installations/new)) in a browser.
   - Click **Install** → **Only select repositories** → select `<owner>/<repo>` (this grants **Contents: Read and write** on that repo only).
   - Without this repository installation, GitHub returns `HTTP 404` on private repos even after Device Flow sign-in succeeds.
4. *(Device Flow — recommended)* On the e-reader, open **Tools → GitHub Sync → Sign in with GitHub**:
   - Scan the QR code (or visit `github.com/login/device` on a phone/computer) and enter the shown code.
   - Authorize the GitHub App.
   - If `owner`/`repo` were prefilled in `githubsync_config.lua`, the plugin uses them immediately; otherwise pick `<owner>/<repo>` in the on-device repository picker.
5. Run **Tools → GitHub Sync → Settings → Diagnostics → Test connection** to confirm access.
6. Run **Tools → GitHub Sync → Sync now** to verify the first sync.
7. Tell the user where synced EPUBs land and when auto-sync runs:
   - **Default download folder:** `documents/Daily` on Kindle (`/mnt/us/documents/Daily`), `Daily` on Kobo, `Books/Daily` on PocketBook and Android. Change it via **Tools → GitHub Sync → Settings → Set download folder**.
   - **Auto-sync:** runs when the device wakes, connects to Wi-Fi, or closes a book. It does not run while the device is asleep, and waits at least 30 minutes between syncs by default.
   - **Highlights & notes:** each book's highlights and notes land in `notes/<book>.md` a few seconds after saving one, or once Wi-Fi is back. To verify, highlight a sentence in a synced book, wait about 10 seconds, and check `notes/` on GitHub. This needs **Contents: Read and write**. Turn it off via **Settings → Sync highlights & notes** or **Auto-sync notes on save**.
   - **One-tap sync gesture (optional):** open **Top menu → Taps and gestures → Gesture manager**, choose a corner tap or swipe, and assign **General → GitHub Sync: Sync now**.

### Recommended KOReader Wi-Fi settings for hands-free Auto-sync

Walk the user through these after the first successful sync.

KOReader drops Wi-Fi when the device sleeps and, by default, leaves it off on wake. Auto-sync never turns Wi-Fi on itself, so it sees the device as offline until Wi-Fi is back. Two settings under **Top menu → ⚙️ (Settings) → Network** fix that:

1. **Restore Wi-Fi connection on resume** → **On**. KOReader reconnects on wake and Auto-sync runs by itself. This only works if Wi-Fi was on when you last used KOReader and you did not turn it off by hand. To save battery, also turn on **Disable Wi-Fi connection when inactive**, which switches Wi-Fi off after about 5 minutes or more without network activity (KOReader warns that this is unreliable on Kindle).
2. **Action when Wi-Fi is off** → **Turn on** (instead of **Prompt**). **Sync now** then connects without the "Do you want to turn on Wi-Fi?" dialog.

Labels are from KOReader v2026.07.1 and vary slightly between versions. Entries your device does not support are hidden; **Restore Wi-Fi connection on resume** exists on Kindle and Kobo, not on Android or PocketBook.

## Convert articles & documents to EPUB (`scripts/to_epub.py`)

This skill bundles a standalone EPUB 3 converter at `scripts/to_epub.py` so you can turn web articles, newsletters, HTML, Markdown, or plain text into clean e-ink EPUBs and drop them straight into `epubs/` in the user's reading repo — both during initial setup (to seed a first book) and for ongoing reading pipelines.

Every generated EPUB uses crisp monochrome newspaper/editorial CSS, includes both EPUB 3 `nav.xhtml` and EPUB 2 `toc.ncx` navigation, and automatically generates a high-contrast black-and-white e-ink cover (pure-Python SVG out of the box, or grayscale PNG when Pillow is installed; pass `--no-cover` to omit).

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

### Newspaper Daily Edition bundle (`--newspaper`)

Compile multiple articles (URLs, local files, or `--manifest`) into a single dated newspaper-style Daily Edition EPUB with a broadsheet front-page cover, clickable Front Page index, per-story headers & reading-time badges, and chapter ticks on KOReader's bottom progress bar for every story:

```sh
python3 scripts/to_epub.py convert \
  https://example.com/lead-story \
  ./essay.md \
  ./newsletter.html \
  --newspaper \
  --title "The Daily Edition" \
  --date 2026-12-25 \
  --out /path/to/reading-repo/epubs
```

You can also pass `--newspaper` (with optional `--title`, `--date`, `--no-cover`) to `prepare` to deduplicate a manifest and bundle all new articles into a single Daily Edition EPUB while still recording each individual story in `sent.json`.

### Automated / recurring reading pipelines (`state`, `prepare`, `record`)

For recurring jobs (e.g., syncing bookmarks, RSS items, or newsletters without duplicates), use the stateful pipeline subcommands with `--state-file` (default `./sent.json`) and `--out-dir` (default `./out`):

```sh
# 1. Inspect previously delivered URLs and IDs for fast early-exit scanning
python3 scripts/to_epub.py state --state-file ./sent.json

# 2. Deduplicate a JSON manifest (items of kind "url", "content", or "epub") and build EPUBs
#    Add --newspaper to bundle all new articles into one dated Daily Edition EPUB.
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

### RSS / Atom feeds (`--rss`, `fetch-rss`)

`convert` and `prepare` accept `--rss <feed>` (repeatable), and manifests accept `{"kind": "rss", "url": "<feed>"}` items:

```sh
python3 scripts/to_epub.py prepare --rss https://example.com/feed.xml --state-file ./sent.json --out-dir ./out \
  --newspaper --since-hours 48
```

`fetch-rss <feed>... --out manifest.json` writes new entries to a manifest instead, so they can be combined with other sources.

## Connect sources and schedule the daily routine

Once **Sync now** works, offer the user a daily edition built from their own sources. Follow [`references/sources-and-routine.md`](references/sources-and-routine.md):

1. Keep `feeds.json` and `sent.json` in the root of the private reading repository. Without a saved `sent.json`, every run delivers the same stories again.
2. Connect and test each source: email newsletters, X bookmarks and threads, RSS feeds (section 2).
3. Fill in the routine prompt (section 4) with the **KOReader** delivery line. The branch must be the one the plugin syncs.
4. Create one schedule in the user's agent (section 5), or use GitHub Actions for feeds only (section 6).
5. Run it twice by hand. The first run adds an edition and the second reports no new stories. Then run **Sync now** on the reader, and check the first scheduled run.

If the user has a stock Kindle without KOReader, use the `setup-kindle-email` skill instead.

## Recommended KOReader Setup & Companion Plugins

Share these optional enhancements with the user once syncing works:

- **[Project: Title](https://github.com/joshuacant/ProjectTitle)** — cover-grid newsstand UI for KOReader's File Browser; pairs cleanly with the monochrome article and Daily Edition covers generated by `to_epub.py`.
- **[KOAssistant](https://github.com/zeeyado/koassistant.koplugin)** — highlight text in any book or article for AI explanations, translations, and follow-up questions.
- **Built-in KOReader features:**
  - **2-column landscape mode** for a broadsheet newspaper layout on larger screens.
  - **Reading Statistics** (automatically backed up to `stats/statistics.sqlite3`).
  - **Long-press Wikipedia & offline dictionary lookups**.
  - **Gesture Manager** — bind a corner tap or swipe to **GitHub Sync: Sync now**.
  - **News Downloader** for on-device RSS/Atom feeds.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| **GitHub Sync** missing from **Tools** menu | Wrong folder nesting (e.g. `plugins/githubsync.koplugin/githubsync.koplugin/`) | Ensure `<plugins>/githubsync.koplugin/_meta.lua` exists and restart KOReader. |
| Sync skipped or fails immediately | Device Wi-Fi is off | Turn on Wi-Fi on the e-reader and run **Tools → GitHub Sync → Sync now**. To avoid this, apply the recommended Wi-Fi settings in Step 6. |
| No repositories shown in **Select repository** | GitHub App not installed on the reading repo | Open [https://github.com/apps/koreader-github-sync](https://github.com/apps/koreader-github-sync) → **Install** → **Only select repositories** → `<owner>/<repo>`, then retry **Select repository**. |
| `404 Not Found` on a private repo | GitHub App is not installed on `<owner>/<repo>` yet (Device Flow), PAT lacks access, or `owner`/`repo` has a typo | For Device Flow, install the app on `<owner>/<repo>` at [https://github.com/apps/koreader-github-sync](https://github.com/apps/koreader-github-sync) (**Only select repositories**). For PAT, verify the token has **Contents: Read and write** on `<owner>/<repo>`. |
| `403 Forbidden` when uploading notes or highlights, or archiving | Token only has read-only access | Ensure the GitHub App or fine-grained PAT has **Contents: Read and write**. After changing a GitHub App, accept the new permission on its installation page and sign in again on the device. Then run **Sync now**, which also re-enables auto-sync of notes. |
| Config changes not picked up | KOReader cached the old config | Run **Tools → GitHub Sync → Settings → Diagnostics → Reload config file** or restart KOReader. |
