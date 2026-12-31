#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

KOREADER_VERSION="${KOREADER_VERSION:-v2026.07.1}"
KOREADER_CACHE_DIR="${KOREADER_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/githubsync-e2e/koreader}"
KOREADER_TIMEOUT_SEC="${KOREADER_TIMEOUT_SEC:-150}"
E2E_ARTIFACTS_DIR="${E2E_ARTIFACTS_DIR:-}"

TARBALL_NAME="koreader-linux-x86_64-${KOREADER_VERSION}.tar.xz"
TARBALL_URL="https://github.com/koreader/koreader/releases/download/${KOREADER_VERSION}/${TARBALL_NAME}"
TARBALL_PATH="${KOREADER_CACHE_DIR}/${TARBALL_NAME}"
EXTRACT_DIR="${KOREADER_CACHE_DIR}/koreader-${KOREADER_VERSION}"
KOREADER_SH="${EXTRACT_DIR}/lib/koreader/koreader.sh"

for cmd in python3 xvfb-run curl tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: required command '$cmd' is not installed" >&2
        exit 1
    fi
done

mkdir -p "${KOREADER_CACHE_DIR}"

if [ ! -x "${KOREADER_SH}" ]; then
    if [ ! -f "${TARBALL_PATH}" ]; then
        echo "==> Downloading KOReader ${KOREADER_VERSION} (${TARBALL_NAME})..."
        tmp_tar="${TARBALL_PATH}.tmp.$$"
        curl -fsSL --retry 3 --retry-delay 2 -o "${tmp_tar}" "${TARBALL_URL}"
        mv "${tmp_tar}" "${TARBALL_PATH}"
    fi
    echo "==> Extracting KOReader ${KOREADER_VERSION} into ${EXTRACT_DIR}..."
    tmp_extract="${EXTRACT_DIR}.tmp.$$"
    rm -rf "${tmp_extract}" "${EXTRACT_DIR}"
    mkdir -p "${tmp_extract}"
    tar -xJf "${TARBALL_PATH}" -C "${tmp_extract}"
    mv "${tmp_extract}" "${EXTRACT_DIR}"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/githubsync-koreader-e2e.XXXXXX")"
KO_HOME="${WORK_DIR}/ko_home"
DOWNLOAD_DIR="${WORK_DIR}/downloads"
FIXTURES_DIR="${WORK_DIR}/fixtures"
SCREENSHOT_DIR="${WORK_DIR}/screenshots"
PORT_FILE="${WORK_DIR}/mock_github.port"
REQUESTS_LOG="${WORK_DIR}/requests.json"
RESULT_FILE="${WORK_DIR}/results.tsv"
KOREADER_LOG="${WORK_DIR}/koreader.log"
MOCK_LOG="${WORK_DIR}/mock_github.log"
MOCK_PID=""

cleanup() {
    local exit_code=$?
    if [ -n "${MOCK_PID}" ] && kill -0 "${MOCK_PID}" 2>/dev/null; then
        kill "${MOCK_PID}" 2>/dev/null || true
        wait "${MOCK_PID}" 2>/dev/null || true
    fi
    if [ -n "${E2E_ARTIFACTS_DIR}" ]; then
        mkdir -p "${E2E_ARTIFACTS_DIR}"
        for f in "${KOREADER_LOG}" "${MOCK_LOG}" "${REQUESTS_LOG}" "${RESULT_FILE}" "${KO_HOME}/crash.log"; do
            if [ -f "$f" ]; then
                cp "$f" "${E2E_ARTIFACTS_DIR}/"
            fi
        done
        if [ -d "${SCREENSHOT_DIR}" ]; then
            find "${SCREENSHOT_DIR}" -maxdepth 1 -name '*.png' -exec cp {} "${E2E_ARTIFACTS_DIR}/" \;
        fi
    fi
    rm -rf "${WORK_DIR}"
    exit "${exit_code}"
}
trap cleanup EXIT

mkdir -p \
    "${KO_HOME}/plugins/githubsync.koplugin" \
    "${KO_HOME}/settings" \
    "${KO_HOME}/patches" \
    "${DOWNLOAD_DIR}" \
    "${FIXTURES_DIR}" \
    "${SCREENSHOT_DIR}"

# Copy plugin runtime files (excluding any local secrets/configs).
for f in "${REPO_ROOT}/githubsync.koplugin/"*.lua; do
    base="$(basename "$f")"
    if [ "${base}" = "githubsync_config.lua" ]; then
        continue
    fi
    cp "$f" "${KO_HOME}/plugins/githubsync.koplugin/${base}"
done

# Install the E2E user patch driver.
cp "${SCRIPT_DIR}/e2e_driver.lua" "${KO_HOME}/patches/2-e2e-driver.lua"

echo "==> Starting local mock GitHub API server..."
python3 "${SCRIPT_DIR}/mock_github.py" \
    --host 127.0.0.1 \
    --port 0 \
    --port-file "${PORT_FILE}" \
    --plugin-dir "${REPO_ROOT}/githubsync.koplugin" \
    --fixtures-dir "${FIXTURES_DIR}" \
    --requests-log "${REQUESTS_LOG}" \
    >"${MOCK_LOG}" 2>&1 &
MOCK_PID=$!

# Wait for mock server to bind and pass health check.
MOCK_PORT=""
for _ in $(seq 1 50); do
    if ! kill -0 "${MOCK_PID}" 2>/dev/null; then
        echo "ERROR: mock_github.py exited prematurely:" >&2
        cat "${MOCK_LOG}" >&2
        exit 1
    fi
    if [ -s "${PORT_FILE}" ]; then
        MOCK_PORT="$(tr -d '[:space:]' < "${PORT_FILE}")"
        if curl -fsS "http://127.0.0.1:${MOCK_PORT}/_e2e/health" >/dev/null 2>&1; then
            break
        fi
    fi
    sleep 0.1
done

if [ -z "${MOCK_PORT}" ]; then
    echo "ERROR: timed out waiting for mock_github.py to start" >&2
    cat "${MOCK_LOG}" >&2
    exit 1
fi
echo "==> Mock GitHub API listening on http://127.0.0.1:${MOCK_PORT}"

# Write temporary githubsync_config.lua pointing at the local mock server.
cat > "${KO_HOME}/settings/githubsync_config.lua" <<EOF
return {
    owner = "e2e-owner",
    repo = "e2e-library",
    branch = "main",
    token = "e2e-mock-token",
    api_base = "http://127.0.0.1:${MOCK_PORT}",
    download_dir = "${DOWNLOAD_DIR}",
    archive_on_read = true,
    mirror_delete = true,
    sync_highlights = true,
    sync_stats = true,
    auto_sync = false, -- pragma: allowlist secret
    auto_update = false, -- pragma: allowlist secret
    update_channel = "releases",
    plugin_repo = "e2e-owner/githubsync.koplugin",
    plugin_branch = "main",
}
EOF

echo "==> Booting real KOReader ${KOREADER_VERSION} under xvfb-run..."
set +e
timeout "${KOREADER_TIMEOUT_SEC}" \
    xvfb-run -a -s "-screen 0 600x800x24" \
    env \
    KO_HOME="${KO_HOME}" \
    SDL_AUDIODRIVER=dummy \
    E2E_RESULT_FILE="${RESULT_FILE}" \
    E2E_SCREENSHOT_DIR="${SCREENSHOT_DIR}" \
    E2E_DOWNLOAD_DIR="${DOWNLOAD_DIR}" \
    "${KOREADER_SH}" "${DOWNLOAD_DIR}" \
    >"${KOREADER_LOG}" 2>&1
KO_EXIT=$?
set -e

echo "==> KOReader exited with status ${KO_EXIT}"

# Validate E2E results, byte-for-byte integrity, API call ordering, and crash logs.
python3 - "${KO_EXIT}" "${RESULT_FILE}" "${FIXTURES_DIR}" "${DOWNLOAD_DIR}" "${REQUESTS_LOG}" "${KOREADER_LOG}" "${KO_HOME}/crash.log" "${SCREENSHOT_DIR}" <<'PY'
import hashlib
import json
import os
import re
import sys

(
    ko_exit_str,
    result_file,
    fixtures_dir,
    download_dir,
    requests_log,
    koreader_log,
    crash_log,
    screenshot_dir,
) = sys.argv[1:9]

ko_exit = int(ko_exit_str)
errors: list[str] = []

if ko_exit != 0:
    errors.append(f"KOReader exited with non-zero status {ko_exit}")

# 1. Verify driver results.tsv
if not os.path.isfile(result_file):
    errors.append(f"Missing E2E result file: {result_file}")
    parsed_results = {}
else:
    parsed_results = {}
    with open(result_file, "r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            parts = line.split("\t", 2)
            status = parts[0]
            name = parts[1] if len(parts) > 1 else "unknown"
            detail = parts[2] if len(parts) > 2 else ""
            parsed_results[name] = (status, detail)
            print(f"  {status:4s}  {name}  ({detail})")
            if status != "PASS":
                errors.append(f"Driver check failed: {name} ({detail})")

    expected_checks = [
        "plugin_loaded",
        "menu_registered",
        "dispatcher_registered",
        "test_connection",
        "sync_now_first",
        "luajit_hash_large_epub",
        "sync_now_idempotent",
        "reading_streak",
        "archive_highlights_stats",
        "check_for_plugin_update",
        "check_for_plugin_update_idempotent",
        "reader_plugin_loaded",
        "offline_is_silent",
        "notes_in_sync",
    ]
    for check in expected_checks:
        if check not in parsed_results:
            errors.append(f"Expected E2E check did not run: {check}")

# 2. Verify exact byte-for-byte integrity of the > 256 KB downloaded EPUB and LuaJIT hash.
manifest_path = os.path.join(fixtures_dir, "manifest.json")
with open(manifest_path, "r", encoding="utf-8") as f:
    manifest = json.load(f)

large_meta = manifest["large-edition.epub"]
large_local = os.path.join(download_dir, "large-edition.epub")
if not os.path.isfile(large_local):
    errors.append("large-edition.epub missing from download_dir")
else:
    with open(large_local, "rb") as f:
        actual_bytes = f.read()
    with open(os.path.join(fixtures_dir, "large-edition.epub"), "rb") as f:
        expected_bytes = f.read()
    if actual_bytes != expected_bytes:
        errors.append(
            f"large-edition.epub byte mismatch (actual={len(actual_bytes)}, expected={len(expected_bytes)})"
        )
    actual_sha = hashlib.sha256(actual_bytes).hexdigest()
    if actual_sha != large_meta["sha256"]:
        errors.append(f"large-edition.epub sha256 mismatch: {actual_sha} != {large_meta['sha256']}")
    luajit_hash_entry = parsed_results.get("luajit_hash_large_epub")
    if luajit_hash_entry and luajit_hash_entry[1] != large_meta["sha256"]:
        errors.append(
            f"LuaJIT hash.lua sha256 mismatch: {luajit_hash_entry[1]} != {large_meta['sha256']}"
        )

# 3. Verify recorded mock GitHub API calls & archive-on-read safety ordering.
if not os.path.isfile(requests_log):
    errors.append(f"Missing requests log: {requests_log}")
else:
    with open(requests_log, "r", encoding="utf-8") as f:
        reqs = json.load(f)

    def find_idx(method: str, path_prefix: str) -> int | None:
        for idx, r in enumerate(reqs):
            if r.get("method") == method and r.get("path", "").startswith(path_prefix) and r.get("status") in (200, 201):
                return idx
        return None

    idx_conn = find_idx("GET", "/repos/e2e-owner/e2e-library")
    idx_large_dl = find_idx("GET", "/repos/e2e-owner/e2e-library/contents/epubs/large-edition.epub")
    idx_hl = find_idx("PUT", "/repos/e2e-owner/e2e-library/contents/highlights/")
    idx_notes = find_idx("PUT", "/repos/e2e-owner/e2e-library/contents/notes/hello-world.md")
    idx_meta = find_idx("PUT", "/repos/e2e-owner/e2e-library/contents/metadata/")
    idx_archive = find_idx("PUT", "/repos/e2e-owner/e2e-library/contents/archive/hello-world.epub")
    idx_delete = find_idx("DELETE", "/repos/e2e-owner/e2e-library/contents/epubs/hello-world.epub")
    idx_stats = find_idx("PUT", "/repos/e2e-owner/e2e-library/contents/stats/statistics.sqlite3")
    idx_release = find_idx("GET", "/repos/e2e-owner/githubsync.koplugin/releases/latest")

    for label, idx in [
        ("test_connection GET", idx_conn),
        ("large EPUB download GET", idx_large_dl),
        ("highlights backup PUT", idx_hl),
        ("notes PUT", idx_notes),
        ("metadata backup PUT", idx_meta),
        ("archive upload PUT", idx_archive),
        ("epubs delete DELETE", idx_delete),
        ("stats backup PUT", idx_stats),
        ("latest release GET", idx_release),
    ]:
        if idx is None:
            errors.append(f"Missing expected mock API call: {label}")

    if idx_hl is not None and idx_archive is not None and idx_delete is not None:
        if not (idx_hl < idx_archive < idx_delete):
            errors.append(
                f"Archive-on-read safety ordering violated: hl={idx_hl}, archive={idx_archive}, delete={idx_delete}"
            )

    if idx_notes is not None:
        if idx_archive is not None and idx_notes > idx_archive:
            errors.append(f"Notes pushed after archiving: notes={idx_notes}, archive={idx_archive}")
        expected_notes = (
            "# Hello World\n\n- **Author:** E2E Author\n- **File:** hello-world.epub\n\n"
            "## Chapter 1 · Page 1 · 2026-12-25 12:00:00\n\n> E2E verified highlight text.\n"
        )
        if reqs[idx_notes].get("text") != expected_notes:
            errors.append(f"Unexpected notes/hello-world.md: {reqs[idx_notes].get('text')!r}")

    # Auto-sync on save: one upload per saved change, in order, and nothing else.
    auto = [r for r in reqs if r.get("method") == "PUT" and r.get("remote_path") == "notes/large-edition.md"]
    auto_expected = [
        "> E2E auto-synced highlight.",
        "**Note:** E2E first note.",
        "**Note:** E2E edited note.",
        "> E2E offline highlight.",
        "> E2E highlight before closing.",
    ]
    if len(auto) != len(auto_expected):
        errors.append(f"Expected {len(auto_expected)} auto-sync uploads, got {len(auto)}: {[r.get('text') for r in auto]}")
    for req, needle in zip(auto, auto_expected):
        if needle not in (req.get("text") or "") or req.get("status") not in (200, 201):
            errors.append(f"Auto-sync upload lacks {needle!r}: {req}")
    if auto and (auto[0].get("replaced_sha") or not all(r.get("replaced_sha") for r in auto[1:])):
        errors.append("Auto-sync must create without a SHA and update with one")

    if idx_archive is not None:
        archived_sha = reqs[idx_archive].get("sha256")
        expected_small_sha = manifest["hello-world.epub"]["sha256"]
        if archived_sha != expected_small_sha:
            errors.append(
                f"Archived hello-world.epub sha256 mismatch: {archived_sha} != {expected_small_sha}"
            )

# 4. Inspect KOReader logs and crash.log for any plugin or Lua errors.
bad_patterns = [
    re.compile(r"\bERROR\b.*githubsync", re.IGNORECASE),
    re.compile(r"GitHub Sync.*failed", re.IGNORECASE),
    re.compile(r"GitHub Sync.*crashed", re.IGNORECASE),
    re.compile(r"plugin update aborted", re.IGNORECASE),
    re.compile(r"archive aborted", re.IGNORECASE),
    re.compile(r"string slice too long", re.IGNORECASE),
    re.compile(r"stack traceback:", re.IGNORECASE),
    re.compile(r"E2E FAIL:"),
]

for log_label, log_path in [("koreader.log", koreader_log), ("crash.log", crash_log)]:
    if not os.path.isfile(log_path):
        continue
    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
        for lineno, line in enumerate(f, 1):
            for pat in bad_patterns:
                if pat.search(line):
                    errors.append(f"{log_label}:{lineno}: {line.strip()}")
                    break

# 5. Check screenshots were captured.
pngs = sorted(p for p in os.listdir(screenshot_dir) if p.endswith(".png")) if os.path.isdir(screenshot_dir) else []
print(f"  INFO  Captured {len(pngs)} headless screenshot(s): {', '.join(pngs) or 'none'}")
if not pngs:
    errors.append("Expected at least one headless screenshot to be captured")

if errors:
    print("\nE2E TEST FAILED:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    if os.path.isfile(koreader_log):
        print("\n--- Tail of koreader.log ---", file=sys.stderr)
        with open(koreader_log, "r", encoding="utf-8", errors="replace") as f:
            tail = f.readlines()[-60:]
            sys.stderr.write("".join(tail))
    sys.exit(1)

print("\nALL HEADLESS KOREADER E2E CHECKS PASSED!")
PY
