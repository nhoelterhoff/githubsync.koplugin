#!/usr/bin/env python3
"""Local mock GitHub REST API server for headless KOReader E2E tests.

Pure Python standard library only. Binds to 127.0.0.1:<ephemeral-port> by
default and serves realistic GitHub REST API responses for both a reading
repository (with a small EPUB and a > 256 KB large EPUB) and a plugin
repository (for testing Check for plugin update without hitting live GitHub).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
import re
import signal
import sys
import threading
import time
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

READING_REPO = "e2e-owner/e2e-library"
PLUGIN_REPO = "e2e-owner/githubsync.koplugin"
PLUGIN_RELEASE_TAG = "v0.3.1-e2e"
PLUGIN_COMMIT_SHA = "e2e0000000000000000000000000000000000310"


def git_blob_sha(data: bytes) -> str:
    header = f"blob {len(data)}\0".encode("ascii")
    return hashlib.sha1(header + data).hexdigest()


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def build_epub(title: str, body_text: str, *, store_uncompressed: bool = False) -> bytes:  # pragma: allowlist secret
    """Build a minimal valid EPUB 3 archive."""
    buf = io.BytesIO()
    compression = zipfile.ZIP_STORED if store_uncompressed else zipfile.ZIP_DEFLATED
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr(
            "META-INF/container.xml",
            (
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
                "  <rootfiles>\n"
                '    <rootfile full-path="OEBPS/content.opf" '
                'media-type="application/oebps-package+xml"/>\n'
                "  </rootfiles>\n"
                "</container>\n"
            ),
            compress_type=zipfile.ZIP_DEFLATED,
        )
        zf.writestr(
            "OEBPS/content.opf",
            (
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" '
                'unique-identifier="bookid">\n'
                '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
                f"    <dc:identifier id=\"bookid\">urn:uuid:{sha256_hex(title.encode())[:32]}</dc:identifier>\n"
                f"    <dc:title>{title}</dc:title>\n"
                "    <dc:language>en</dc:language>\n"
                "  </metadata>\n"
                "  <manifest>\n"
                '    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>\n'
                "  </manifest>\n"
                "  <spine>\n"
                '    <itemref idref="ch1"/>\n'
                "  </spine>\n"
                "</package>\n"
            ),
            compress_type=zipfile.ZIP_DEFLATED,
        )
        zf.writestr(
            "OEBPS/chapter1.xhtml",
            (
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<html xmlns="http://www.w3.org/1999/xhtml">\n'
                f"  <head><title>{title}</title></head>\n"
                f"  <body><h1>{title}</h1><p>{body_text}</p></body>\n"
                "</html>\n"
            ),
            compress_type=compression,
        )
    return buf.getvalue()


def build_plugin_zip(plugin_dir: str) -> bytes:
    """Package githubsync.koplugin/ into a release zip, excluding secret files."""
    excluded = {"githubsync_config.lua", "githubsync_auth.json"}
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for root, _, filenames in os.walk(plugin_dir):
            for name in sorted(filenames):
                if name in excluded or name.startswith("."):
                    continue
                full = os.path.join(root, name)
                rel = os.path.relpath(full, plugin_dir).replace(os.sep, "/")
                zf.write(full, f"githubsync.koplugin/{rel}")
    return buf.getvalue()


class MockGitHubState:
    def __init__(self, plugin_dir: str, fixtures_dir: str | None, requests_log: str | None) -> None:
        self.lock = threading.Lock()
        self.requests: list[dict[str, Any]] = []
        self.requests_log = requests_log
        self.plugin_dir = plugin_dir

        small_epub = build_epub(
            "Hello World",
            "A compact E2E test book for verifying KOReader GitHub Sync.",
        )
        # > 256 KB (~305 KB) stored EPUB to exercise real LuaJIT hashing and download paths.
        large_paragraph = (
            "Large edition paragraph for LuaJIT hashing and HTTP streaming verification. " * 4000
        )
        large_epub = build_epub(
            "Large Daily Edition",
            large_paragraph,
            store_uncompressed=True,
        )
        assert len(large_epub) > 256 * 1024, f"expected large EPUB > 256 KB, got {len(large_epub)}"

        self.repos: dict[str, dict[str, Any]] = {
            READING_REPO: {
                "private": True,
                "default_branch": "main",
                "commit_sha": "e2e0000000000000000000000000000000000001",
                "files": {
                    # Written by Pagefold: 100 seconds on 1 January 2099, so that commits before that still count.
                    "stats/iphone/e2e/2099-01.sqlite3": (
                        Path(__file__).parent.parent / "fixtures" / "pagefold_statistics.sqlite3"
                    ).read_bytes(),
                    "epubs/hello-world.epub": small_epub,
                    "epubs/large-edition.epub": large_epub,
                },
            },
            PLUGIN_REPO: {
                "private": False,  # pragma: allowlist secret
                "default_branch": "main",
                "commit_sha": PLUGIN_COMMIT_SHA,
                "release_tag": PLUGIN_RELEASE_TAG,
                "release_zip": build_plugin_zip(plugin_dir),
                "files": self._load_plugin_files(plugin_dir),
            },
        }

        if fixtures_dir:
            os.makedirs(fixtures_dir, exist_ok=True)
            manifest: dict[str, dict[str, Any]] = {}
            for remote_path, data in self.repos[READING_REPO]["files"].items():
                name = os.path.basename(remote_path)
                out_path = os.path.join(fixtures_dir, name)
                with open(out_path, "wb") as f:
                    f.write(data)
                manifest[name] = {
                    "remote_path": remote_path,
                    "size": len(data),
                    "sha256": sha256_hex(data),
                    "git_sha": git_blob_sha(data),
                }
            with open(os.path.join(fixtures_dir, "manifest.json"), "w", encoding="utf-8") as f:
                json.dump(manifest, f, indent=2, sort_keys=True)

    @staticmethod
    def _load_plugin_files(plugin_dir: str) -> dict[str, bytes]:
        excluded = {"githubsync_config.lua", "githubsync_auth.json"}
        files: dict[str, bytes] = {}
        for root, _, filenames in os.walk(plugin_dir):
            for name in sorted(filenames):
                if name in excluded or name.startswith("."):
                    continue
                full = os.path.join(root, name)
                rel = os.path.relpath(full, plugin_dir).replace(os.sep, "/")
                with open(full, "rb") as f:
                    files[f"githubsync.koplugin/{rel}"] = f.read()
        return files

    def record(self, entry: dict[str, Any]) -> None:
        with self.lock:
            self.requests.append(entry)
            if self.requests_log:
                tmp = self.requests_log + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(self.requests, f, indent=2)
                os.replace(tmp, self.requests_log)


def make_handler(state: MockGitHubState) -> type[BaseHTTPRequestHandler]:
    class MockGitHubHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            # Keep stderr clean unless debugging is enabled.
            if os.environ.get("MOCK_GITHUB_VERBOSE"):
                super().log_message(format, *args)

        def _send_json(self, code: int, payload: Any) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw)

        def _send_bytes(self, code: int, data: bytes, content_type: str = "application/octet-stream") -> None:
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)

        def _read_json_body(self) -> tuple[dict[str, Any] | None, str | None]:
            length = int(self.headers.get("Content-Length", "0") or "0")
            raw = self.rfile.read(length) if length > 0 else b""
            if not raw:
                return {}, None
            try:
                data = json.loads(raw.decode("utf-8"))
                if not isinstance(data, dict):
                    return None, "JSON body must be an object"
                return data, None
            except Exception as exc:
                return None, str(exc)

        def _base_url(self) -> str:
            host = self.headers.get("Host") or f"127.0.0.1:{self.server.server_port}"
            return f"http://{host}"

        def _handle_get_repo(self, repo_key: str, rest: str, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
            with state.lock:
                repo = state.repos.get(repo_key)
                if not repo:
                    self._send_json(404, {"message": "Not Found"})
                    return 404, {}

                if rest == "":
                    self._send_json(
                        200,
                        {
                            "full_name": repo_key,
                            "private": repo["private"],
                            "default_branch": repo["default_branch"],
                            "permissions": {"admin": True, "push": True, "pull": True},
                        },
                    )
                    return 200, {}

                if rest == "/commits" and query.get("path") == ["metadata/progress"]:
                    self._send_json(200, [
                        {"commit": {
                            "message": "Save iPhone reading position",
                            "author": {"date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - days * 86400))},
                        }}
                        for days in (1, 2)
                    ])
                    return 200, {}

                if rest == "/releases/latest":
                    tag = repo.get("release_tag")
                    if not tag:
                        self._send_json(404, {"message": "Not Found"})
                        return 404, {}
                    download_url = (
                        f"{self._base_url()}/repos/{repo_key}/releases/download/"
                        f"{tag}/githubsync.koplugin.zip"
                    )
                    self._send_json(
                        200,
                        {
                            "tag_name": tag,
                            "name": tag,
                            "target_commitish": repo["default_branch"],
                            "assets": [
                                {
                                    "name": "githubsync.koplugin.zip",
                                    "browser_download_url": download_url,
                                    "size": len(repo.get("release_zip", b"")),
                                }
                            ],
                        },
                    )
                    return 200, {"release_tag": tag}

                m_dl = re.match(r"^/releases/download/([^/]+)/githubsync\.koplugin\.zip$", rest)
                if m_dl and repo.get("release_zip"):
                    self._send_bytes(200, repo["release_zip"], "application/zip")
                    return 200, {"size": len(repo["release_zip"])}

                m_commit = re.match(r"^/commits/(.+)$", rest)
                if m_commit:
                    self._send_json(200, {"sha": repo["commit_sha"]})
                    return 200, {"ref": unquote(m_commit.group(1))}

                m_tree = re.match(r"^/git/trees/(.+)$", rest)
                if m_tree:
                    entries = []
                    for fpath, data in sorted(repo["files"].items()):
                        entries.append(
                            {
                                "path": fpath,
                                "mode": "100644",
                                "type": "blob",
                                "sha": git_blob_sha(data),
                                "size": len(data),
                            }
                        )
                    self._send_json(
                        200,
                        {
                            "sha": repo["commit_sha"],
                            "tree": entries,
                            "truncated": False,  # pragma: allowlist secret
                        },
                    )
                    return 200, {"tree_count": len(entries)}

                if rest == "/contents" or rest.startswith("/contents/"):
                    rel_path = unquote(rest[len("/contents"):].lstrip("/"))
                    files = repo["files"]
                    accept = (self.headers.get("Accept") or "").lower()

                    if rel_path in files:
                        data = files[rel_path]
                        if "application/vnd.github.raw" in accept:
                            self._send_bytes(200, data)
                            return 200, {"raw_size": len(data)}
                        self._send_json(
                            200,
                            {
                                "type": "file",
                                "name": os.path.basename(rel_path),
                                "path": rel_path,
                                "sha": git_blob_sha(data),
                                "size": len(data),
                                "encoding": "base64",
                                "content": base64.b64encode(data).decode("ascii"),
                                "download_url": f"{self._base_url()}/repos/{repo_key}/contents/{rel_path}",
                            },
                        )
                        return 200, {"size": len(data)}

                    # Directory listing
                    prefix = (rel_path + "/") if rel_path else ""
                    listing: list[dict[str, Any]] = []
                    seen_dirs: set[str] = set()
                    for fpath, data in sorted(files.items()):
                        if not fpath.startswith(prefix):
                            continue
                        remainder = fpath[len(prefix):]
                        if "/" in remainder:
                            dirname = remainder.split("/", 1)[0]
                            if dirname not in seen_dirs:
                                seen_dirs.add(dirname)
                                listing.append(
                                    {
                                        "type": "dir",
                                        "name": dirname,
                                        "path": prefix + dirname,
                                    }
                                )
                        else:
                            listing.append(
                                {
                                    "type": "file",
                                    "name": remainder,
                                    "path": fpath,
                                    "sha": git_blob_sha(data),
                                    "size": len(data),
                                    "download_url": f"{self._base_url()}/repos/{repo_key}/contents/{fpath}",
                                }
                            )
                    if listing or rel_path == "":
                        self._send_json(200, listing)
                        return 200, {"dir_count": len(listing)}

                    self._send_json(404, {"message": "Not Found"})
                    return 404, {}

                self._send_json(404, {"message": "Not Found"})
                return 404, {}

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            query = parse_qs(parsed.query)

            if path == "/_e2e/health":
                self._send_json(200, {"ok": True})
                return

            if path == "/_e2e/requests":
                with state.lock:
                    snapshot = list(state.requests)
                self._send_json(200, snapshot)
                return

            if path == "/_e2e/state":
                with state.lock:
                    reading_files = sorted(state.repos[READING_REPO]["files"].keys())
                    count = len(state.requests)
                self._send_json(200, {"files": reading_files, "requests_count": count})
                return

            m = re.match(r"^/repos/([^/]+)/([^/]+)(.*)$", path)
            if not m:
                self._send_json(404, {"message": "Not Found"})
                state.record({"method": "GET", "path": path, "status": 404})
                return

            repo_key = f"{unquote(m.group(1))}/{unquote(m.group(2))}"
            rest = m.group(3)
            status, extra = self._handle_get_repo(repo_key, rest, query)
            entry: dict[str, Any] = {
                "method": "GET",
                "path": path,
                "query": parsed.query,
                "accept": self.headers.get("Accept", ""),
                "has_auth": bool(self.headers.get("Authorization")),
                "status": status,
            }
            entry.update(extra)
            state.record(entry)

        def do_PUT(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            m = re.match(r"^/repos/([^/]+)/([^/]+)/contents/(.+)$", path)
            if not m:
                self._send_json(404, {"message": "Not Found"})
                state.record({"method": "PUT", "path": path, "status": 404})
                return

            repo_key = f"{unquote(m.group(1))}/{unquote(m.group(2))}"
            rel_path = unquote(m.group(3))
            body, err = self._read_json_body()
            if body is None:
                self._send_json(400, {"message": f"Invalid JSON: {err}"})
                state.record({"method": "PUT", "path": path, "status": 400})
                return

            try:
                content_bytes = base64.b64decode(body.get("content", ""))
            except Exception as exc:
                self._send_json(422, {"message": f"Invalid base64 content: {exc}"})
                state.record({"method": "PUT", "path": path, "status": 422})
                return

            with state.lock:
                repo = state.repos.get(repo_key)
                if not repo:
                    self._send_json(404, {"message": "Not Found"})
                    status = 404
                elif rel_path in repo["files"] and body.get("sha") != git_blob_sha(repo["files"][rel_path]):
                    status = 409 if body.get("sha") else 422
                    self._send_json(status, {"message": f"{rel_path} does not match {body.get('sha')}"})
                else:
                    existed = rel_path in repo["files"]
                    repo["files"][rel_path] = content_bytes
                    blob_sha = git_blob_sha(content_bytes)
                    status = 200 if existed else 201
                    self._send_json(
                        status,
                        {
                            "content": {
                                "name": os.path.basename(rel_path),
                                "path": rel_path,
                                "sha": blob_sha,
                                "size": len(content_bytes),
                            }
                        },
                    )

            state.record(
                {
                    "method": "PUT",
                    "path": path,
                    "repo": repo_key,
                    "remote_path": rel_path,
                    "message": body.get("message", ""),
                    "size": len(content_bytes),
                    "sha256": sha256_hex(content_bytes),
                    "text": content_bytes.decode("utf-8") if rel_path.endswith(".md") else None,
                    "replaced_sha": body.get("sha"),
                    "has_auth": bool(self.headers.get("Authorization")),
                    "status": status,
                }
            )

        def do_DELETE(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            m = re.match(r"^/repos/([^/]+)/([^/]+)/contents/(.+)$", path)
            if not m:
                self._send_json(404, {"message": "Not Found"})
                state.record({"method": "DELETE", "path": path, "status": 404})
                return

            repo_key = f"{unquote(m.group(1))}/{unquote(m.group(2))}"
            rel_path = unquote(m.group(3))
            body, _ = self._read_json_body()
            body = body or {}

            with state.lock:
                repo = state.repos.get(repo_key)
                if not repo or rel_path not in repo["files"]:
                    self._send_json(404, {"message": "Not Found"})
                    status = 404
                else:
                    del repo["files"][rel_path]
                    self._send_json(200, {"commit": {"sha": repo["commit_sha"]}})
                    status = 200

            state.record(
                {
                    "method": "DELETE",
                    "path": path,
                    "repo": repo_key,
                    "remote_path": rel_path,
                    "message": body.get("message", ""),
                    "has_auth": bool(self.headers.get("Authorization")),
                    "status": status,
                }
            )

    return MockGitHubHandler


def main() -> int:
    parser = argparse.ArgumentParser(description="Mock GitHub REST API server for KOReader E2E tests.")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=0, help="Bind port (default: 0 for ephemeral)")
    parser.add_argument("--port-file", default=None, help="Write bound port to this file once ready")
    parser.add_argument("--plugin-dir", required=True, help="Path to githubsync.koplugin directory")
    parser.add_argument("--fixtures-dir", default=None, help="Optional dir to write expected EPUB fixtures + manifest")
    parser.add_argument("--requests-log", default=None, help="Optional JSON file to persist recorded API calls")
    args = parser.parse_args()

    state = MockGitHubState(
        plugin_dir=args.plugin_dir,
        fixtures_dir=args.fixtures_dir,
        requests_log=args.requests_log,
    )
    server = ThreadingHTTPServer((args.host, args.port), make_handler(state))
    bound_port = server.server_address[1]

    if args.port_file:
        tmp = args.port_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(f"{bound_port}\n")
        os.replace(tmp, args.port_file)

    print(f"PORT={bound_port}", flush=True)

    def handle_signal(_signum: int, _frame: Any) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
