# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Highlights and notes are pushed to `notes/` as one Markdown file per book (`sync_notes`, `notes_path`). Only files whose Git blob SHA differs from GitHub's are uploaded.
- **Auto-sync notes on save** (`auto_sync_notes`): a book's file is pushed a few seconds after a highlight or note is added, edited, or deleted. Offline changes wait silently for Wi-Fi or the next sync.
- A clear message when the GitHub App or token lacks **Contents: Read and write**. Books keep downloading.

### Changed

- With notes sync on, a finished or removed book stays on the device until its notes are on GitHub.

### Fixed

- The sign-in QR code is now large enough to scan. It was drawn only a few dozen pixels wide.

## [0.3.1] - 2026-12-25

### Added

- Native e-ink modal progress bar (`progress_dialog.lua` using KOReader's `ProgressWidget`, with automatic `InfoMessage` fallback) for both **Sync now** (including Gesture Manager sync) and **Check for plugin update**, showing clean minimal phase labels and counts without noisy per-file names.
- `setup-kindle-email` skill and `to_epub.py send-kindle` (plus `--send-kindle` on `convert` and `prepare`) for stock Kindles without KOReader, using Amazon's Send-to-Kindle email.
- RSS 2.0, RSS 1.0 and Atom support in `to_epub.py`: a `fetch-rss` subcommand, `--rss` on `convert` and `prepare`, and `kind: "rss"` manifest items, with `--limit`, `--since-hours`, full-article fetching for excerpt-only feeds, and deduplication through `sent.json`.
- Shared guide for connecting newsletters, X bookmarks and RSS feeds and scheduling a daily edition in Grok Bot, Claude Code, Codex, Langdock or GitHub Actions.

### Changed

- Never display commit hashes anywhere in update progress, up-to-date messages, restart prompts, or **Last sync status** — always display the semantic version (`vX.Y.Z`, extracted from `_meta.lua` on the `main` channel and from the release tag on the `releases` channel).
- Pin **GitHub Sync** to the top of Page 1 of KOReader's **Tools** menu in both the File Browser and Reader.
- Slim down the **GitHub Sync** top-level menu to 3 items (**Sync now** or **Sign in with GitHub**, **Check for plugin update (vX.Y.Z)**, and **Settings ▸**), grouping **Account & repository ▸** and **Diagnostics ▸** cleanly inside **Settings**.

### Fixed

- Fix `hash.lua: string slice too long` crash on LuaJIT / Kindle when hashing large files (`statistics.sqlite3`, multi-MB payloads) by processing 64-byte SHA-256 blocks directly and streaming `Hash.file()` in 64 KB chunks instead of slicing the whole string onto the Lua stack.
- Preserve `plugin_version` in `githubsync_state.json` across syncs.

## [0.3.0] - 2026-12-25

### Added

- KOReader Gesture Manager / Dispatcher action **GitHub Sync: Sync now** (`githubsync_sync_now` / `GitHubSyncNow`), letting you bind a corner tap or swipe to trigger interactive manual sync with live progress and File Browser refresh.
- Crisp black-and-white e-ink cover generation in `skills/install-githubsync/scripts/to_epub.py` (Pillow grayscale PNG when available, with a zero-dependency pure-Python SVG fallback): magazine/newspaper card covers for single articles (source, bold title, date, reading time) and broadsheet front-page covers for Daily Editions (masthead, formatted date, story count & total read time, top headlines list).
- Newspaper-style Daily Edition bundle mode (`--newspaper` on `convert` and `prepare`, plus `--manifest` on `convert` and `--no-cover` to omit covers) compiling multiple articles into one dated EPUB with a clickable Front Page index, per-story headers & reading-time badges, and both EPUB 3 `nav.xhtml` and EPUB 2 `toc.ncx` so KOReader renders chapter ticks for every story.
- Upgraded monochrome newspaper/editorial EPUB CSS optimized for e-ink screens.
- Documentation for Gesture Manager sync shortcuts, Daily Edition bundling, and recommended KOReader companion plugins (**Project: Title**, **KOAssistant**) and built-in reading features.

## [0.2.2] - 2026-12-24

### Added

- Live progress for **Sync now** (listing, downloading `3 / 15`, highlights, archiving, deleting, stats), repainted immediately so e-ink screens no longer look frozen.
- Live progress for **Check for plugin update**, and a restart prompt that shows the version change (for example `v0.2.1 → v0.2.2`).
- Installed plugin version in the **Check for plugin update** menu entry.

### Changed

- **Sync now** ends with a dialog listing the results, the download folder, and any errors instead of a 4-second toast. Automatic sync stays silent.
- The File Browser refreshes after a sync, so new books appear without leaving the folder.

### Fixed

- Explain HTTP 404 on the reading repository, including how to install the GitHub App on it, and document that step in the README and install skill.
- Allow another sync or update check after one stops unexpectedly, instead of reporting it as still running.
- Encode empty files correctly when LuaSocket's `mime` module is available.

## [0.2.1] - 2026-12-24

### Added

- Standalone EPUB 3 converter (`scripts/to_epub.py`) bundled in the `install-githubsync` skill for converting web articles, HTML, Markdown, and text, with optional deduplicated reading pipelines.

### Fixed

- Remove unsupported `redirect = true` option from `ssl.https.request` in `github_api.lua`, which caused LuaSec on KOReader to reject every HTTPS request (`redirect not supported`) during Device Flow sign-in, GitHub API calls, and self-updates.
- Capture all return values from `https.request` directly instead of `socket.skip(1, ...)` so transport errors return `nil, err` cleanly instead of treating the error string as an HTTP status code.
- Implement safe manual redirect following (up to 5 hops) with relative `Location` resolution, `301`/`302`/`303` vs `307`/`308` method/body handling, cross-host `Authorization` header stripping, and clean `dest_path` truncation/cleanup.

## [0.2.0] - 2026-12-24

### Added

- GitHub App Device Flow authentication (`auth.lua`) with **Tools → GitHub Sync → Sign in with GitHub** and **Sign out** — no PAT or USB config editing required.
- Scannable QR code (`ui/widget/qrmessage` with clean `ButtonDialog`/`ConfirmBox`/`InfoMessage` fallback), Cancel button, and non-blocking `UIManager:scheduleIn` polling during Device Flow sign-in.
- Automatic silent refresh-token rotation (proactively within 5 minutes of expiry and reactively once on HTTP 401), persisting rotated tokens atomically to `githubsync_auth.json`.
- In-KOReader repository picker (**Tools → GitHub Sync → Select repository**) listing accessible GitHub App installation repositories with `/user/repos` fallback.
- Seamless merge support for prefilled `owner`/`repo`/preferences in `githubsync_config.lua` combined with Device Flow OAuth tokens in `githubsync_auth.json`, while preserving full precedence for manual PATs.
- Self-updater and packaging protection for `githubsync_auth.json` alongside `githubsync_config.lua`.

## [0.1.0] - 2026-12-24

### Added

- Initial open-source release of `githubsync.koplugin` for KOReader.
- Two-way EPUB sync with a user-owned GitHub repository using Git blob SHA diffing.
- Highlight, bookmark, and reading progress backup as Markdown plus raw KOReader sidecars.
- `statistics.sqlite3` upload when reading statistics change.
- Safe archive-on-read workflow moving finished books from `epubs/` to `archive/` after backing up highlights.
- Safe mirror-delete that refuses API errors and backs up highlights before removing local copies.
- Automatic plugin self-updater supporting both `releases` (default) and `main` update channels, with `loadfile()` syntax validation and protection for `githubsync_config.lua`.
- Offline unit test suite running under both Lua 5.4 and LuaJIT, `luacheck` linting, and release packaging workflow.

[Unreleased]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.3.1...HEAD
[0.3.1]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.2.2...v0.3.0
[0.2.2]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/nhoelterhoff/githubsync.koplugin/releases/tag/v0.1.0
