# GitHub Sync for KOReader

[![CI](https://github.com/nhoelterhoff/githubsync.koplugin/actions/workflows/ci.yml/badge.svg)](https://github.com/nhoelterhoff/githubsync.koplugin/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/nhoelterhoff/githubsync.koplugin)](https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Sync EPUBs and reading metadata with a GitHub repository you own. No self-hosted server is required: the plugin talks to the GitHub API from the reader.

It is meant to be reused. Point it at your own private or public repo, drop books into `epubs/`, and let KOReader keep a local folder in sync.

## Screenshots

These are not photos or captures of an e-reader. They are screenshots from the official KOReader v2026.07.1 **Linux build**, run headless at 758×1024 against a local mock of the GitHub API, showing the [sample edition](#sample-edition). Fonts and layout can differ on your device.

| Downloaded after **Sync now** | **Tools → GitHub Sync** |
| --- | --- |
| <img src="docs/images/synced-library.png" width="360" alt="KOReader file browser listing the downloaded sample Daily Edition"> | <img src="docs/images/menu.png" width="360" alt="GitHub Sync menu with Sync now, Check for plugin update and Settings"> |

| Settings (page 1) | Sample cover | Front page |
| --- | --- | --- |
| <img src="docs/images/settings.png" width="240" alt="GitHub Sync settings with sync and backup toggles"> | <img src="docs/images/sample-cover.png" width="240" alt="Generated newspaper cover of the sample edition"> | <img src="docs/images/sample-front-page.png" width="240" alt="Front page with an editor's note and three stories"> |

**Signing in** (same Linux build; `ABCD-1234` is an example code, not a real one, and nothing was sent to GitHub):

| Code dialog | After **Show QR code** |
| --- | --- |
| <img src="docs/images/signin-code.png" width="360" alt="Sign in with GitHub dialog showing an example code"> | <img src="docs/images/signin-qr.png" width="360" alt="Large QR code for github.com/login/device over the sign-in dialog"> |

## Sample edition

[`docs/samples/daily-edition-sample.epub`](docs/samples/daily-edition-sample.epub) is a three-story Daily Edition with original placeholder text. Copy it into your repository's `epubs/` folder to try a first sync. To rebuild it from [`docs/samples/source/`](docs/samples/source/) (install the converter's requirements and Pillow first, for the PNG cover):

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  docs/samples/source/welcome.md docs/samples/source/notes.md docs/samples/source/evening.md \
  --newspaper --title "The Daily Edition" --date 2026-12-26 --issue-number 1 \
  --source "Sample content" --author "githubsync.koplugin" --no-images \
  --editors-note "A sample issue with original text. It contains no real news and no personal data." \
  --out ./out
```

## What it does

- Downloads new or changed `.epub` files from your repository into a local folder.
- Skips files whose Git blob SHA has not changed.
- Backs up highlights, bookmarks, and progress as Markdown plus the raw KOReader sidecar.
- Keeps one clean Markdown file per book with your highlights and notes in `notes/`, pushed a few seconds after you save one.
- Uploads `statistics.sqlite3` when reading stats change.
- Archives finished books from `epubs/` to `archive/` instead of deleting them.
- Optionally mirrors remote removals: if a book disappears from `epubs/`, the local copy is removed only after its highlights are backed up.
- Signs in directly on the e-reader with **GitHub App Device Flow** (scannable QR code, automatic silent token refresh, and an in-KOReader repository picker) — or optionally uses a manual fine-grained PAT in `githubsync_config.lua`.
- Automatically updates the plugin from GitHub on sync, validating every `.lua` file with `loadfile()` before swapping files and never touching `githubsync_config.lua` or `githubsync_auth.json`.

Unread and in-progress books stay on the device for as long as they remain in `epubs/` on GitHub.

## Install with an AI agent

Paste this repository URL into Cursor, Claude Code, Codex, or Grok Bot with:

> Install and configure `https://github.com/nhoelterhoff/githubsync.koplugin` on my e-reader following `skills/install-githubsync/SKILL.md`.

Agents automatically pick up [AGENTS.md](AGENTS.md) and [skills/install-githubsync/SKILL.md](skills/install-githubsync/SKILL.md) to guide you through creating/scaffolding the private reading repo, optionally importing existing books, downloading the latest release, optionally prefilling `githubsync_config.lua` preferences (without needing a PAT), and signing in on the device with **Sign in with GitHub**.

## Quickstart (zero-USB config via Sign in with GitHub)

1. **Create a private reading repository on GitHub**
   - Create a GitHub repository (private if your books should stay private).
   - Add an `epubs/` folder with at least one `.epub` (the plugin creates `archive/`, `highlights/`, `metadata/`, `notes/`, and `stats/` automatically on first write):

     ```
     epubs/         books you want on the reader
     archive/       finished books moved off the active shelf
     highlights/    Markdown exports
     metadata/      raw KOReader sidecar backups
     notes/         your highlights and notes, one Markdown file per book
     stats/         statistics.sqlite3
     ```

2. **Install the plugin on your e-reader**
   - Download `githubsync.koplugin.zip` from the [latest GitHub Release](https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest) and extract `githubsync.koplugin/` into KOReader's `plugins` folder.
   - Restart KOReader.

3. **Install the GitHub App on your reading repository**
   - Open [https://github.com/apps/koreader-github-sync](https://github.com/apps/koreader-github-sync) (or [install directly](https://github.com/apps/koreader-github-sync/installations/new)), choose **Only select repositories**, and select `<owner>/<repo>`.
   - This grants the app **Contents: Read and write** access to your reading repository (GitHub returns `404 Not Found` on private repos until the app is installed on them).

4. **Sign in and pick your repository on the e-reader**
   - Open **Tools → GitHub Sync → Sign in with GitHub**.
   - Scan the QR code (or open `github.com/login/device` on your phone/computer), enter the shown code, and authorize the app.
   - Once authorized, pick `<owner>/<repo>` directly in KOReader (unless you already prefilled `owner`/`repo` in `githubsync_config.lua`).
   - Tokens refresh silently in the background (`githubsync_auth.json`) — no PAT or USB config editing required.

### Alternative: manual PAT or prefilled `githubsync_config.lua`

- **Prefilled preferences + Device Flow:** Copy `config.example.lua` to `settings/githubsync_config.lua`, set `owner`, `repo`, `branch`, and any preferences (`min_sync_interval_sec`, `archive_on_read`, `download_dir`, etc.), and leave `token` empty/omitted. Then run **Sign in with GitHub** on the e-reader — it supplies the OAuth token automatically and uses your prefilled repository without prompting you to pick it again.
- **Manual fine-grained PAT:** Create a [fine-grained personal access token](https://github.com/settings/personal-access-tokens) scoped to your reading repository with **Contents: Read and write**, set `token = "github_pat_..."` in `githubsync_config.lua`, and copy it to KOReader's `settings` folder (preferred) or plugin folder. A manual PAT always takes precedence over Device Flow auth.

## Install paths

| Device | Plugin folder | Settings folder |
| --- | --- | --- |
| Kindle | `/mnt/us/koreader/plugins/` | `/mnt/us/koreader/settings/` |
| Kobo | `/mnt/onboard/.adds/koreader/plugins/` | `/mnt/onboard/.adds/koreader/settings/` |
| PocketBook | `/mnt/ext1/applications/koreader/plugins/` | `/mnt/ext1/applications/koreader/settings/` |
| Android | `koreader/plugins/` in internal storage | `koreader/settings/` |

Default download folders:

| Device | Default `download_dir` |
| --- | --- |
| Kindle | `/mnt/us/documents/Daily` |
| Kobo | `/mnt/onboard/Daily` |
| PocketBook | `/mnt/ext1/Books/Daily` |
| Android | `/sdcard/Books/Daily` |

Override `download_dir` in the config file or from **Tools → GitHub Sync → Settings → Set download folder**.

## Repository layout and the archive workflow

Put new books in `epubs/`. The plugin mirrors that folder onto the device.

When you finish a book, KOReader writes that fact into the book's `.sdr/metadata.epub.lua` sidecar:

- `summary.status == "complete"`, or
- `percent_finished >= archive_percent_threshold` (default `0.95`)

On the next sync, if `archive_on_read` is enabled (the default), the plugin:

1. Uploads the Markdown highlight export to `highlights/` and the raw sidecar to `metadata/`.
2. Copies the EPUB to `archive/<filename>` on GitHub.
3. Deletes `epubs/<filename>` on GitHub only after both backups succeed.
4. Removes the local EPUB and its `.sdr` folder only after the remote delete succeeds.

If any of those steps fails, that book is left untouched so nothing is lost. The next successful sync retries the archive.

`mirror_delete` (default `true`) covers the other direction: if a file is already gone from `epubs/` — archived by another device, or moved by hand — the plugin backs up local highlights and metadata, then removes the local copy.

To keep a finished book on the reader, set `archive_on_read = false` or turn off **Archive finished books** in the Settings menu.

## Highlights & notes (`notes/`)

Every book with at least one highlight or note gets one Markdown file, named after the EPUB: `epubs/2026-12-25 — The Daily Edition.epub` becomes `notes/2026-12-25 — The Daily Edition.md`. Subfolders are kept. Watch the folder with a script, an agent, or a GitHub Action (`on: push: paths: ["notes/**"]`).

```markdown
# Atomic Habits

- **Author:** James Clear
- **File:** Atomic Habits.epub

## The Fundamentals · Page 189 · 2025-01-30 16:52:58

> You do not rise to the level of your goals. You fall to the level of your systems.

**Note:** Remember this on hard days.
```

- **On save:** about 5 seconds after you add, edit, or delete a highlight or note, the plugin pushes that book's file. It waits while a dialog or the keyboard is open. The upload itself can pause the page for a moment.
- **Offline:** nothing happens and nothing pops up. The notes go out when Wi-Fi connects or with the next sync.
- **Only real changes are committed.** The file contains no export time or reading progress, and its Git blob SHA is compared with GitHub's first. Page numbers depend on the font size, so changing it can update a file.
- **One way, device to GitHub.** Edits you make in `notes/` are overwritten by the next sync, so write your own thoughts elsewhere. If you delete all highlights in a book, its last file stays on GitHub.
- **Permission:** pushing needs **Contents: Read and write**. If it is missing, books still download and the plugin tells you what to change.

`notes/` differs from `highlights/`, which is the backup made before a book is removed: it also lists bookmarks, progress, and the export time.

## Menu

**Tools → GitHub Sync** (pinned to the top of Page 1 of the **Tools** menu)

- **Sync now** *(shown once signed in & configured)* — manual sync with an e-ink progress bar; refreshes the File Browser. It finishes quietly when everything succeeds and shows a summary with the errors when something fails
- **Sign in with GitHub** *(shown before setup)* — starts GitHub App Device Flow (shows code + scannable QR code, polls in the background, and opens the repository picker if no repo is configured yet)
- **Check for plugin update (vX.Y.Z)** — shows the installed version, manually checks GitHub for a newer one with an e-ink progress bar, and prompts to restart KOReader after updating
- **Settings**
  - **Account & repository** — **Sign in with GitHub**, **Select repository** (switch your synced GitHub repository right on the e-reader), and **Sign out** (clears `githubsync_auth.json`)
  - **Auto-sync**, **Auto-update plugin**, **Archive finished books**, **Mirror delete**, **Back up highlights**, **Sync highlights & notes**, **Auto-sync notes on save**, **Back up reading stats**, **Set download folder**, **Reset download folder**
  - **Diagnostics** — **Test connection** (checks the token and repository), **Last sync status** (timestamp, result, repository, auth mode, installed plugin version, and last error), and **Reload config file**

Automatic sync runs on Wi-Fi connect, resume, and book close, at most once per `min_sync_interval_sec` (default 1800). If the device is offline, automatic sync skips quietly and waits for Wi-Fi. It does not open the "Connecting to Wi-Fi" dialog.

### Recommended KOReader Wi-Fi settings for hands-free Auto-sync

KOReader drops Wi-Fi when the device sleeps and, by default, leaves it off on wake. Auto-sync never turns Wi-Fi on itself, so it sees the device as offline until Wi-Fi is back. Two settings under **Top menu → ⚙️ (Settings) → Network** fix that:

1. **Restore Wi-Fi connection on resume** → **On**. KOReader reconnects on wake and Auto-sync runs by itself. This only works if Wi-Fi was on when you last used KOReader and you did not turn it off by hand. To save battery, also turn on **Disable Wi-Fi connection when inactive**, which switches Wi-Fi off after about 5 minutes or more without network activity (KOReader warns that this is unreliable on Kindle).
2. **Action when Wi-Fi is off** → **Turn on** (instead of **Prompt**). **Sync now** then connects without the "Do you want to turn on Wi-Fi?" dialog.

Labels are from KOReader v2026.07.1 and vary slightly between versions. Entries your device does not support are hidden; **Restore Wi-Fi connection on resume** exists on Kindle and Kobo, not on Android or PocketBook.

### One-tap sync via Gesture Manager

The plugin registers a KOReader Dispatcher action named **GitHub Sync: Sync now** (`githubsync_sync_now`), so you can trigger a manual sync from anywhere without opening the menu:

1. Open **Top menu → Taps and gestures → Gesture manager**.
2. Pick a gesture (for example **Tap corner → Top-right** or a two-finger swipe).
3. Choose **General → GitHub Sync: Sync now**.

## Newspaper Daily Editions & e-ink covers (`to_epub.py`)

The bundled converter at [`skills/install-githubsync/scripts/to_epub.py`](skills/install-githubsync/scripts/to_epub.py) turns web articles, HTML, Markdown, and plain text into clean e-ink EPUB 3 files with crisp black-and-white covers (high-contrast SVG out of the box, or grayscale PNG when Pillow is installed) and newspaper/editorial typography:

- **Single articles:** generates a magazine/newspaper card cover with publication/source, bold title, date, and estimated reading time (`12 min read`). Pass `--no-cover` to omit the cover, or `--tldr "<summary>"` to add a bordered TL;DR callout below the byline.
- **Daily & Sunday Edition bundles (`--newspaper`, `--sunday`):** compiles multiple articles (URLs, local files, or `--manifest`) into a single dated newspaper EPUB with a folded-newspaper sleep-screen cover (masthead, `NO. N · DATE · X STORIES · Y MIN` issue bar via `--issue-number` or persistent `sent.json` tracking, and the top 3 wrapped headlines), optional boxed Front Page **Editor's Note** (`--editors-note` / manifest `editors_note`), per-story **TL;DR** boxes, embedded e-ink charts & diagrams (`OEBPS/images/`, disable with `--no-images`), clickable Front Page index, and both EPUB 3 `nav.xhtml` and EPUB 2 `toc.ncx` so KOReader displays chapter ticks on the bottom progress bar for every story. Pass `--hold-longreads --longread-minutes 20 --sunday-queue ./sunday_queue.json` on weekday runs to hold long essays for `--sunday` (`YYYY-MM-DD — The Sunday Edition.epub`).

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  https://example.com/lead-story ./essay.md ./notes.html \
  --newspaper --title "The Daily Edition" \
  --out /path/to/reading-repo/epubs
```

- **RSS / Atom feeds (`--rss`, `fetch-rss`):** pulls new feed entries, fetches the full article when the feed only has an excerpt, and skips anything already in `sent.json`.

```sh
python3 skills/install-githubsync/scripts/to_epub.py prepare \
  --rss https://example.com/feed.xml --since-hours 48 \
  --newspaper --out-dir ./out
```

### Your own daily paper, on a schedule

[`skills/install-githubsync/references/sources-and-routine.md`](skills/install-githubsync/references/sources-and-routine.md) shows how to connect **email newsletters**, **X bookmarks and threads**, and **RSS feeds**, and how to run it every day in **Grok Bot**, **Claude Code**, **Codex** or **Langdock**. For feeds alone there is a GitHub Actions workflow that needs no agent. It delivers to KOReader or to a stock Kindle by email.

Install a skill into your agent with:

```sh
npx skills add nhoelterhoff/githubsync.koplugin --skill install-githubsync   # KOReader
npx skills add nhoelterhoff/githubsync.koplugin --skill setup-kindle-email   # stock Kindle, by email
```

## No KOReader? Use Send-to-Kindle Email

Have a stock Kindle without KOReader or a jailbreak? You can still receive the same single-article EPUBs and Daily Edition magazines via Amazon's **Send-to-Kindle email** (`<name>@kindle.com`) using the exact same `to_epub.py` script (`send-kindle` subcommand or `--send-kindle` flag).

Paste this repository URL into your AI assistant with:

> Set up Send-to-Kindle email delivery for my Kindle following `skills/setup-kindle-email/SKILL.md` in `https://github.com/nhoelterhoff/githubsync.koplugin`.

See [`skills/setup-kindle-email/SKILL.md`](skills/setup-kindle-email/SKILL.md) for the full playbook — finding your `@kindle.com` address, approving the sender in Amazon's **Approved Personal Document E-mail List**, and pushing issues via SMTP (`to_epub.py send-kindle`) or your assistant's email connector.

## Recommended KOReader Setup & Companion Plugins

Pair `githubsync.koplugin` with these plugins and built-in KOReader features for a newspaper-grade reading setup:

- **[Project: Title](https://github.com/joshuacant/ProjectTitle)** — turns the File Browser into a clean cover-grid newsstand UI that showcases the generated e-ink article and Daily Edition covers.
- **[KOAssistant](https://github.com/zeeyado/koassistant.koplugin)** — highlight any passage while reading to ask AI for explanations, translations, or follow-up questions directly on the e-reader.
- **Built-in KOReader features worth enabling:**
  - **2-column landscape mode** (bottom menu → screen rotation + 2-column layout) for a broadsheet newspaper feel on larger e-readers.
  - **Reading Statistics** (synced automatically to `stats/statistics.sqlite3` when `sync_stats = true`).
  - **Long-press Wikipedia & offline dictionary lookups** for instant context while reading.
  - **Gesture Manager** — bind a corner tap or swipe to **GitHub Sync: Sync now** (plus Wi-Fi toggle or frontlight brightness).
  - **News Downloader** (built-in RSS/Atom plugin) for additional feeds right on the device.

## Configuration

`githubsync_config.lua` is loaded from the settings folder first, then from the plugin folder. See `config.example.lua` for every field.

| Field | Default | Meaning |
| --- | --- | --- |
| `owner` / `repo` / `branch` | | GitHub repository (`branch` defaults to `main`; optional when using **Select repository**) |
| `token` | `""` | Optional fine-grained PAT with Contents read/write (takes precedence over Device Flow) |
| `github_app_client_id` | built-in app | Optional GitHub App Client ID override for self-hosted apps |
| `epubs_path` | `epubs` | Active library on GitHub |
| `archive_path` | `archive` | Destination for finished books |
| `highlights_path` | `highlights` | Markdown highlight exports |
| `metadata_path` | `metadata` | Raw sidecar backups |
| `stats_path` | `stats` | Reading statistics |
| `notes_path` | `notes` | Highlights and notes, one Markdown file per book |
| `download_dir` | platform default | Local folder for synced EPUBs |
| `archive_on_read` | `true` | Move finished books to `archive/` |
| `archive_percent_threshold` | `0.95` | Progress that counts as finished |
| `mirror_delete` | `true` | Drop local copies removed from `epubs/` |
| `sync_highlights` | `true` | Upload highlights and metadata |
| `sync_notes` | `true` | Keep `notes_path` up to date |
| `auto_sync_notes` | `true` | Push a book's notes right after a highlight or note is saved |
| `sync_stats` | `true` | Upload `statistics.sqlite3` |
| `auto_sync` | `true` | Sync on network, resume, and close |
| `min_sync_interval_sec` | `1800` | Debounce for automatic sync |
| `auto_update` | `true` | Check for plugin updates automatically during sync |
| `update_channel` | `releases` | `releases` (latest GitHub Release tag) or `main` (bleeding-edge branch commits) |
| `plugin_repo` | `nhoelterhoff/githubsync.koplugin` | GitHub repository (`owner/repo`) used for plugin self-updates |
| `plugin_branch` | `main` | Branch used when `update_channel = "main"` |

## Automatic plugin updates

When `auto_update = true` (the default), the plugin checks `plugin_repo` after a successful sync (and on demand via **Tools → GitHub Sync → Check for plugin update**).

- **`update_channel = "releases"`** *(default)*: tracks the latest published GitHub Release tag (e.g. `v0.1.0`). If no release has been published yet, it skips cleanly without error.
- **`update_channel = "main"`**: tracks the latest commit on `plugin_branch` for bleeding-edge updates.

1. Resolves the target release tag or branch commit SHA (works unauthenticated for public repos, or uses your token if configured).
2. Compares it with `plugin_commit_sha` in `githubsync_state.json`. If unchanged, it returns immediately.
3. Downloads all files under `githubsync.koplugin/` at that commit into a temporary staging directory, skipping `githubsync_config.lua` and `githubsync_auth.json`.
4. Validates every `.lua` file with `loadfile()` so a syntax error can never brick KOReader.
5. Swaps the validated files into place, records `plugin_version` and `plugin_commit_sha`, and prompts to restart KOReader.

If any download or syntax check fails, the staging directory is removed and your existing plugin files remain untouched. `githubsync_config.lua` and `githubsync_auth.json` are never overwritten or deleted.

For first-time installation, grab `githubsync.koplugin.zip` from the [latest GitHub Release](https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest).

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, testing, linting, and PR guidelines.

```sh
lua5.4 tests/run.lua
luajit tests/run.lua
luacheck githubsync.koplugin tests
sh scripts/package.sh
bash tests/e2e/run_koreader_e2e.sh
```

See [tests/e2e/README.md](tests/e2e/README.md) for prerequisites and options for the headless KOReader E2E harness.

The zip is written to `dist/githubsync.koplugin.zip` with `githubsync.koplugin/` at the root.

## Troubleshooting

- **Plugin missing from the menu.** Confirm the folder is named `githubsync.koplugin` and contains `_meta.lua`. Restart KOReader fully.
- **Not configured.** The token, owner, or repo is still the example placeholder. Edit `githubsync_config.lua` on a computer and use **Settings → Diagnostics → Reload config file**.
- **Test connection fails (especially HTTP 404 on a private repo).** For Device Flow, make sure the GitHub App is installed on `<owner>/<repo>` at [https://github.com/apps/koreader-github-sync](https://github.com/apps/koreader-github-sync) (**Only select repositories** → `<owner>/<repo>`), or pick an accessible repo via **Settings → Account & repository → Select repository**. For a fine-grained PAT, check the token, repository name, and that it includes `<owner>/<repo>` with **Contents: Read and write**.
- **Books do not download.** Confirm the files are `.epub` and live under `epubs_path` on the configured branch.
- **A finished book is still on the device.** Open the book once so KOReader writes `percent_finished` or mark it complete. Then sync again. Check **Settings → Diagnostics → Last sync status** for an archive error.
- **A book vanished locally.** If it left `epubs/` on GitHub, `mirror_delete` removes the local copy after backing up highlights. Look in `archive/`, `highlights/`, and `metadata/`.
- **Notes are not pushed (HTTP 403 or 404).** The token may only read the repository. For Device Flow, give the GitHub App **Contents: Read and write**, accept the change on its installation page, and sign in again. For a PAT, edit it and set **Contents: Read and write**. Auto-sync resumes after the next successful **Sync now**.
- **Stats were skipped.** `statistics.sqlite3` is uploaded only when it exists and is under GitHub's 100 MB file limit.

## Changelog, Contributing, and Security

- [CHANGELOG.md](CHANGELOG.md) — version history
- [CONTRIBUTING.md](CONTRIBUTING.md) — development setup and PR guidelines
- [SECURITY.md](SECURITY.md) — vulnerability reporting and token least-privilege guidance

## License

MIT. See [LICENSE](LICENSE).
