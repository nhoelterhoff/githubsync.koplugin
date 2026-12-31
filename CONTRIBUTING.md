# Contributing to GitHub Sync for KOReader

Thank you for your interest in contributing! This guide covers local development, testing, linting, and pull request expectations.

## Local development setup

You do not need a physical e-reader to develop and test most changes. The plugin's core logic runs against an offline mocked GitHub API under both Lua 5.4 and LuaJIT (the runtime KOReader uses).

### Prerequisites

Install Lua 5.4, LuaJIT, `luacheck`, and `zip`/`unzip`:

- **Ubuntu / Debian**:

  ```sh
  sudo apt-get update
  sudo apt-get install -y lua5.4 luajit lua-check zip unzip
  ```

- **macOS (Homebrew)**:

  ```sh
  brew install lua luajit luarocks zip
  luarocks install luacheck
  ```

## Running tests

Run the full test suite under both Lua 5.4 and LuaJIT:

```sh
lua5.4 tests/run.lua
luajit tests/run.lua
```

Also verify that all runtime `.lua` files compile cleanly under both runtimes:

```sh
for f in githubsync.koplugin/*.lua; do
  lua5.4 -e "assert(loadfile('$f'))"
  luajit -e "assert(loadfile('$f'))"
done
```

## Linting

Run `luacheck` with the repository's `.luacheckrc`:

```sh
luacheck githubsync.koplugin tests
```

Pull requests must pass with 0 warnings and 0 errors.

## Packaging

Build the distributable plugin archive:

```sh
sh scripts/package.sh
```

This writes `dist/githubsync.koplugin.zip` with `githubsync.koplugin/` at the zip root and excludes tests, git metadata, and `githubsync_config.lua`.

## Pull request guidelines

- Open PRs against `main` from a feature branch.
- Keep changes focused and add unit tests in `tests/run.lua` for new behavior or bug fixes.
- Ensure `lua5.4 tests/run.lua`, `luajit tests/run.lua`, `luacheck githubsync.koplugin tests`, and `sh scripts/package.sh` all pass locally.
- Never commit real tokens, `githubsync_config.lua`, or `githubsync_auth.json`.
- Update `README.md` and `config.example.lua` when adding or changing user-facing features. Release notes are auto-generated on [GitHub Releases](https://github.com/nhoelterhoff/githubsync.koplugin/releases) from merged PRs.

## Releasing (maintainers)

1. Merge the version bump in `githubsync.koplugin/_meta.lua` into `main`. The Release workflow tests the plugin and leaves a draft with the zip files under [Releases](https://github.com/nhoelterhoff/githubsync.koplugin/releases). Later changes to the plugin replace the draft until it is published.
2. As an admin, open the draft, check the notes and choose **Publish release**. This creates the `vX.Y.Z` tag. Only admins can create, move or delete `v*` tags. Do not change the tag or the target commit in the form.

Releases are immutable once published: fix a bad one by releasing a new version.
