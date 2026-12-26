# GitHub Sync for KOReader

[![CI](https://github.com/nhoelterhoff/githubsync.koplugin/actions/workflows/ci.yml/badge.svg)](https://github.com/nhoelterhoff/githubsync.koplugin/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/nhoelterhoff/githubsync.koplugin)](https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Your AI agent writes your daily newspaper. GitHub syncs it to your Kindle, and your notes back.**

![Daily Edition in KOReader: broadsheet cover, clickable Front Page, and an article with a TL;DR box](docs/images/hero.png)

**Try it now:** [download the sample Daily Edition EPUB](docs/samples/sample-daily-edition.epub) (5 public X Articles, 17 e-ink diagrams).

## How it works

```text
newsletters · X · RSS  →  your AI agent + skill  →  GitHub repo  ⇄  KOReader on your Kindle
```

1. **GitHub is the sync layer.** Every AI agent already works well with GitHub, so there is no server or webhook to run. EPUBs pushed to `epubs/` in your private repo sync to your Kindle through the `githubsync.koplugin` plugin. Highlights and notes come back to `notes/` as Markdown about 5 seconds after you save them.
2. **Skills handle setup and delivery.** [`install-githubsync`](skills/install-githubsync/SKILL.md) sets up KOReader. [`setup-kindle-email`](skills/setup-kindle-email/SKILL.md) sends to a stock Kindle through Amazon's `@kindle.com` email. Both include [`to_epub.py`](skills/install-githubsync/scripts/to_epub.py), which turns articles, X posts, newsletters and RSS into Daily and Sunday Editions.
3. **Your favorite agent runs it.** Grok Bot, Claude Code, Codex, Cursor or Langdock collects your reading, builds the EPUB, and pushes or emails it. It can also watch `notes/` and act on instructions you write while reading.

## Quickstart with your AI agent

| | KOReader (Kindle, Kobo, PocketBook, Android) | Stock Kindle, by email |
| --- | --- | --- |
| **You get** | Two-way sync: books in, notes out | Delivery only, no jailbreak needed |
| **You need** | [KOReader](https://koreader.rocks/) and a GitHub account | Your `@kindle.com` address and an approved sender |

**KOReader:** paste this into your agent.

```text
Install and configure https://github.com/nhoelterhoff/githubsync.koplugin
on my e-reader following skills/install-githubsync/SKILL.md.
```

**Stock Kindle:** paste this instead.

```text
Set up Send-to-Kindle email delivery for my Kindle following
skills/setup-kindle-email/SKILL.md in https://github.com/nhoelterhoff/githubsync.koplugin.
```

Or install the skill first:

```sh
npx skills add nhoelterhoff/githubsync.koplugin --skill install-githubsync   # KOReader
npx skills add nhoelterhoff/githubsync.koplugin --skill setup-kindle-email   # stock Kindle
```

**Make it daily:** the [sources and routine guide](skills/install-githubsync/references/sources-and-routine.md) connects newsletters, X bookmarks and RSS, then schedules the edition in Grok Bot, Claude Code, Codex, Langdock or GitHub Actions (feeds only, no agent needed).

## Features

- **Two-way sync:** downloads only new or changed EPUBs, directly through the GitHub API.
- **Notes as Markdown:** one file per book in `notes/`, pushed on save and queued while offline.
- **Backups:** highlight exports, KOReader metadata and reading statistics.
- **Safe archiving:** finished books move to `archive/` only after their notes and metadata are backed up. Books removed from `epubs/` are removed from the device too, never because of an API error.
- **QR-code sign-in:** GitHub App sign-in and repository picker on the device, with automatic token refresh. A personal access token also works.
- **Quiet background sync:** runs on Wi-Fi connect, resume and book close. Manual syncs show an e-ink progress bar and can be bound to a gesture.
- **Self-updating:** validates every Lua file before replacing the plugin, and never touches your config or sign-in.
- **Newspaper editions:** e-ink covers, clickable Front Page, Editor's Note, TL;DR boxes, diagrams, and chapter ticks on the progress bar.
- **Sunday Edition and deduplication:** holds long reads for the weekend and skips stories already delivered.

## Screenshots

**Write an instruction on the Kindle; your agent finds it in `notes/`.**

<table>
  <tr>
    <th width="45%">On the Kindle</th>
    <th width="55%"><code>notes/2026-12-26 — The Daily Edition.md</code></th>
  </tr>
  <tr>
    <td align="center"><img src="docs/images/koreader-note-sync.png" alt="KOReader Edit note dialog with an instruction for an AI agent" width="300" /></td>
    <td valign="top">

**2026-12-26 — The Daily Edition**

- **Author:** Daily Edition
- **File:** 2026-12-26 — The Daily Edition.epub

**04 · Here's How We're Scaling the Forward Deployed Engineer Model · Page 54 · 2026-12-26 07:25:46**

> When I joined PostHog's Forward Deployed Engineering team four months ago, a well-meaning friend told me: "Are you sure? The FDE model doesn't scale."

**Note:** Summarize this and open a PR against our handbook. Also create a Linear task to review it next week.

</td>
  </tr>
</table>

| Sign in by QR code | Pinned in **Tools** | **GitHub Sync** menu |
| :---: | :---: | :---: |
| <img src="docs/images/koreader-signin-qr.png" alt="Sign in with GitHub QR code dialog" width="240" /> | <img src="docs/images/koreader-tools-menu.png" alt="GitHub Sync at the top of KOReader's Tools menu" width="240" /> | <img src="docs/images/koreader-githubsync-menu.png" alt="GitHub Sync submenu" width="240" /> |

| Cover | Front Page | Story with TL;DR | Diagrams |
| :---: | :---: | :---: | :---: |
| <img src="docs/images/koreader-cover.png" alt="Daily Edition broadsheet cover" width="180" /> | <img src="docs/images/koreader-front-page.png" alt="Clickable Front Page with Editor's Note" width="180" /> | <img src="docs/images/koreader-article-tldr.png" alt="Article page with TL;DR box" width="180" /> | <img src="docs/images/koreader-article-diagrams.png" alt="E-ink diagrams in an article" width="180" /> |

*Captured in KOReader v2026.07.1's Linux build with demo data, not on a physical e-reader. Device frames are drawn; fonts and layout can differ on your device.*

## Recommended KOReader settings and plugins

- **Reconnect on wake:** in **Settings (⚙️) → Network**, turn on **Restore Wi-Fi connection on resume** (Kindle and Kobo). Auto-sync never turns Wi-Fi on itself. Wi-Fi must have been on when you last used KOReader.
- **Skip the Wi-Fi prompt:** in the same menu, set **Action when Wi-Fi is off** to **Turn on**.
- **Save battery:** turn on **Disable Wi-Fi connection when inactive**. KOReader warns that this is unreliable on Kindle.
- **Sync with one tap:** in **Taps and gestures → Gesture manager**, pick a gesture, then **General → GitHub Sync: Sync now**.
- **[Project: Title](https://github.com/joshuacant/ProjectTitle):** shows your library as a grid of covers.
- **[KOAssistant](https://github.com/zeeyado/koassistant.koplugin):** ask AI about any highlighted passage.
- **Built into KOReader:** two-column landscape mode, Reading Statistics, Wikipedia and dictionary lookup, and News Downloader for RSS.

## Reference

<details>
<summary><b>Manual setup without an AI agent</b></summary>

1. **Create a GitHub repository**, private if your books should stay private. Add an `epubs/` folder with at least one `.epub`.
2. **Install the plugin.** Extract `githubsync.koplugin.zip` from the [latest release](https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest) into KOReader's `plugins` folder and restart KOReader.
3. **Install the [GitHub App](https://github.com/apps/koreader-github-sync)** ([direct link](https://github.com/apps/koreader-github-sync/installations/new)). Choose **Only select repositories** and pick your reading repository. This grants **Contents: Read and write**; without it, private repositories return `404 Not Found`.
4. **Sign in on the e-reader** with **Tools → GitHub Sync → Sign in with GitHub**. Scan the QR code or open `github.com/login/device`, enter the code, and pick your repository. Then tap **Sync now**.

**Optional config file:** copy `config.example.lua` to `settings/githubsync_config.lua` to prefill `owner`, `repo`, `branch` and preferences. Leave `token` empty to keep using **Sign in with GitHub**.

**Personal access token instead of the app:** create a [fine-grained token](https://github.com/settings/personal-access-tokens) for that one repository with **Contents: Read and write**, and set `token = "github_pat_..."` in the config file. A token set there takes precedence over app sign-in.

</details>

<details>
<summary><b>Install and download paths</b></summary>

| Device | Plugin folder | Settings folder | Default `download_dir` |
| --- | --- | --- | --- |
| Kindle | `/mnt/us/koreader/plugins/` | `/mnt/us/koreader/settings/` | `/mnt/us/documents/Daily` |
| Kobo | `/mnt/onboard/.adds/koreader/plugins/` | `/mnt/onboard/.adds/koreader/settings/` | `/mnt/onboard/Daily` |
| PocketBook | `/mnt/ext1/applications/koreader/plugins/` | `/mnt/ext1/applications/koreader/settings/` | `/mnt/ext1/Books/Daily` |
| Android | `koreader/plugins/` in internal storage | `koreader/settings/` | `/sdcard/Books/Daily` |

Change the download folder in the config file or under **Tools → GitHub Sync → Settings → Set download folder**.

</details>

<details>
<summary><b>Configuration: <code>githubsync_config.lua</code></b></summary>

Loaded from the settings folder first, then the plugin folder. See [`config.example.lua`](githubsync.koplugin/config.example.lua).

| Field | Default | Meaning |
| --- | --- | --- |
| `owner` / `repo` / `branch` | | GitHub repository (`branch` defaults to `main`; optional when using **Select repository**) |
| `token` | `""` | Optional fine-grained PAT with Contents read/write (takes precedence over app sign-in) |
| `github_app_client_id` | built-in app | Client ID override for self-hosted GitHub Apps |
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
| `min_sync_interval_sec` | `1800` | Minimum seconds between automatic syncs |
| `auto_update` | `true` | Check for plugin updates during sync |
| `update_channel` | `releases` | `releases` (latest GitHub Release) or `main` (latest commit) |
| `plugin_repo` | `nhoelterhoff/githubsync.koplugin` | Repository used for self-updates |
| `plugin_branch` | `main` | Branch used when `update_channel = "main"` |

Most of these are also under **Tools → GitHub Sync → Settings**, along with **Select repository**, **Sign out**, and **Diagnostics** (test connection, last sync status, reload config file).

</details>

<details>
<summary><b>Repository layout, notes, archiving and self-updates</b></summary>

```text
epubs/         books you want on the reader
archive/       finished books
highlights/    full Markdown exports, with bookmarks and progress
metadata/      raw KOReader sidecar backups
notes/         your highlights and notes, one Markdown file per book
stats/         statistics.sqlite3
```

You only create `epubs/`; the plugin creates the rest.

**Notes**

- `epubs/<name>.epub` becomes `notes/<name>.md`, and subfolders are kept. Trigger an agent or GitHub Action with `on: push: paths: ["notes/**"]`.
- Sync is one way, from device to GitHub. Edits you make in `notes/` are overwritten.
- Uploading waits while a dialog or the keyboard is open, and can briefly pause the page.
- Only real changes are committed. Page numbers depend on font size, so changing it can update a file.
- If you delete every highlight in a book, its last file stays on GitHub.

**Archive on read:** a book is finished when KOReader marks it complete or progress reaches `archive_percent_threshold`. On the next sync, the plugin:

1. Uploads its highlights, notes and metadata.
2. Copies the EPUB to `archive/`.
3. Deletes it from `epubs/` only after all backups succeed.
4. Removes the local copy only after that remote delete succeeds.

If a step fails, the local book stays and the next sync retries. To keep finished books on the reader, turn off **Archive finished books** in Settings (`archive_on_read`).

**Mirror delete:** if a book is already gone from `epubs/`, the plugin backs up its highlights, notes and metadata before removing the local copy.

**Self-updates:** after a successful sync, or from **Check for plugin update**, the plugin compares its version with the latest release. It downloads updates to a staging folder, checks every `.lua` file with `loadfile()`, swaps them in, and asks you to restart. If anything fails, the installed version stays. `githubsync_config.lua` and `githubsync_auth.json` are never overwritten or deleted.

</details>

<details>
<summary><b>Build editions yourself with <code>to_epub.py</code></b></summary>

```sh
pip install -r skills/install-githubsync/scripts/requirements.txt

# Bundle links and files into one edition
python3 skills/install-githubsync/scripts/to_epub.py convert \
  https://example.com/lead-story ./essay.md ./notes.html \
  --newspaper --title "The Daily Edition" --out /path/to/reading-repo/epubs

# Bundle new feed entries, skipping stories recorded in sent.json
python3 skills/install-githubsync/scripts/to_epub.py prepare \
  --rss https://example.com/feed.xml --since-hours 48 --newspaper --out-dir ./out
```

| Option | Effect |
| --- | --- |
| `--tldr`, `--editors-note` | Add a TL;DR box or a Front Page Editor's Note |
| `--issue-number` | Set the issue number on the cover |
| `--no-cover`, `--no-images` | Leave out the cover or article images |
| `--hold-longreads --longread-minutes 20 --sunday-queue ./sunday_queue.json` | Hold long essays on weekdays |
| `--sunday` | Build the Sunday Edition from that queue |
| `--send-kindle`, or the `send-kindle` command | Email the EPUB to your `@kindle.com` address |

Without `--newspaper`, each article becomes its own EPUB with a cover and reading time. Covers are SVG, or grayscale PNG when Pillow is installed.

**Sample with placeholder text:** [`daily-edition-sample.epub`](docs/samples/daily-edition-sample.epub) is a three-story edition for testing a first sync. Rebuild it from [`docs/samples/source/`](docs/samples/source/) (install Pillow first for the PNG cover):

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  docs/samples/source/welcome.md docs/samples/source/notes.md docs/samples/source/evening.md \
  --newspaper --title "The Daily Edition" --date 2026-12-26 --issue-number 1 \
  --source "Sample content" --author "githubsync.koplugin" --no-images \
  --editors-note "A sample issue with original text. It contains no real news and no personal data." \
  --out ./out
```

</details>

<details>
<summary><b>More screenshots</b></summary>

| Library after **Sync now** | Menu | Settings |
| :---: | :---: | :---: |
| <img src="docs/images/synced-library.png" width="240" alt="KOReader file browser with the downloaded sample edition" /> | <img src="docs/images/menu.png" width="240" alt="GitHub Sync menu" /> | <img src="docs/images/settings.png" width="240" alt="GitHub Sync settings" /> |

| Placeholder sample: cover | Placeholder sample: Front Page |
| :---: | :---: |
| <img src="docs/images/sample-cover.png" width="240" alt="Cover of the placeholder sample edition" /> | <img src="docs/images/sample-front-page.png" width="240" alt="Front Page of the placeholder sample edition" /> |

</details>

<details>
<summary><b>Troubleshooting</b></summary>

- **Plugin missing from the menu:** the folder must be named `githubsync.koplugin` and contain `_meta.lua`. Restart KOReader fully.
- **Not configured:** sign in and select a repository, or replace the example values in `githubsync_config.lua` and use **Settings → Diagnostics → Reload config file**.
- **Test connection fails, often with HTTP 404:** install the [GitHub App](https://github.com/apps/koreader-github-sync) on your reading repository, or choose another under **Settings → Account & repository → Select repository**. For a PAT, check the token, repository name and **Contents: Read and write**.
- **Books do not download:** check that they are `.epub` files under `epubs_path` on the configured branch.
- **A finished book is still on the device:** open it once or mark it complete, then sync. Check **Settings → Diagnostics → Last sync status** for an archive error.
- **A book vanished from the device:** it left `epubs/` on GitHub. Look in `archive/`, `highlights/` and `metadata/`.
- **Notes are not pushed (HTTP 403 or 404):** access is read-only. Give the GitHub App **Contents: Read and write**, accept the change on its installation page and sign in again, or update your PAT. Then run **Sync now** to resume auto-sync.
- **Statistics were skipped:** `statistics.sqlite3` must exist and be under GitHub's 100 MB file limit.

</details>

<details>
<summary><b>Development</b></summary>

```sh
lua5.4 tests/run.lua
luajit tests/run.lua
luacheck githubsync.koplugin tests
python3 -m unittest discover -s tests -p "test_*.py" -v
sh scripts/package.sh                  # writes dist/githubsync.koplugin.zip
bash tests/e2e/run_koreader_e2e.sh     # headless KOReader
```

See the [E2E harness guide](tests/e2e/README.md) for its prerequisites. Agents working on this repository should read [AGENTS.md](AGENTS.md).

</details>

---

- **Releases:** [GitHub Releases](https://github.com/nhoelterhoff/githubsync.koplugin/releases)
- **Contributing:** [CONTRIBUTING.md](CONTRIBUTING.md)
- **Security:** [SECURITY.md](SECURITY.md)
- **License:** MIT, see [LICENSE](LICENSE)
