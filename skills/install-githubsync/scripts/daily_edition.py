#!/usr/bin/env python3
"""Publish the Daily Edition from a folder an AI agent wrote into.

The agent reads untrusted newsletters and posts, so it gets no shell: it only writes
manifest.json (and body files) into an inbox folder. This script then does every step
that needs commands or credentials, and treats the inbox as untrusted input:

    python3 daily_edition.py --inbox ~/edition-inbox --repo ~/koreader-library

It reads feeds.json and sent.json from the reading repository, builds the edition with
to_epub.py, commits it and pushes. The inbox must not contain this script or the repository.
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any

import to_epub

MAX_MANIFEST_BYTES = 10 * 1024 * 1024
MAX_ITEMS = 200
MAX_FILE_BYTES = 50 * 1024 * 1024
# GitHub rejects files over 100 MB, and a commit holding one would block every later push.
MAX_EDITION_BYTES = 95 * 1024 * 1024
TEXT_KEYS = (
    "title", "author", "date", "source", "tldr", "format", "body", "fallback_body",
    "bookmark_id", "email_message_id", "attachment_id", "feed_entry_id",
)


class PublishError(Exception):
    pass


def _inside(path: Path, folder: Path) -> bool:
    return path == folder or folder in path.parents


def _inbox_file(inbox: Path, raw: Any) -> str:
    """Resolve a file named by the agent. It may only be a file inside the inbox."""
    if not isinstance(raw, str) or not raw:
        raise ValueError("Expected a file path")
    path = (inbox / raw).resolve()
    if not _inside(path, inbox) or not path.is_file():
        raise ValueError(f"Not a file inside the inbox: {raw}")
    if path.stat().st_size > MAX_FILE_BYTES:
        raise ValueError(f"File is larger than {MAX_FILE_BYTES} bytes: {raw}")
    return str(path)


def _web_url(raw: Any) -> str:
    if not isinstance(raw, str) or not raw.strip().lower().startswith(("http://", "https://")):
        raise ValueError(f"Not an http(s) URL: {raw!r}")
    return raw.strip()


def clean_item(item: Any, inbox: Path) -> dict[str, Any]:
    """Copy the fields to_epub.py may see. Raise ValueError for anything else it could act on."""
    if not isinstance(item, dict):
        raise ValueError("Item must be a JSON object")
    kind = str(item.get("kind") or "").strip().lower()
    if kind not in {"url", "content", "rss", "epub"}:
        raise ValueError(f"Unknown kind: {kind!r}")
    clean: dict[str, Any] = {"kind": kind}
    for key in TEXT_KEYS:
        if isinstance(item.get(key), str):
            clean[key] = item[key]
    for key in ("limit", "since_hours", "fetch_full"):
        if isinstance(item.get(key), (int, float)):
            clean[key] = item[key]
    # A feed given as a path would be read from this computer, so feeds must be web URLs too.
    if kind in {"url", "rss"} or item.get("url"):
        clean["url"] = _web_url(item.get("url"))
    if kind == "content" and item.get("body_file"):
        clean["body_file"] = _inbox_file(inbox, item["body_file"])
    if kind == "epub":
        clean["epub_path"] = _inbox_file(inbox, item.get("epub_path"))
    return clean


def _read_items(path: Path) -> tuple[list[Any], dict[str, Any]]:
    if path.stat().st_size > MAX_MANIFEST_BYTES:
        raise ValueError(f"{path.name} is larger than {MAX_MANIFEST_BYTES} bytes")
    items, meta = to_epub._load_manifest(str(path))
    return items, meta


def collect_manifest(inbox: Path, repo: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Merge the user's feeds with the agent's candidates. Returns (manifest, errors)."""
    manifest: dict[str, Any] = {"items": []}
    errors: list[dict[str, Any]] = []
    inbox_manifest = inbox / "manifest.json"
    for path in (repo / "feeds.json", inbox_manifest):
        if not path.exists():
            continue
        try:
            if path == inbox_manifest:
                _inbox_file(inbox, path.name)
            items, meta = _read_items(path)
        except (OSError, ValueError, RecursionError) as exc:
            errors.append({"input": path.name, "error": str(exc)})
            continue
        if isinstance(meta.get("editors_note"), str):
            manifest["editors_note"] = meta["editors_note"]
        for index, item in enumerate(items[:MAX_ITEMS]):
            try:
                manifest["items"].append(clean_item(item, inbox))
            except (OSError, ValueError) as exc:
                errors.append({"input": f"{path.name}[{index}]", "error": str(exc)})
        if len(items) > MAX_ITEMS:
            errors.append({"input": path.name, "error": f"Only the first {MAX_ITEMS} items were read"})
    return manifest, errors


def _git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if check and result.returncode != 0:
        raise PublishError(f"git {args[0]} failed: {result.stderr.strip() or result.stdout.strip()}")
    return result


def _pull(repo: Path) -> None:
    try:
        _git(repo, "pull", "--rebase")
    except PublishError:
        _git(repo, "rebase", "--abort", check=False)
        raise


def _push(repo: Path, attempts: int = 3) -> None:
    for attempt in range(1, attempts + 1):
        result = _git(repo, "push", check=False)
        if result.returncode == 0:
            return
        if attempt == attempts:
            raise PublishError(f"git push failed: {result.stderr.strip()}")
        _pull(repo)  # Someone else pushed, for example the reader's highlights.


def _to_epub(*argv: str) -> dict[str, Any]:
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        to_epub.main(list(argv))
    return json.loads(out.getvalue())


def publish(args: argparse.Namespace) -> dict[str, Any]:
    inbox = Path(args.inbox).expanduser().resolve()
    repo = Path(args.repo).expanduser().resolve()
    script = Path(__file__).resolve()
    if not inbox.is_dir() or not repo.is_dir():
        raise PublishError("--inbox and --repo must be existing folders")
    if _inside(inbox, repo) or _inside(repo, inbox) or _inside(script, inbox):
        raise PublishError("Keep the inbox apart from the repository and from this script")

    _pull(repo)
    state_file = repo / "sent.json"
    queue_file = repo / "sunday_queue.json"
    manifest, errors = collect_manifest(inbox, repo)
    before = {path: path.read_bytes() if path.exists() else None for path in (state_file, queue_file)}
    copied: list[Path] = []
    committed = False
    try:
        with tempfile.TemporaryDirectory() as tmp:
            manifest_file = Path(tmp) / "manifest.json"
            manifest_file.write_text(json.dumps(manifest), encoding="utf-8")
            out_dir = Path(tmp) / "out"
            today = datetime.now(to_epub.resolve_timezone(args.tz)).strftime("%Y-%m-%d")
            argv = [
                "prepare", "--manifest", str(manifest_file), "--state-file", str(state_file),
                "--out-dir", str(out_dir), "--newspaper", "--date", today,
                "--since-hours", str(args.since_hours), "--sunday-queue", str(queue_file),
            ]
            if args.title:
                argv += ["--title", args.title]
            if args.hold_longreads:
                argv.append("--hold-longreads")
            if args.sunday:
                argv.append("--sunday")
            summary = _to_epub(*argv)

            used: set[Path] = set()
            for entry in summary["ready"]:
                source = Path(entry["epub_path"])
                if source.stat().st_size > MAX_EDITION_BYTES:
                    raise PublishError(f"{source.name} is too large for GitHub")
                (repo / "epubs").mkdir(exist_ok=True)
                dest = to_epub.unique_epub_path(repo / "epubs", source.stem, used, overwrite=False)
                shutil.copyfile(source, dest)
                copied.append(dest)
            if copied:
                record = ["record", "--prepared", summary["prepared_file"], "--state-file", str(state_file)]
                if args.tz:
                    record += ["--tz", args.tz]
                _to_epub(*record)

        paths = [str(p.relative_to(repo)) for p in copied]
        for path, old in before.items():
            if path.exists() and path.read_bytes() != old:
                paths.append(path.name)
        if paths:
            _git(repo, "add", "--", *paths)
            _git(repo, "commit", "-q", "-m", f"Daily Edition {today}", "--", *paths)
        committed = True
    finally:
        if not committed:
            # Leave the clone clean, so that the next run can pull and try the same stories again.
            _git(repo, "reset", "-q", check=False)
            for path in copied:
                path.unlink(missing_ok=True)
            for path, old in before.items():
                if old is None:
                    path.unlink(missing_ok=True)
                else:
                    path.write_bytes(old)

    report: dict[str, Any] = {
        "delivered": [p.name for p in copied],
        "stories": [title for entry in summary["ready"] for title in entry.get("stories", [entry["title"]])],
        "errors": errors + summary["errors"],
    }
    for key in ("held_for_sunday", "skipped_duplicate", "skipped_unreadable"):
        report[key] = summary.get(key, [])
    try:
        _push(repo)  # Also sends a commit that an earlier run could not push.
        report["pushed"] = True
    except PublishError as exc:
        report["pushed"] = False
        report["errors"].append({"input": "git", "error": str(exc)})

    # For the next run: what was delivered, and no second run of the same candidates.
    if state_file.exists():
        to_epub.atomic_write_json(inbox / "state.json", _to_epub("state", "--state-file", str(state_file)))
    if (inbox / "manifest.json").exists():
        (inbox / "manifest.json").replace(inbox / "manifest.done.json")
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--inbox", required=True, help="Folder the agent writes manifest.json into")
    parser.add_argument("--repo", required=True, help="Local clone of the reading repository")
    parser.add_argument("--title", default="", help="Masthead of the edition")
    parser.add_argument("--tz", default=None, help="IANA time zone for the edition date and state file")
    parser.add_argument("--since-hours", type=to_epub._positive_float, default=48.0, help="Feed window (default: 48)")
    parser.add_argument("--hold-longreads", action="store_true", help="Keep long articles for the Sunday Edition")
    parser.add_argument("--sunday", action="store_true", help="Build the Sunday Edition from the queued longreads")
    args = parser.parse_args(argv)
    try:
        report = publish(args)
    except (PublishError, OSError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(report, ensure_ascii=False))
    failed = not report["pushed"] or (not report["delivered"] and report["errors"])
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
