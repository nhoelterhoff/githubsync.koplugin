# Agent Instructions (`githubsync.koplugin`)

## 1. Installing `githubsync.koplugin` for a user

If a user pasted this repository URL and asked you to install or set up `githubsync.koplugin` on their e-reader, follow the step-by-step playbook in [`skills/install-githubsync/SKILL.md`](skills/install-githubsync/SKILL.md).

If the user has a stock Kindle without KOReader and wants daily magazines or articles delivered via Amazon Send-to-Kindle email (`@kindle.com`), follow [`skills/setup-kindle-email/SKILL.md`](skills/setup-kindle-email/SKILL.md).

To connect newsletters, X bookmarks or RSS feeds and schedule a daily edition, both skills use [`sources-and-routine.md`](skills/install-githubsync/references/sources-and-routine.md).

## 2. Developing & testing

### Commands

```sh
lua5.4 tests/run.lua
luajit tests/run.lua
luacheck githubsync.koplugin tests
pip install -r skills/install-githubsync/scripts/requirements.txt
python3 -m unittest discover -s tests -p "test_*.py" -v
sh scripts/package.sh
```

Verify `loadfile()` passes on all runtime Lua files under both Lua 5.4 and LuaJIT:

```sh
for f in githubsync.koplugin/*.lua; do
  lua5.4 -e "assert(loadfile('$f'))"
  luajit -e "assert(loadfile('$f'))"
done
```

### Key constraints

- **Keep shared skill files single-sourced.** `to_epub.py`, `requirements.txt` and `sources-and-routine.md` live in `skills/install-githubsync/`. The copies in `skills/setup-kindle-email/` are symlinks; never replace them with regular files.
- **Never commit `githubsync_config.lua`, `githubsync_auth.json`, or real tokens.** Keep both files gitignored and excluded from `scripts/package.sh` and self-updater swaps.
- **Preserve archive-on-read safety ordering.** When archiving a finished book, always back up highlights/metadata and upload to `archive/` *before* deleting from `epubs/`, and only remove the local EPUB/sidecar *after* the remote delete succeeds.
- **Preserve mirror-delete safety.** Never delete local books on API errors, and always back up local highlights/metadata before removing a local copy.
- **Preserve self-updater safety.** Always stage downloaded files, validate every `.lua` file with `loadfile()` before swapping, and never overwrite or delete `githubsync_config.lua` or `githubsync_auth.json`.
- **Keep LuaJIT / Lua 5.1 compatibility.** KOReader runs LuaJIT; avoid Lua 5.4-only syntax in `githubsync.koplugin/*.lua`.
