# Headless KOReader E2E Test Harness

Runs `githubsync.koplugin` inside the **real KOReader Linux desktop build** (real LuaJIT, real `UIManager` / `FileManager` / `Dispatcher` / `NetworkMgr` / LuaSocket) under `xvfb-run` against a local Python mock GitHub REST API server.

## Prerequisites

- Linux `x86_64`
- `python3` (standard library only)
- `xvfb-run` (`xvfb` package on Debian/Ubuntu)
- `libsdl2-2.0-0`
- `curl` and `tar` (`xz-utils`)

On Debian/Ubuntu:

```sh
sudo apt-get install -y xvfb libsdl2-2.0-0 curl xz-utils
```

## Running locally

```sh
bash tests/e2e/run_koreader_e2e.sh
```

To keep logs, recorded mock API requests (`requests.json`), and headless screenshots (`*.png`):

```sh
E2E_ARTIFACTS_DIR=e2e-artifacts bash tests/e2e/run_koreader_e2e.sh
```

### Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `KOREADER_VERSION` | `v2026.07.1` | Official KOReader Linux `x86_64` tarball version to download & cache |
| `KOREADER_CACHE_DIR` | `${XDG_CACHE_HOME:-$HOME/.cache}/githubsync-e2e/koreader` | Cache directory for the downloaded & extracted KOReader release |
| `KOREADER_TIMEOUT_SEC` | `150` | Hard timeout for the headless KOReader run |
| `E2E_ARTIFACTS_DIR` | *(unset)* | Directory where `koreader.log`, `crash.log`, `requests.json`, `results.tsv`, and `*.png` screenshots are copied |

## What is verified

1. **Plugin boot**: `githubsync.koplugin` loads cleanly into real KOReader with zero Lua errors.
2. **Menu & Dispatcher**: **Tools → GitHub Sync** menu items and the `githubsync_sync_now` Dispatcher action register properly.
3. **Test connection**: `onTestConnection()` succeeds against the local mock server via `api_base`.
4. **Interactive `Sync now` (triggered via real `Dispatcher:execute`)**:
   - Real KOReader progress and result widgets render and refresh the File Browser.
   - Both a small EPUB and a **> 256 KB large EPUB** download with exact byte-for-byte integrity.
   - Real `hash.lua` hashes the > 256 KB EPUB under KOReader's LuaJIT with exact SHA-256 match.
5. **Idempotency**: A second `Sync now` skips both already-downloaded EPUBs (`Downloaded: 0`, `Unchanged: 2`).
6. **Highlights, notes, archive-on-read, and stats**: Verifies the exact `notes/hello-world.md` for a sample `.sdr` sidecar, `PUT` uploads for `highlights/`, `metadata/`, `archive/`, `stats/statistics.sqlite3`, `DELETE` from `epubs/`, safety ordering (`highlights` → `archive` → `DELETE`), and local cleanup of the finished book.
7. **Check for plugin update**: Exercises the full self-updater against the mock `/releases/latest` endpoint, confirms `githubsync_config.lua` is preserved, and verifies a follow-up check reports up to date.
8. **Auto-sync notes on save**: Opens a book in the real Reader and saves highlights and edits notes through KOReader's own `ReaderHighlight` / `ReaderBookmark` code. Each change must produce exactly one `notes/` upload, including a text-only note edit, a highlight made offline (silent, pushed on `NetworkConnected`), and one made just before closing the book. A final `Sync now` must upload no note.
9. **Reading streak**: Combines days from a real `statistics.sqlite3` with the phone's commits and shows them on their own page.
10. **Log & screenshot checks**: Captures headless PNG screenshots via KOReader's framebuffer and fails if `koreader.log` or `crash.log` contains any plugin or Lua error.
