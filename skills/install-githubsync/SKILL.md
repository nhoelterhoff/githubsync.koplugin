---
name: install-githubsync
description: Install and configure githubsync.koplugin on a user's KOReader e-reader (Kindle, Kobo, PocketBook, or Android), then connect newsletters, X bookmarks and RSS feeds and schedule a daily edition in Grok Bot, Claude Code, Codex, Langdock or GitHub Actions.
---

# Install `githubsync.koplugin` for KOReader

Set up a private GitHub reading repository, install the plugin over USB, and verify the first sync. Use **Sign in with GitHub** (Device Flow) by default: no token to create, and it refreshes itself.

## Step 1: Create the reading repository

Ask for the user's GitHub username and a repository name, for example `<user>/koreader-library`. If the repository is missing or empty, offer to create it as **private**, with a short `README.md` and `epubs/.gitkeep` as the first commit. The plugin creates `archive/`, `highlights/`, `metadata/`, `notes/` and `stats/` itself.

Without existing books, the user can also skip this step and tap **Create a new library** on the device in Step 6. That makes a private `my-library` repository with a few guides in it.

## Step 2: Import existing books (optional)

Ask where the user keeps books (a folder, Calibre, cloud drive, or the reader) and offer to copy them into `epubs/`.

- Only `.epub` files sync. Offer to convert other formats, for example with Calibre.
- **Confirm the exact file list** before copying or pushing, and confirm the repository is **private**.
- GitHub rejects files over **100 MB**. Warn about files over 50 MB.

## Step 3: Download the plugin

```sh
curl -fL \
  https://github.com/nhoelterhoff/githubsync.koplugin/releases/latest/download/githubsync.koplugin.zip \
  -o /tmp/githubsync.koplugin.zip
```

## Step 4: Find the e-reader

Ask the user to connect it over USB, then check the usual mount points:

| OS | Typical mount paths |
| --- | --- |
| macOS | `/Volumes/Kindle`, `/Volumes/KOBOeReader`, `/Volumes/PB*` |
| Linux | `/media/$USER/Kindle`, `/media/$USER/KOBOeReader`, `/run/media/$USER/...` |
| Windows | Drive letter (e.g. `D:\`, `E:\`) |

| Device | Plugins folder | Settings folder |
| --- | --- | --- |
| Kindle | `<device>/koreader/plugins/` | `<device>/koreader/settings/` |
| Kobo | `<device>/.adds/koreader/plugins/` | `<device>/.adds/koreader/settings/` |
| PocketBook | `<device>/applications/koreader/plugins/` | `<device>/applications/koreader/settings/` |
| Android | `/sdcard/koreader/plugins/` | `/sdcard/koreader/settings/` |

## Step 5: Install and configure

1. Extract the zip so that `<PLUGINS_DIR>/githubsync.koplugin/_meta.lua` exists, then delete the zip:

   ```sh
   unzip -o /tmp/githubsync.koplugin.zip -d "<PLUGINS_DIR>" && rm /tmp/githubsync.koplugin.zip
   ```

2. **Optional:** write `githubsync_config.lua` to the settings folder so the user does not have to pick the repository on the device. Leave `token` out:

   ```lua
   return {
       owner = "<github-username>",
       repo = "<reading-repo-name>",
       branch = "main",
   }
   ```

   All other preferences have defaults; see [`config.example.lua`](https://github.com/nhoelterhoff/githubsync.koplugin/blob/main/githubsync.koplugin/config.example.lua).

3. **Only if the user prefers a personal access token:** create a [fine-grained token](https://github.com/settings/personal-access-tokens/new) for *only* the reading repository with **Contents: Read and write**, and add `token = "<fine-grained-pat>"` to the config. It takes precedence over Device Flow.

4. **macOS only:** remove AppleDouble files before ejecting:

   ```sh
   find "<PLUGINS_DIR>/githubsync.koplugin" -name '._*' -delete
   rm -f "<SETTINGS_DIR>/._githubsync_config.lua"
   ```

**Security:** never print, log or commit a token, and never put `githubsync_config.lua` or `githubsync_auth.json` in a git-tracked folder.

## Step 6: Sign in and verify

1. Safely eject the e-reader and restart KOReader fully.
2. Install the [GitHub App](https://github.com/apps/koreader-github-sync/installations/new) with **Only select repositories** → `<owner>/<repo>`. Without it, private repositories return `HTTP 404` even after sign-in. Skip steps 2 and 3 when using a token.
3. On the device, open **Tools → GitHub Sync** (at the end of the **Tools** menu) and tap **Sign in with GitHub**, or **Connect my library** if the repository was not prefilled. Scan the QR code (or open `github.com/login/device`), enter the code, and pick the repository if asked.
4. Run **Settings → Diagnostics → Test connection**, then **Sync now**.
5. Highlight a sentence in a synced book, wait about 10 seconds, and check `notes/` on GitHub.

Tell the user:

- **Books land in** `documents/Daily` on Kindle, `Daily` on Kobo, and `Books/Daily` on PocketBook and Android. Change it under **Settings → Set download folder**.
- **Auto-sync runs** on wake, Wi-Fi connect and book close, at most every 30 minutes by default, and never while the device sleeps.
- **One-tap sync:** in **Taps and gestures → Gesture manager**, assign **General → GitHub Sync: Sync now**.

### Wi-Fi settings for hands-free sync

Auto-sync never turns Wi-Fi on itself. Under **Settings (⚙️) → Network** in KOReader (labels vary by version and device):

- **Restore Wi-Fi connection on resume** → **On** (Kindle and Kobo). It only works if Wi-Fi was on when KOReader was last used.
- **Action when Wi-Fi is off** → **Turn on**, so **Sync now** connects without asking.
- **Disable Wi-Fi connection when inactive** saves battery, but KOReader warns that it is unreliable on Kindle.

## Build EPUBs with `scripts/to_epub.py`

Turns web articles, newsletters, HTML, Markdown and text into e-ink EPUBs with covers and navigation.

```sh
pip install -r scripts/requirements.txt

# One EPUB per input. Commit and push epubs/ afterwards.
python3 scripts/to_epub.py convert \
  https://example.com/long-article ./notes.md ./newsletter.html \
  --out /path/to/reading-repo/epubs

# One Daily Edition with a cover, a clickable Front Page and a chapter per story
python3 scripts/to_epub.py convert \
  https://example.com/lead-story ./essay.md \
  --newspaper --title "The Daily Edition" --date 2026-12-25 \
  --out /path/to/reading-repo/epubs
```

For recurring runs, `prepare` skips anything already listed in `sent.json`:

```sh
python3 scripts/to_epub.py prepare --manifest ./manifest.json --rss https://example.com/feed.xml \
  --state-file ./sent.json --out-dir ./out --newspaper --since-hours 48

# Copy ./out/*.epub to epubs/ and commit them. Then record, commit sent.json, and push.
python3 scripts/to_epub.py record --prepared ./out/prepared.json --state-file ./sent.json --tz UTC
```

For a scheduled routine on the user's computer, do not give the agent a shell. Let it write into an inbox folder and publish with `scripts/daily_edition.py`, as described in [sources-and-routine.md](references/sources-and-routine.md#local-routine-with-a-restricted-agent).

## Connect sources and schedule the daily routine

Once **Sync now** works, offer a daily edition from the user's own newsletters, X bookmarks and feeds. Follow [`references/sources-and-routine.md`](references/sources-and-routine.md).

## Optional companions

- **[Project: Title](https://github.com/joshuacant/ProjectTitle):** shows the library as a grid of covers.
- **[KOAssistant](https://github.com/zeeyado/koassistant.koplugin):** AI explanations and translations for highlighted text.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| **GitHub Sync** missing from **Tools** | Check that `<PLUGINS_DIR>/githubsync.koplugin/_meta.lua` exists (no nested folder), then restart KOReader. |
| Sync is skipped or fails at once | Turn on Wi-Fi, then **Sync now**. Apply the Wi-Fi settings in Step 6. |
| No repositories listed, or `404 Not Found` | Install the [GitHub App](https://github.com/apps/koreader-github-sync) on `<owner>/<repo>`, and check `owner` and `repo` for typos. For a PAT, check its repository access. |
| `403 Forbidden` on upload | Grant **Contents: Read and write**. For the GitHub App, accept the change on its installation page and sign in again. Then **Sync now**. |
| Config changes ignored | **Settings → Diagnostics → Reload config file**, or restart KOReader. |
