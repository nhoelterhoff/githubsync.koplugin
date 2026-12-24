# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/nhoelterhoff/githubsync.koplugin/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/nhoelterhoff/githubsync.koplugin/releases/tag/v0.1.0
