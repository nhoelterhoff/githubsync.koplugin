# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Standalone EPUB 3 converter (`scripts/to_epub.py`) bundled in the `install-githubsync` skill for converting web articles, HTML, Markdown, and text, with optional deduplicated reading pipelines.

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

[Unreleased]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/nhoelterhoff/githubsync.koplugin/releases/tag/v0.1.0
