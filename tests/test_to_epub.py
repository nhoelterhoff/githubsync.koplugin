#!/usr/bin/env python3
"""Offline unit tests for skills/install-githubsync/scripts/to_epub.py."""

from __future__ import annotations

import importlib.util
import io
import json
import os
import re
import shlex
import shutil
import smtplib
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile
import zlib
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
from email.utils import format_datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock
from xml.etree import ElementTree as ET

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "skills" / "install-githubsync" / "scripts" / "to_epub.py"
INSTALL_SKILL_DIR = REPO_ROOT / "skills" / "install-githubsync"
ROUTINE_MD = INSTALL_SKILL_DIR / "references" / "sources-and-routine.md"
KINDLE_SKILL_DIR = REPO_ROOT / "skills" / "setup-kindle-email"
KINDLE_SKILL_MD = KINDLE_SKILL_DIR / "SKILL.md"
KINDLE_SCRIPT_PATH = KINDLE_SKILL_DIR / "scripts" / "to_epub.py"


def load_module():
    spec = importlib.util.spec_from_file_location("to_epub", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


to_epub = load_module()


def assert_valid_epub3(testcase: unittest.TestCase, epub_path: Path, expected_title: str) -> str:
    """Validate EPUB 3 zip structure, required XML files, and return content.xhtml text."""
    testcase.assertTrue(epub_path.exists(), f"Expected EPUB to exist: {epub_path}")
    testcase.assertTrue(zipfile.is_zipfile(epub_path), f"Not a valid zip: {epub_path}")

    with zipfile.ZipFile(epub_path, "r") as zf:
        testcase.assertIsNone(zf.testzip(), "ZIP integrity check failed")
        infos = zf.infolist()
        testcase.assertGreaterEqual(len(infos), 6)

        # EPUB 3 spec: mimetype must be the first entry, stored uncompressed.
        first = infos[0]
        testcase.assertEqual(first.filename, "mimetype")
        testcase.assertEqual(first.compress_type, zipfile.ZIP_STORED)
        testcase.assertEqual(zf.read("mimetype"), b"application/epub+zip")

        names = {info.filename for info in infos}
        for required in (
            "META-INF/container.xml",
            "OEBPS/content.opf",
            "OEBPS/nav.xhtml",
            "OEBPS/style.css",
            "OEBPS/content.xhtml",
        ):
            testcase.assertIn(required, names)

        container = ET.fromstring(zf.read("META-INF/container.xml"))
        rootfile = container.find(".//{urn:oasis:names:tc:opendocument:xmlns:container}rootfile")
        testcase.assertIsNotNone(rootfile)
        testcase.assertEqual(rootfile.attrib.get("full-path"), "OEBPS/content.opf")

        opf = ET.fromstring(zf.read("OEBPS/content.opf"))
        testcase.assertEqual(opf.attrib.get("version"), "3.0")
        dc_title = opf.find(".//{http://purl.org/dc/elements/1.1/}title")
        testcase.assertIsNotNone(dc_title)
        testcase.assertEqual(dc_title.text, expected_title)
        dc_lang = opf.find(".//{http://purl.org/dc/elements/1.1/}language")
        testcase.assertIsNotNone(dc_lang)
        testcase.assertTrue(bool(dc_lang.text))

        # Both nav.xhtml and content.xhtml must parse as strict well-formed XML.
        ET.fromstring(zf.read("OEBPS/nav.xhtml"))
        content_bytes = zf.read("OEBPS/content.xhtml")
        ET.fromstring(content_bytes)
        return content_bytes.decode("utf-8")


class ConvertSubcommandTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out_dir = self.root / "epubs"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_convert_local_html_strips_noise_and_builds_epub3(self) -> None:
        html_file = self.root / "article.html"
        html_file.write_text(
            """<!DOCTYPE html>
            <html>
              <head>
                <title>Fallback Title</title>
                <meta property="og:title" content="Deep Work Notes" />
                <meta name="author" content="Jane Doe" />
                <meta property="article:published_time" content="2026-05-01T10:00:00Z" />
                <style>body { color: red; }</style>
              </head>
              <body>
                <nav><a href="/">Home</a><a href="/about">About</a></nav>
                <article>
                  <h1>Deep Work Notes</h1>
                  <p>Focused reading on an e-ink screen without distractions makes long articles much easier to absorb.</p>
                  <script>alert("xss")</script>
                  <p>Here is a <a href="https://example.com/ref">reference link</a> and <strong>bold text</strong>.</p>
                </article>
                <footer>Copyright Example</footer>
              </body>
            </html>
            """,
            encoding="utf-8",
        )

        rc, result = self._run_cli(["convert", str(html_file), "--out", str(self.out_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        self.assertEqual(len(result["converted"]), 1)

        entry = result["converted"][0]
        self.assertEqual(entry["kind"], "html")
        self.assertEqual(entry["title"], "Deep Work Notes")
        epub_path = Path(entry["epub_path"])
        content_xhtml = assert_valid_epub3(self, epub_path, "Deep Work Notes")

        self.assertIn("Focused reading on an e-ink screen", content_xhtml)
        self.assertIn("Jane Doe", content_xhtml)
        self.assertIn("2026-05-01", content_xhtml)
        self.assertIn("https://example.com/ref", content_xhtml)
        self.assertNotIn("alert(", content_xhtml)
        self.assertNotIn("<script", content_xhtml)
        self.assertNotIn("Copyright Example", content_xhtml)

    def test_convert_local_markdown_with_frontmatter_and_blocks(self) -> None:
        md_file = self.root / "guide.md"
        md_file.write_text(
            """---
title: E-Ink Reading Guide
author: Alex Smith
date: 2026-04-15
---

# E-Ink Reading Guide

Intro paragraph with **bold**, *italic*, `inline_code`, and [a link](https://example.org/docs).

## Checklist

- First item
- Second item

> A short quotation about calm reading.

```python
print("hello <world> & friends")
```
""",
            encoding="utf-8",
        )

        rc, result = self._run_cli(["convert", str(md_file), "--out", str(self.out_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        entry = result["converted"][0]
        self.assertEqual(entry["kind"], "markdown")
        self.assertEqual(entry["title"], "E-Ink Reading Guide")

        content_xhtml = assert_valid_epub3(self, Path(entry["epub_path"]), "E-Ink Reading Guide")
        self.assertIn("Alex Smith", content_xhtml)
        self.assertIn("2026-04-15", content_xhtml)
        self.assertIn("<strong>bold</strong>", content_xhtml)
        self.assertIn("<em>italic</em>", content_xhtml)
        self.assertIn("<code>inline_code</code>", content_xhtml)
        self.assertIn('href="https://example.org/docs"', content_xhtml)
        self.assertIn("<blockquote>", content_xhtml)
        self.assertIn("print(&quot;hello &lt;world&gt; &amp; friends&quot;)" if "&quot;" in content_xhtml else 'print("hello &lt;world&gt; &amp; friends")', content_xhtml)

    def test_convert_local_text_and_epub_passthrough(self) -> None:
        txt_file = self.root / "my_notes.txt"
        txt_file.write_text("First paragraph line 1\nline 2\n\nSecond paragraph & symbols <ok>.", encoding="utf-8")

        existing_epub = self.root / "existing.epub"
        to_epub.build_epub(existing_epub, "Existing Book", "<p>Already an EPUB.</p>")

        rc, result = self._run_cli([
            "convert",
            str(txt_file),
            str(existing_epub),
            "--out",
            str(self.out_dir),
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        self.assertEqual(len(result["converted"]), 2)

        by_kind = {item["kind"]: item for item in result["converted"]}
        self.assertIn("text", by_kind)
        self.assertIn("epub", by_kind)

        txt_xhtml = assert_valid_epub3(self, Path(by_kind["text"]["epub_path"]), "my_notes")
        self.assertIn("First paragraph line 1<br/>line 2", txt_xhtml)
        self.assertIn("Second paragraph &amp; symbols &lt;ok&gt;.", txt_xhtml)

        epub_xhtml = assert_valid_epub3(self, Path(by_kind["epub"]["epub_path"]), "Existing Book")
        self.assertIn("Already an EPUB.", epub_xhtml)

    def test_convert_reports_error_on_missing_or_unsupported_file(self) -> None:
        bad_file = self.root / "data.csv"
        bad_file.write_text("a,b\n1,2\n", encoding="utf-8")

        rc, result = self._run_cli([
            "convert",
            str(self.root / "does_not_exist.md"),
            str(bad_file),
            "--out",
            str(self.out_dir),
        ])
        self.assertEqual(rc, 1)
        self.assertEqual(result["converted"], [])
        self.assertEqual(len(result["errors"]), 2)


class FetchDecodingTests(unittest.TestCase):
    def _fetch_title(self, raw: bytes, content_type: str | None) -> str:
        resp = to_epub.requests.Response()
        resp.status_code = 200
        resp.url = "https://example.com/article"
        resp.raw = io.BytesIO(raw)
        if content_type:
            resp.headers["Content-Type"] = content_type
        resp.encoding = to_epub.requests.utils.get_encoding_from_headers(resp.headers)
        with mock.patch.object(to_epub.requests, "get", return_value=resp):
            article, err = to_epub.fetch_url_article(resp.url)
        self.assertIsNone(err)
        assert article is not None
        return article["title"]

    def test_charset_handling(self) -> None:
        page = "<html><head>{}<title>Größe</title></head><body><p>Übung</p></body></html>"
        plain = page.format("")
        declared = page.format('<meta charset="iso-8859-1">')
        cases = [
            ("utf-8 without header charset", plain.encode("utf-8"), "text/html"),
            ("utf-8 without content type", plain.encode("utf-8"), None),
            ("latin-1 from header", plain.encode("latin-1"), "text/html; charset=ISO-8859-1"),
            ("latin-1 from meta tag", declared.encode("latin-1"), "text/html"),
        ]
        for name, raw, content_type in cases:
            with self.subTest(name):
                self.assertEqual(self._fetch_title(raw, content_type), "Größe")


class PipelineDeduplicationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.state_file = self.root / "sent.json"
        self.out_dir = self.root / "out"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_state_prepare_record_deduplication_cycle(self) -> None:
        # 1. Initial state creates empty sent.json
        rc, st0 = self._run_cli(["state", "--state-file", str(self.state_file)])
        self.assertEqual(rc, 0)
        self.assertEqual(st0["count"], 0)
        self.assertTrue(self.state_file.exists())

        # 2. Prepare manifest with content items, including an intra-batch URL duplicate
        manifest_path = self.root / "manifest.json"
        manifest = {
            "items": [
                {
                    "kind": "content",
                    "title": "Weekly Essay",
                    "format": "markdown",
                    "body": "## Section\n\nA clean essay body for offline reading.",
                    "url": "https://example.com/essay/?utm_source=newsletter&id=42",
                    "bookmark_id": "bm-100",
                    "author": "Writer One",
                },
                {
                    "kind": "content",
                    "title": "Weekly Essay (duplicate with tracking params)",
                    "format": "markdown",
                    "body": "Duplicate body should be skipped.",
                    "url": "https://example.com/essay?id=42&fbclid=abc123",
                    "bookmark_id": "bm-101",
                },
                {
                    "kind": "content",
                    "title": "Plain Note",
                    "format": "text",
                    "body": "Paragraph one.\n\nParagraph two.",
                    "email_message_id": "msg-555",
                },
            ]
        }
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

        rc, prep1 = self._run_cli([
            "prepare",
            "--manifest",
            str(manifest_path),
            "--state-file",
            str(self.state_file),
            "--out-dir",
            str(self.out_dir),
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(len(prep1["ready"]), 2)
        self.assertEqual(len(prep1["skipped_duplicate"]), 1)
        self.assertEqual(prep1["errors"], [])

        for item in prep1["ready"]:
            assert_valid_epub3(self, Path(item["epub_path"]), item["title"])

        # 3. Record prepared items with explicit UTC timezone
        rc, rec1 = self._run_cli([
            "record",
            "--prepared",
            prep1["prepared_file"],
            "--state-file",
            str(self.state_file),
            "--tz",
            "UTC",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(rec1["added"], 2)
        self.assertEqual(rec1["skipped_existing"], 0)
        self.assertEqual(rec1["total"], 2)

        saved = json.loads(self.state_file.read_text(encoding="utf-8"))
        self.assertEqual(len(saved["items"]), 2)
        self.assertTrue(saved["items"][0]["sent_at"].endswith("+00:00"))
        self.assertNotIn("to", saved["items"][0])

        # 4. Recording the same prepared.json again is idempotent
        rc, rec2 = self._run_cli([
            "record",
            "--prepared",
            prep1["prepared_file"],
            "--state-file",
            str(self.state_file),
            "--tz",
            "UTC",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(rec2["added"], 0)
        self.assertEqual(rec2["skipped_existing"], 2)
        self.assertEqual(rec2["total"], 2)

        # 5. State reflects recorded IDs and normalized URL
        rc, st1 = self._run_cli(["state", "--state-file", str(self.state_file)])
        self.assertEqual(rc, 0)
        self.assertEqual(st1["count"], 2)
        self.assertEqual(st1["bookmark_ids"], ["bm-100"])
        self.assertEqual(st1["latest_bookmark_id"], "bm-100")
        self.assertEqual(st1["email_message_ids"], ["msg-555"])
        self.assertEqual(st1["urls"], ["https://example.com/essay?id=42"])

        # 6. Running prepare again skips everything as duplicate
        rc, prep2 = self._run_cli([
            "prepare",
            "--manifest",
            str(manifest_path),
            "--state-file",
            str(self.state_file),
            "--out-dir",
            str(self.out_dir),
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(len(prep2["ready"]), 0)
        self.assertEqual(len(prep2["skipped_duplicate"]), 3)


class DependencyHintTests(unittest.TestCase):
    def test_missing_dependency_prints_install_hint(self) -> None:
        with mock.patch.object(to_epub, "_MISSING_DEPS", ["requests", "beautifulsoup4"]):
            with self.assertRaises(SystemExit) as ctx:
                to_epub._ensure_dependencies(require_requests=True)
            msg = str(ctx.exception)
            self.assertIn("requests", msg)
            self.assertIn("beautifulsoup4", msg)
            self.assertIn("pip install -r scripts/requirements.txt", msg)

    def test_cli_help_runs_cleanly_as_subprocess(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0)
        self.assertIn("convert", proc.stdout)
        self.assertIn("prepare", proc.stdout)
        self.assertIn("record", proc.stdout)
        self.assertIn("state", proc.stdout)


class CoverAndNewspaperTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out_dir = self.root / "epubs"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_single_article_generates_monochrome_cover_and_ncx(self) -> None:
        md_file = self.root / "essay.md"
        body_words = " ".join(["reading"] * 460)  # ~2 min read
        md_file.write_text(
            f"""---
title: Quiet Interfaces for E-Ink
author: Ada Lovelace
source: The Analytical Review
date: 2026-12-25
---

{body_words}
""",
            encoding="utf-8",
        )

        rc, result = self._run_cli(["convert", str(md_file), "--out", str(self.out_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        epub_path = Path(result["converted"][0]["epub_path"])
        content_xhtml = assert_valid_epub3(self, epub_path, "Quiet Interfaces for E-Ink")

        self.assertIn("2 min read", content_xhtml)
        self.assertIn("story-header", content_xhtml)

        with zipfile.ZipFile(epub_path, "r") as zf:
            names = set(zf.namelist())
            self.assertIn("OEBPS/cover.xhtml", names)
            self.assertIn("OEBPS/toc.ncx", names)
            self.assertTrue(
                "OEBPS/cover.svg" in names or "OEBPS/cover.png" in names,
                f"Expected cover.svg or cover.png in {names}",
            )
            ET.fromstring(zf.read("OEBPS/cover.xhtml"))
            ncx = ET.fromstring(zf.read("OEBPS/toc.ncx"))
            nav_points = ncx.findall(".//{http://www.daisy.org/z3986/2005/ncx/}navPoint")
            self.assertEqual(len(nav_points), 1)

            opf_text = zf.read("OEBPS/content.opf").decode("utf-8")
            self.assertIn('properties="cover-image"', opf_text)
            self.assertIn('name="cover" content="cover-image"', opf_text)
            self.assertIn('toc="ncx"', opf_text)

            css_text = zf.read("OEBPS/style.css").decode("utf-8")
            self.assertIn("max-width: 100%", css_text)
            self.assertIn(".masthead", css_text)

        # Pure-Python SVG generator always works without Pillow and contains all card fields.
        svg = to_epub.generate_article_cover_svg(
            "Quiet Interfaces for E-Ink",
            source="The Analytical Review",
            author="Ada Lovelace",
            date="2026-12-25",
            word_count=2760,
        )
        ET.fromstring(svg.encode("utf-8"))
        self.assertIn("THE ANALYTICAL REVIEW", svg)
        self.assertIn("Quiet Interfaces", svg)
        self.assertIn("DEC 25, 2026", svg)
        self.assertIn("12 MIN READ", svg)
        self.assertIn("By Ada Lovelace", svg)

    def test_single_article_no_cover_flag_omits_cover_files(self) -> None:
        txt_file = self.root / "short.txt"
        txt_file.write_text("Just a short note without a cover.", encoding="utf-8")

        rc, result = self._run_cli(["convert", str(txt_file), "--out", str(self.out_dir), "--no-cover"])
        self.assertEqual(rc, 0)
        epub_path = Path(result["converted"][0]["epub_path"])
        assert_valid_epub3(self, epub_path, "short")

        with zipfile.ZipFile(epub_path, "r") as zf:
            names = set(zf.namelist())
            self.assertNotIn("OEBPS/cover.xhtml", names)
            self.assertNotIn("OEBPS/cover.svg", names)
            self.assertNotIn("OEBPS/cover.png", names)
            self.assertIn("OEBPS/toc.ncx", names)

    def test_convert_newspaper_daily_edition_from_multiple_files(self) -> None:
        s1 = self.root / "story1.md"
        s1.write_text(
            "---\ntitle: The Future of Paper Screens\nauthor: Alan Turing\nsource: E-Ink Times\n---\n\n"
            + (" ".join(["epaper"] * 460)),
            encoding="utf-8",
        )
        s2 = self.root / "story2.html"
        s2.write_text(
            """<!DOCTYPE html><html><head>
            <meta property="og:title" content="Slow Reading in a Fast World"/>
            <meta property="og:site_name" content="Calm Quarterly"/>
            <meta name="author" content="Grace Hopper"/>
            </head><body><article><p>"""
            + (" ".join(["focus"] * 690))
            + "</p></article></body></html>",
            encoding="utf-8",
        )
        s3 = self.root / "story3.txt"
        s3.write_text("A brief dispatch from the morning desk.\n\nSecond paragraph.", encoding="utf-8")

        rc, result = self._run_cli([
            "convert",
            str(s1),
            str(s2),
            str(s3),
            "--newspaper",
            "--date",
            "2026-12-25",
            "--out",
            str(self.out_dir),
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        self.assertEqual(len(result["converted"]), 1)

        bundle = result["converted"][0]
        self.assertEqual(bundle["kind"], "newspaper")
        self.assertEqual(bundle["story_count"], 3)
        self.assertEqual(bundle["date"], "2026-12-25")
        epub_path = Path(bundle["epub_path"])
        self.assertTrue(epub_path.exists())

        with zipfile.ZipFile(epub_path, "r") as zf:
            self.assertIsNone(zf.testzip())
            first = zf.infolist()[0]
            self.assertEqual(first.filename, "mimetype")
            self.assertEqual(first.compress_type, zipfile.ZIP_STORED)

            names = set(zf.namelist())
            for req in (
                "META-INF/container.xml",
                "OEBPS/content.opf",
                "OEBPS/nav.xhtml",
                "OEBPS/toc.ncx",
                "OEBPS/style.css",
                "OEBPS/cover.xhtml",
                "OEBPS/frontpage.xhtml",
                "OEBPS/story_01.xhtml",
                "OEBPS/story_02.xhtml",
                "OEBPS/story_03.xhtml",
            ):
                self.assertIn(req, names)

            # Parse every XML/XHTML document in the bundle.
            opf = ET.fromstring(zf.read("OEBPS/content.opf"))
            self.assertEqual(opf.attrib.get("version"), "3.0")
            dc_title = opf.find(".//{http://purl.org/dc/elements/1.1/}title")
            self.assertIsNotNone(dc_title)
            self.assertEqual(dc_title.text, "The Daily Edition — 2026-12-25")

            # Verify NCX has Front Page + all 3 stories for KOReader chapter ticks.
            ncx = ET.fromstring(zf.read("OEBPS/toc.ncx"))
            nav_points = ncx.findall(".//{http://www.daisy.org/z3986/2005/ncx/}navPoint")
            self.assertEqual(len(nav_points), 4)
            ncx_srcs = [
                np.find("{http://www.daisy.org/z3986/2005/ncx/}content").attrib["src"]
                for np in nav_points
            ]
            self.assertEqual(
                ncx_srcs,
                ["frontpage.xhtml", "story_01.xhtml", "story_02.xhtml", "story_03.xhtml"],
            )

            # Verify EPUB 3 nav.xhtml lists Front Page + all 3 stories.
            nav_text = zf.read("OEBPS/nav.xhtml").decode("utf-8")
            ET.fromstring(nav_text.encode("utf-8"))
            self.assertIn('href="story_01.xhtml"', nav_text)
            self.assertIn('href="story_02.xhtml"', nav_text)
            self.assertIn('href="story_03.xhtml"', nav_text)
            self.assertIn("The Future of Paper Screens", nav_text)
            self.assertIn("Slow Reading in a Fast World", nav_text)

            # Verify front page and per-story section headers & reading-time badges.
            front_text = zf.read("OEBPS/frontpage.xhtml").decode("utf-8")
            ET.fromstring(front_text.encode("utf-8"))
            self.assertIn("Friday, December 25, 2026", front_text)
            self.assertIn("3 stories", front_text)
            self.assertIn('href="story_01.xhtml"', front_text)

            story1_text = zf.read("OEBPS/story_01.xhtml").decode("utf-8")
            ET.fromstring(story1_text.encode("utf-8"))
            self.assertIn("Story 1 of 3", story1_text)
            self.assertIn("E-Ink Times", story1_text)
            self.assertIn("2 min read", story1_text)

            story2_text = zf.read("OEBPS/story_02.xhtml").decode("utf-8")
            ET.fromstring(story2_text.encode("utf-8"))
            self.assertIn("Story 2 of 3", story2_text)
            self.assertIn("3 min read", story2_text)

        # Verify pure-Python newspaper cover SVG directly.
        svg = to_epub.generate_newspaper_cover_svg(
            "The Daily Edition",
            [
                {"title": "The Future of Paper Screens", "source": "E-Ink Times", "author": "Alan Turing", "word_count": 920},
                {"title": "Slow Reading in a Fast World", "source": "Calm Quarterly", "word_count": 690},
            ],
            date="2026-12-25",
        )
        ET.fromstring(svg.encode("utf-8"))
        self.assertIn("THE DAILY EDITION", svg)
        self.assertIn("FRIDAY, DECEMBER 25, 2026", svg)
        self.assertIn("2 STORIES", svg)
        self.assertIn("IN THIS EDITION", svg)
        self.assertIn("The Future of Paper Screens", svg)
        self.assertIn("Slow Reading in a Fast World", svg)

    def test_prepare_newspaper_and_record_deduplication(self) -> None:
        state_file = self.root / "sent.json"
        manifest_path = self.root / "daily.json"
        manifest = {
            "items": [
                {
                    "kind": "content",
                    "title": "Morning Brief",
                    "format": "markdown",
                    "body": "First story body for the morning edition.",
                    "source": "Morning Desk",
                    "url": "https://example.com/brief",
                    "bookmark_id": "bm-1",
                },
                {
                    "kind": "content",
                    "title": "Deep Dive",
                    "format": "text",
                    "body": "Second story body with thoughtful analysis.",
                    "source": "Longform Weekly",
                    "url": "https://example.com/deep-dive",
                    "bookmark_id": "bm-2",
                },
            ]
        }
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

        rc, prep1 = self._run_cli([
            "prepare",
            "--manifest",
            str(manifest_path),
            "--state-file",
            str(state_file),
            "--out-dir",
            str(self.out_dir),
            "--newspaper",
            "--title",
            "Morning Dispatch",
            "--date",
            "2026-12-25",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(prep1["errors"], [])
        self.assertEqual(len(prep1["ready"]), 1)
        self.assertEqual(prep1["ready"][0]["kind"], "newspaper")
        self.assertEqual(prep1["ready"][0]["story_count"], 2)
        self.assertTrue(Path(prep1["ready"][0]["epub_path"]).exists())

        # Record marks both individual stories as delivered.
        rc, rec = self._run_cli([
            "record",
            "--prepared",
            prep1["prepared_file"],
            "--state-file",
            str(state_file),
            "--tz",
            "UTC",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(rec["added"], 2)

        # Re-running prepare skips both stories as duplicates and produces no empty bundle.
        rc, prep2 = self._run_cli([
            "prepare",
            "--manifest",
            str(manifest_path),
            "--state-file",
            str(state_file),
            "--out-dir",
            str(self.out_dir),
            "--newspaper",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(prep2["ready"], [])
        self.assertEqual(len(prep2["skipped_duplicate"]), 2)


LONG_HTML = "<p>" + "word " * 300 + "</p>"
EXCERPT = "This excerpt " + "has several plain words " * 8


def rss_feed(items: str) -> bytes:
    return (
        '<?xml version="1.0" encoding="UTF-8"?><rss version="2.0" '
        'xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:media="http://search.yahoo.com/mrss/"><channel><title>Example Feed</title>'
        f"<link>https://example.com</link>{items}</channel></rss>"
    ).encode("utf-8")


def rss_item(n: int, *, body: str = LONG_HTML, date: str = "") -> str:
    pub = f"<pubDate>{date}</pubDate>" if date else ""
    return (
        f"<item><title>Story {n}</title><link>https://example.com/{n}</link><guid>g{n}</guid>{pub}"
        f"<description><![CDATA[{body}]]></description></item>"
    )


class FeedTests(unittest.TestCase):
    URL = "https://example.com/feed.xml"

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _feed(self, raw: bytes, name: str = "feed.xml") -> str:
        path = self.root / name
        path.write_bytes(raw)
        return str(path)

    def _run(self, *argv: str) -> tuple[int, dict]:
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            rc = to_epub.main(list(argv))
        return rc, json.loads(out.getvalue())

    def _prepare(self, *argv: str) -> tuple[int, dict]:
        return self._run(
            "prepare", "--state-file", str(self.root / "sent.json"), "--out-dir", str(self.root / "out"), *argv
        )

    def _items(self, raw: bytes, **kwargs) -> list[dict]:
        title, entries = to_epub.parse_feed(raw, self.URL)
        return to_epub.feed_entries_to_items(title, entries, feed_url=self.URL, **kwargs)

    def test_rss_prefers_content_encoded(self) -> None:
        raw = rss_feed(
            "<item><title>A &amp;amp; &lt;em&gt;B&lt;/em&gt;</title><media:title>Wrong</media:title>"
            "<link>/a</link><dc:creator>Ann</dc:creator><pubDate>Fri, 25 Dec 2026 10:00:00 +0100</pubDate>"
            f"<description>Short</description><content:encoded><![CDATA[{LONG_HTML}]]></content:encoded></item>"
        )
        item = self._items(raw)[0]
        self.assertEqual(item["kind"], "content")
        self.assertEqual(item["title"], "A & B")
        self.assertEqual(item["url"], "https://example.com/a")
        self.assertEqual((item["author"], item["source"], item["date"]), ("Ann", "Example Feed", "2026-12-25"))
        self.assertIn("word word", item["body"])

    def test_atom_html_xhtml_and_text_content(self) -> None:
        raw = f"""<feed xmlns="http://www.w3.org/2005/Atom"><title>Atom Blog</title><author><name>Bo</name></author>
          <entry><title type="html">&lt;b&gt;One&lt;/b&gt;</title><id>1</id><updated>2026-12-25T08:00:00.1234Z</updated>
            <link rel="self" href="https://example.com/self"/><link href="/one"/>
            <content type="html"><![CDATA[{LONG_HTML}]]></content></entry>
          <entry><title>Two</title><id>2</id><published>2026-12-24T08:00:00Z</published>
            <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Para <em>two</em></p></div></content></entry>
          <entry><title>Three</title><id>3</id><published>2026-12-23T08:00:00Z</published>
            <summary>1 &lt; 2</summary></entry></feed>""".encode("utf-8")
        one, two, three = self._items(raw)
        self.assertEqual((one["title"], one["url"], one["author"]), ("One", "https://example.com/one", "Bo"))
        self.assertEqual(one["date"], "2026-12-25")
        self.assertIn("<p>Para <em>two</em></p>", two["body"])
        self.assertEqual(three["body"], "1 &lt; 2")

    def test_limit_and_since_hours(self) -> None:
        now = datetime.now(timezone.utc)
        dates = [format_datetime(now - timedelta(hours=h)) for h in (72, 1, 30)]
        raw = rss_feed("".join(rss_item(n, date=d) for n, d in enumerate(dates)))
        self.assertEqual([i["title"] for i in self._items(raw)], ["Story 1", "Story 2", "Story 0"])
        self.assertEqual([i["title"] for i in self._items(raw, limit=1)], ["Story 1"])
        self.assertEqual([i["title"] for i in self._items(raw, since_hours=48)], ["Story 1", "Story 2"])
        self.assertEqual(len(self._items(rss_feed(rss_item(1)), since_hours=1)), 1, "undated entries are kept")

    def test_excerpt_fetches_full_article_and_falls_back(self) -> None:
        feed = self._feed(rss_feed(rss_item(1, body=EXCERPT)))
        article = {
            "title": "Page title", "author": "", "date": "", "source": "example.com",
            "body_xhtml": LONG_HTML, "plain_text": "word " * 300, "word_count": 300,
        }
        for fetched, words in (((article, None), 300), ((None, "HTTP 403"), len(EXCERPT.split()))):
            with self.subTest(words=words), mock.patch.object(to_epub, "fetch_url_article", return_value=fetched):
                rc, res = self._prepare("--rss", feed)
                self.assertEqual(rc, 0)
                self.assertEqual(res["ready"][0]["word_count"], words)
                self.assertEqual(res["ready"][0]["title"], "Story 1")

        with mock.patch.object(to_epub, "fetch_url_article") as fetch:
            self._prepare("--rss", feed, "--no-fetch-full")
        fetch.assert_not_called()

        tiny = self._feed(rss_feed(rss_item(2, body="Comments")), "tiny.xml")
        with mock.patch.object(to_epub, "fetch_url_article", return_value=(None, "HTTP 403")):
            _, res = self._prepare("--rss", tiny)
        self.assertEqual(res["ready"], [])
        self.assertEqual(res["skipped_unreadable"][0]["reason"], "HTTP 403")

    def test_daily_runs_deliver_only_new_entries(self) -> None:
        feed = self._feed(rss_feed(rss_item(1) + rss_item(2) + rss_item(3)))
        manifest = self.root / "feeds.json"
        manifest.write_text(json.dumps({"items": [{"kind": "rss", "url": feed, "limit": 2}]}), encoding="utf-8")
        args = ("--manifest", str(manifest), "--newspaper", "--date", "2026-12-25")

        _, first = self._prepare(*args)
        self.assertEqual(first["ready"][0]["stories"], ["Story 1", "Story 2"])
        _, rec = self._run(
            "record", "--prepared", first["prepared_file"], "--state-file", str(self.root / "sent.json")
        )
        self.assertEqual(rec["added"], 2)

        _, second = self._prepare(*args)
        self.assertEqual(second["ready"], [], "older entries beyond the limit must not backfill")

        self._feed(rss_feed(rss_item(4) + rss_item(1) + rss_item(2)))
        _, third = self._prepare(*args)
        self.assertEqual(third["ready"][0]["stories"], ["Story 4"])

    def test_entries_without_unique_links_use_feed_entry_id(self) -> None:
        same = "".join(
            f"<item><title>v{n}</title><link>https://example.com/changelog#v{n}</link>"
            f"<description>{LONG_HTML.replace('<', '&lt;')}</description></item>"
            for n in (1, 2)
        )
        feed = self._feed(rss_feed(same))
        _, res = self._prepare("--rss", feed)
        self.assertEqual([e["title"] for e in res["ready"]], ["v1", "v2"])
        self._run("record", "--prepared", res["prepared_file"], "--state-file", str(self.root / "sent.json"))
        _, state = self._run("state", "--state-file", str(self.root / "sent.json"))
        self.assertEqual(len(state["feed_entry_ids"]), 2)
        _, again = self._prepare("--rss", feed)
        self.assertEqual(again["ready"], [])

    def test_bad_feed_does_not_stop_good_feed(self) -> None:
        good = self._feed(rss_feed(rss_item(1)))
        bad = self._feed(b"<rss><channel><item>", "bad.xml")
        page = self._feed(b"<html><body>Hi</body></html>", "page.xml")
        entity = self._feed(b'<!DOCTYPE r [<!ENTITY a "b">]><rss/>', "entity.xml")
        rc, res = self._prepare("--rss", bad, "--rss", page, "--rss", entity, "--rss", good)
        self.assertEqual(rc, 0)
        self.assertEqual(len(res["ready"]), 1)
        messages = " ".join(e["error"] for e in res["errors"])
        for expected in ("Malformed feed XML", "Not an RSS or Atom feed", "XML entities"):
            self.assertIn(expected, messages)
        rc, res = self._run(
            "fetch-rss", bad, "--out", str(self.root / "m.json"), "--state-file", str(self.root / "none.json")
        )
        self.assertEqual((rc, res["added"], len(res["errors"])), (1, 0, 1))

    def test_fetch_rss_appends_to_manifest_and_convert_accepts_rss(self) -> None:
        feed = self._feed(rss_feed(rss_item(1) + rss_item(2)))
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps({"items": [
            {"kind": "url", "url": "https://example.com/1", "bookmark_id": "b1"},
        ]}), encoding="utf-8")
        rc, res = self._run(
            "fetch-rss", feed, "--out", str(manifest), "--append", "--state-file", str(self.root / "none.json")
        )
        self.assertEqual((rc, res["added"], res["skipped_duplicate"], res["total"]), (0, 1, 1, 2))
        rc, res = self._run("convert", "--rss", feed, "--limit", "1", "--out", str(self.root / "conv"))
        self.assertEqual((rc, res["converted"][0]["title"]), (0, "Story 1"))


class SendKindleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.epub1 = self.root / "Daily Edition - 2026-12-25.epub"
        to_epub.build_epub(self.epub1, "Daily Edition", "<p>Front page story for Kindle.</p>")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(
        self,
        argv: list[str],
        env_overrides: dict[str, str] | None = None,
    ) -> tuple[int, dict, str]:
        clean_env = {
            k: v
            for k, v in os.environ.items()
            if k not in {
                "KINDLE_EMAIL",
                "SMTP_HOST",
                "SMTP_PORT",
                "SMTP_SSL",
                "SMTP_USER",
                "SMTP_PASSWORD",
                "SMTP_FROM",
            }
        }
        if env_overrides:
            clean_env.update(env_overrides)
        out_buf = io.StringIO()
        err_buf = io.StringIO()
        with mock.patch.dict(os.environ, clean_env, clear=True):
            with redirect_stdout(out_buf), redirect_stderr(err_buf):
                rc = to_epub.main(argv)
        return rc, json.loads(out_buf.getvalue()), err_buf.getvalue()

    def test_send_kindle_starttls_and_mime_headers(self) -> None:
        mock_server = mock.MagicMock()
        mock_smtp_cls = mock.MagicMock()
        mock_smtp_cls.return_value.__enter__.return_value = mock_server

        with mock.patch.object(to_epub.smtplib, "SMTP", mock_smtp_cls):
            rc, result, err = self._run_cli([
                "send-kindle",
                str(self.epub1),
                "--kindle-email",
                "reader@kindle.com",
                "--from-email",
                "approved@example.com",
                "--smtp-host",
                "smtp.example.com",
                "--smtp-user",
                "mailer@example.com",
                "--smtp-password",
                "app-secret-pass",
                "--subject",
                "Evening Magazine",
            ])

        self.assertEqual(rc, 0, err)
        self.assertEqual(result["status"], "sent")
        self.assertFalse(result["dry_run"])  # pragma: allowlist secret
        self.assertEqual(result["to"], "reader@kindle.com")
        self.assertEqual(result["from"], "approved@example.com")
        self.assertEqual(result["smtp_port"], 587)
        self.assertFalse(result["smtp_ssl"])  # pragma: allowlist secret
        self.assertEqual(result["attachment_count"], 1)
        self.assertEqual(result["warnings"], [])
        self.assertNotIn("app-secret-pass", json.dumps(result))

        mock_smtp_cls.assert_called_once_with("smtp.example.com", 587, timeout=30)
        self.assertGreaterEqual(mock_server.ehlo.call_count, 2)
        mock_server.starttls.assert_called_once()
        mock_server.login.assert_called_once_with("mailer@example.com", "app-secret-pass")
        mock_server.send_message.assert_called_once()

        sent_msg = mock_server.send_message.call_args[0][0]
        self.assertEqual(sent_msg["To"], "reader@kindle.com")
        self.assertEqual(sent_msg["From"], "approved@example.com")
        self.assertEqual(sent_msg["Subject"], "Evening Magazine")
        attachments = list(sent_msg.iter_attachments())
        self.assertEqual(len(attachments), 1)
        self.assertEqual(attachments[0].get_content_type(), "application/epub+zip")
        self.assertEqual(attachments[0].get_filename(), self.epub1.name)
        self.assertEqual(attachments[0].get_payload(decode=True), self.epub1.read_bytes())

    def test_send_kindle_smtp_ssl_default_port_465_and_env_vars(self) -> None:
        mock_server = mock.MagicMock()
        mock_ssl_cls = mock.MagicMock()
        mock_ssl_cls.return_value.__enter__.return_value = mock_server

        env = {
            "KINDLE_EMAIL": "reader@kindle.com",
            "SMTP_HOST": "smtp.fastmail.com",
            "SMTP_USER": "sender@example.com",
            "SMTP_PASSWORD": "env-app-password",
        }
        with mock.patch.object(to_epub.smtplib, "SMTP_SSL", mock_ssl_cls):
            rc, result, err = self._run_cli(["send-kindle", str(self.epub1), "--smtp-ssl"], env_overrides=env)

        self.assertEqual(rc, 0, err)
        self.assertEqual(result["status"], "sent")
        self.assertEqual(result["smtp_port"], 465)
        self.assertTrue(result["smtp_ssl"])
        self.assertEqual(result["from"], "sender@example.com")
        mock_ssl_cls.assert_called_once()
        args, kwargs = mock_ssl_cls.call_args
        self.assertEqual(args, ("smtp.fastmail.com", 465))
        self.assertEqual(kwargs["timeout"], 30)
        self.assertIn("context", kwargs)
        mock_server.login.assert_called_once_with("sender@example.com", "env-app-password")
        mock_server.send_message.assert_called_once()

    def test_send_kindle_dry_run_skips_smtp_and_warns_non_kindle_domain(self) -> None:
        with mock.patch.object(to_epub.smtplib, "SMTP") as mock_smtp, \
             mock.patch.object(to_epub.smtplib, "SMTP_SSL") as mock_ssl:
            rc, result, err = self._run_cli([
                "send-kindle",
                str(self.epub1),
                "--kindle-email",
                "custom-alias@example.com",
                "--dry-run",
            ])

        self.assertEqual(rc, 0)
        self.assertEqual(result["status"], "dry_run")
        self.assertTrue(result["dry_run"])
        self.assertEqual(result["to"], "custom-alias@example.com")
        self.assertEqual(result["attachment_count"], 1)
        self.assertEqual(result["attachments"][0]["filename"], self.epub1.name)
        self.assertEqual(result["attachments"][0]["size_bytes"], self.epub1.stat().st_size)
        self.assertEqual(len(result["warnings"]), 1)
        self.assertIn("@kindle.com", result["warnings"][0])
        self.assertIn("@kindle.com", err)
        mock_smtp.assert_not_called()
        mock_ssl.assert_not_called()

    def test_send_kindle_rejects_legacy_mobi_and_non_epub(self) -> None:
        mobi = self.root / "legacy.mobi"
        mobi.write_bytes(b"fake mobi content")
        rc_mobi, res_mobi, _ = self._run_cli([
            "send-kindle",
            str(mobi),
            "--kindle-email",
            "reader@kindle.com",
            "--dry-run",
        ])
        self.assertEqual(rc_mobi, 1)
        self.assertEqual(res_mobi["status"], "error")
        self.assertIn("deprecated", res_mobi["error"].lower())
        self.assertIn(".epub", res_mobi["error"].lower())

        txt = self.root / "notes.txt"
        txt.write_text("plain text", encoding="utf-8")
        rc_txt, res_txt, _ = self._run_cli([
            "send-kindle",
            str(txt),
            "--kindle-email",
            "reader@kindle.com",
            "--dry-run",
        ])
        self.assertEqual(rc_txt, 1)
        self.assertIn(".epub", res_txt["error"].lower())

    def test_send_kindle_enforces_50mb_limit(self) -> None:
        with mock.patch.object(to_epub, "KINDLE_MAX_EMAIL_BYTES", 100):
            rc, result, _ = self._run_cli([
                "send-kindle",
                str(self.epub1),
                "--kindle-email",
                "reader@kindle.com",
                "--dry-run",
            ])
        self.assertEqual(rc, 1)
        self.assertEqual(result["status"], "error")
        self.assertIn("50 MB", result["error"])

    def test_send_kindle_enforces_25_attachment_limit(self) -> None:
        epubs = []
        for idx in range(26):
            p = self.root / f"book_{idx:02d}.epub"
            p.write_bytes(self.epub1.read_bytes())
            epubs.append(str(p))

        rc, result, _ = self._run_cli([
            "send-kindle",
            *epubs,
            "--kindle-email",
            "reader@kindle.com",
            "--dry-run",
        ])
        self.assertEqual(rc, 1)
        self.assertEqual(result["status"], "error")
        self.assertIn("25", result["error"])

    def test_send_kindle_missing_credentials_and_auth_error(self) -> None:
        rc_host, res_host, _ = self._run_cli([
            "send-kindle",
            str(self.epub1),
            "--kindle-email",
            "reader@kindle.com",
        ])
        self.assertEqual(rc_host, 1)
        self.assertIn("SMTP_HOST", res_host["error"])

        rc_pass, res_pass, _ = self._run_cli([
            "send-kindle",
            str(self.epub1),
            "--kindle-email",
            "reader@kindle.com",
            "--smtp-host",
            "smtp.example.com",
            "--smtp-user",
            "mailer@example.com",
        ])
        self.assertEqual(rc_pass, 1)
        self.assertIn("SMTP_PASSWORD", res_pass["error"])

        mock_server = mock.MagicMock()
        mock_server.login.side_effect = smtplib.SMTPAuthenticationError(535, b"Invalid credentials")
        mock_smtp_cls = mock.MagicMock()
        mock_smtp_cls.return_value.__enter__.return_value = mock_server

        with mock.patch.object(to_epub.smtplib, "SMTP", mock_smtp_cls):
            rc_auth, res_auth, _ = self._run_cli([
                "send-kindle",
                str(self.epub1),
                "--kindle-email",
                "reader@kindle.com",
                "--smtp-host",
                "smtp.gmail.com",
                "--smtp-user",
                "mailer@example.com",
                "--smtp-password",
                "wrong-pass",
            ])
        self.assertEqual(rc_auth, 1)
        self.assertIn("App Password", res_auth["error"])

    def test_convert_and_prepare_with_send_kindle_dry_run(self) -> None:
        md_file = self.root / "story.md"
        md_file.write_text("# Morning Dispatch\n\nA short article for Kindle.", encoding="utf-8")
        out_dir = self.root / "out"

        rc, conv_res, err = self._run_cli([
            "convert",
            str(md_file),
            "--newspaper",
            "--date",
            "2026-12-25",
            "--out",
            str(out_dir),
            "--send-kindle",
            "--kindle-email",
            "reader@kindle.com",
            "--dry-run",
        ])
        self.assertEqual(rc, 0, err)
        self.assertEqual(len(conv_res["converted"]), 1)
        self.assertEqual(conv_res["kindle_delivery"]["status"], "dry_run")
        self.assertEqual(conv_res["kindle_delivery"]["to"], "reader@kindle.com")
        self.assertEqual(conv_res["kindle_delivery"]["attachment_count"], 1)

        manifest_path = self.root / "manifest.json"
        manifest_path.write_text(json.dumps({
            "items": [{
                "kind": "content",
                "title": "Evening Essay",
                "format": "markdown",
                "body": "Body text for prepare + send-kindle.",
                "url": "https://example.com/evening-essay",
            }]
        }), encoding="utf-8")
        rc_p, prep_res, err_p = self._run_cli([
            "prepare",
            "--manifest",
            str(manifest_path),
            "--state-file",
            str(self.root / "sent.json"),
            "--out-dir",
            str(self.root / "prep_out"),
            "--newspaper",
            "--send-kindle",
            "--kindle-email",
            "reader@kindle.com",
            "--dry-run",
        ])
        self.assertEqual(rc_p, 0, err_p)
        self.assertEqual(prep_res["kindle_delivery"]["status"], "dry_run")
        self.assertEqual(prep_res["kindle_delivery"]["attachment_count"], 1)


class SetupKindleEmailSkillTests(unittest.TestCase):
    def test_skill_frontmatter_and_required_guidance(self) -> None:
        self.assertTrue(KINDLE_SKILL_MD.is_file(), f"Missing {KINDLE_SKILL_MD}")
        text = KINDLE_SKILL_MD.read_text(encoding="utf-8")
        self.assertTrue(text.startswith("---\n"), "SKILL.md must start with YAML frontmatter")
        parts = text.split("---\n", 2)
        self.assertGreaterEqual(len(parts), 3)
        frontmatter = parts[1]
        self.assertIn("name: setup-kindle-email", frontmatter)
        self.assertIn("description:", frontmatter)

        for required_phrase in (
            "@kindle.com",
            "Approved Personal Document E-mail List",
            "Personal Document Archiving",
            "48 hours",
            "50 MB",
            "25",
            "--newspaper",
            "send-kindle",
            "--dry-run",
            "skills/install-githubsync/scripts/to_epub.py",
        ):
            self.assertIn(required_phrase, text)

    def test_shared_files_are_symlinks_to_install_skill(self) -> None:
        for rel in ("scripts/to_epub.py", "scripts/requirements.txt", "references/sources-and-routine.md"):
            link = KINDLE_SKILL_DIR / rel
            self.assertTrue(link.is_symlink(), f"{link} must be a symlink")
            self.assertEqual(link.resolve(), (INSTALL_SKILL_DIR / rel).resolve())

    def test_each_skill_works_when_installed_alone(self) -> None:
        for skill in (INSTALL_SKILL_DIR, KINDLE_SKILL_DIR):
            with self.subTest(skill=skill.name), tempfile.TemporaryDirectory() as td:
                # Skill installers copy one folder and resolve symlinks into regular files.
                alone = Path(td) / skill.name
                shutil.copytree(skill, alone, ignore=shutil.ignore_patterns("__pycache__"))
                for target in re.findall(r"\]\(((?:references|scripts)/[^)#]+)\)", (alone / "SKILL.md").read_text("utf-8")):
                    self.assertTrue((alone / target).is_file(), target)
                self.assertTrue((alone / "references" / "sources-and-routine.md").is_file())
                proc = subprocess.run(
                    [sys.executable, str(alone / "scripts" / "to_epub.py"), "fetch-rss", "--help"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_documented_commands_parse(self) -> None:
        parser = to_epub.build_parser()
        checked = 0
        for doc in (INSTALL_SKILL_DIR / "SKILL.md", KINDLE_SKILL_MD, ROUTINE_MD, REPO_ROOT / "README.md"):
            for block in re.findall(r"```sh\n(.*?)```", doc.read_text(encoding="utf-8"), re.S):
                for line in block.replace("\\\n", " ").splitlines():
                    words = shlex.split(line, comments=True)
                    if len(words) > 1 and words[0] == "python3" and words[1].endswith("to_epub.py"):
                        with self.subTest(command=line), redirect_stderr(io.StringIO()):
                            parser.parse_args(words[2:])
                        checked += 1
        self.assertGreater(checked, 12)

    def test_routine_guide_covers_sources_and_agents(self) -> None:
        text = ROUTINE_MD.read_text(encoding="utf-8")
        for heading in (
            "### Email newsletters", "### X bookmarks & threads", "### RSS / Atom feeds",
            "### Grok Bot", "### Claude Code", "### Codex", "### Langdock", "GitHub Actions",
        ):
            self.assertIn(heading, text)
        for name in (INSTALL_SKILL_DIR / "SKILL.md", KINDLE_SKILL_MD):
            self.assertIn("references/sources-and-routine.md", name.read_text(encoding="utf-8"))

    def test_routine_guide_imap_script_builds_manifest(self) -> None:
        script = re.search(r"```python\n(.*?)```", ROUTINE_MD.read_text(encoding="utf-8"), re.S).group(1)
        msg = EmailMessage()
        msg["From"] = "Example Letter <news@example.com>"
        msg["Subject"] = "Weekly"
        msg["Message-ID"] = "<m1@example.com>"
        msg.set_content("plain")
        msg.add_alternative("<p>Hello reader</p>", subtype="html")
        box = mock.MagicMock()
        box.__enter__.return_value = box
        box.select.return_value = ("OK", [b"1"])
        box.search.return_value = ("OK", [b"1"])
        box.fetch.return_value = ("OK", [(b"1", msg.as_bytes())])
        env = {"IMAP_HOST": "h", "IMAP_USER": "u", "IMAP_PASSWORD": "p"}
        with tempfile.TemporaryDirectory() as td:
            cwd = os.getcwd()
            os.chdir(td)
            try:
                with mock.patch("imaplib.IMAP4_SSL", return_value=box), mock.patch.dict(os.environ, env):
                    exec(compile(script, "imap", "exec"), {})
                item = json.loads(Path("manifest.json").read_text(encoding="utf-8"))["items"][0]
            finally:
                os.chdir(cwd)
        self.assertEqual((item["title"], item["source"], item["format"]), ("Weekly", "Example Letter", "html"))
        self.assertEqual(item["email_message_id"], "<m1@example.com>")
        self.assertIn("Hello reader", item["body"])

    def test_both_script_paths_send(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            epub = Path(td) / "sample.epub"
            to_epub.build_epub(epub, "Sample", "<p>Hello Kindle.</p>")

            for script in (SCRIPT_PATH, KINDLE_SCRIPT_PATH):
                proc_help = subprocess.run(
                    [sys.executable, str(script), "send-kindle", "--help"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc_help.returncode, 0, proc_help.stderr)
                self.assertIn("--kindle-email", proc_help.stdout)
                self.assertIn("--dry-run", proc_help.stdout)

                proc_dry = subprocess.run(
                    [
                        sys.executable,
                        str(script),
                        "send-kindle",
                        str(epub),
                        "--kindle-email",
                        "reader@kindle.com",
                        "--dry-run",
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc_dry.returncode, 0, proc_dry.stderr)
                payload = json.loads(proc_dry.stdout)
                self.assertEqual(payload["status"], "dry_run")
                self.assertEqual(payload["to"], "reader@kindle.com")
                self.assertEqual(payload["attachment_count"], 1)


def _make_solid_png(width: int, height: int, gray: int = 128) -> bytes:
    """Create a minimal valid 8-bit grayscale PNG using only Python stdlib."""
    def _chunk(chunk_type: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0)
    raw_rows = b"".join(b"\x00" + bytes([gray] * width) for _ in range(height))
    idat = zlib.compress(raw_rows)
    return b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", idat) + _chunk(b"IEND", b"")


class EinkImagesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out_dir = self.root / "out"
        self.chart_png = _make_solid_png(120, 80, gray=96)
        self.pixel_png = _make_solid_png(1, 1, gray=255)
        self.requests_seen: list[str] = []

        chart_bytes = self.chart_png
        pixel_bytes = self.pixel_png
        seen = self.requests_seen

        class _Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                seen.append(self.path)
                if self.path == "/chart.png":
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(chart_bytes)))
                    self.end_headers()
                    self.wfile.write(chart_bytes)
                elif self.path == "/pixel.png":
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(pixel_bytes)))
                    self.end_headers()
                    self.wfile.write(pixel_bytes)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, format: str, *args) -> None:  # noqa: A002
                return

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self.base_url = f"http://127.0.0.1:{self.server.server_port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_html_and_markdown_embed_images_skip_tracking_pixels_and_fallback_on_404(self) -> None:
        html_file = self.root / "charts.html"
        html_file.write_text(
            f"""<!DOCTYPE html>
            <html><head><title>Chart Report</title></head>
            <body><article>
              <p>Quarterly metrics are shown below for e-ink readers.</p>
              <img src="{self.base_url}/chart.png" alt="Quarterly Revenue Chart" />
              <img src="{self.base_url}/pixel.png" alt="Tracker" />
              <img src="{self.base_url}/chart.png" width="10" height="10" alt="Spacer" />
              <img src="{self.base_url}/missing.png" alt="System Diagram" />
              <img src="{self.base_url}/missing2.png" />
            </article></body></html>""",
            encoding="utf-8",
        )

        rc, result = self._run_cli(["convert", str(html_file), "--out", str(self.out_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(result["errors"], [])
        epub_path = Path(result["converted"][0]["epub_path"])
        content_xhtml = assert_valid_epub3(self, epub_path, "Chart Report")

        # Valid chart embedded and rewritten; tracking pixel skipped; broken images fall back cleanly.
        self.assertRegex(content_xhtml, r'<img src="images/img_[0-9a-f]{12}\.png" alt="Quarterly Revenue Chart"/>')
        self.assertIn("[Figure: System Diagram — view online]", content_xhtml)
        self.assertIn("[Figure: view online]", content_xhtml)
        self.assertNotIn("Tracker", content_xhtml)
        self.assertNotIn("Spacer", content_xhtml)

        with zipfile.ZipFile(epub_path, "r") as zf:
            names = set(zf.namelist())
            img_entries = [n for n in names if n.startswith("OEBPS/images/")]
            self.assertEqual(len(img_entries), 1, f"Expected exactly 1 embedded image, got {img_entries}")
            opf_text = zf.read("OEBPS/content.opf").decode("utf-8")
            rel_href = img_entries[0].removeprefix("OEBPS/")
            self.assertIn(f'href="{rel_href}" media-type="image/png"', opf_text)
            css_text = zf.read("OEBPS/style.css").decode("utf-8")
            self.assertIn("display: block;", css_text)
            self.assertIn("margin: 1em auto;", css_text)

        # Markdown image syntax ![alt](url) also embeds images and falls back on 404.
        md_file = self.root / "diagram.md"
        md_file.write_text(
            f"# Architecture Notes\n\n"
            f"![Architecture Diagram]({self.base_url}/chart.png)\n\n"
            f"![Missing Sketch]({self.base_url}/nope.png)\n",
            encoding="utf-8",
        )
        rc_md, res_md = self._run_cli(["convert", str(md_file), "--out", str(self.out_dir)])
        self.assertEqual(rc_md, 0)
        md_epub = Path(res_md["converted"][0]["epub_path"])
        md_xhtml = assert_valid_epub3(self, md_epub, "Architecture Notes")
        self.assertRegex(md_xhtml, r'<img src="images/img_[0-9a-f]{12}\.png" alt="Architecture Diagram"/>')
        self.assertIn("[Figure: Missing Sketch — view online]", md_xhtml)
        with zipfile.ZipFile(md_epub, "r") as zf:
            img_entries = [n for n in zf.namelist() if n.startswith("OEBPS/images/")]
            self.assertEqual(len(img_entries), 1)

    def test_no_images_flag_skips_remote_image_fetching(self) -> None:
        self.requests_seen.clear()
        md_file = self.root / "offline.md"
        md_file.write_text(
            f"# Offline Article\n\nIntro text.\n\n![Chart]({self.base_url}/chart.png)\n",
            encoding="utf-8",
        )
        rc, result = self._run_cli([
            "convert", str(md_file), "--out", str(self.out_dir), "--no-images",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(self.requests_seen, [])
        epub_path = Path(result["converted"][0]["epub_path"])
        content_xhtml = assert_valid_epub3(self, epub_path, "Offline Article")
        self.assertNotIn("<img", content_xhtml)
        with zipfile.ZipFile(epub_path, "r") as zf:
            img_entries = [n for n in zf.namelist() if n.startswith("OEBPS/images/")]
            self.assertEqual(img_entries, [])

    def test_probe_image_stdlib_fallback_without_pillow(self) -> None:
        with mock.patch.object(to_epub, "Image", None):
            status, ext, mime, payload = to_epub._process_image_for_eink(self.chart_png)
            self.assertEqual((status, ext, mime), ("ok", "png", "image/png"))
            self.assertEqual(payload, self.chart_png)

            skip_status, _, _, _ = to_epub._process_image_for_eink(self.pixel_png)
            self.assertEqual(skip_status, "skip")

            fail_status, _, _, _ = to_epub._process_image_for_eink(b"not an image")
            self.assertEqual(fail_status, "fail")


class EditorialAndIssueCoverTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.out_dir = self.root / "out"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_editors_note_and_tldr_boxes_render_in_newspaper_and_single_epub(self) -> None:
        manifest_path = self.root / "edition.json"
        manifest = {
            "editors_note": "From manifest: three essays on calm computing.",
            "items": [
                {
                    "kind": "content",
                    "title": "Lead Essay",
                    "source": "Calm Review",
                    "author": "Ada Lovelace",
                    "format": "markdown",
                    "tldr": "E-ink screens reward slower, more deliberate reading.",
                    "body": " ".join(["calm"] * 460),
                },
                {
                    "kind": "content",
                    "title": "Second Essay",
                    "source": "Systems Journal",
                    "format": "text",
                    "tldr": "Small composable tools age better than monoliths.",
                    "body": " ".join(["systems"] * 690),
                },
            ],
        }
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

        # 1. Manifest editors_note + per-story tldr
        rc, res = self._run_cli([
            "convert",
            "--manifest", str(manifest_path),
            "--newspaper",
            "--date", "2026-12-25",
            "--out", str(self.out_dir),
            "--no-images",
        ])
        self.assertEqual(rc, 0)
        epub_path = Path(res["converted"][0]["epub_path"])
        with zipfile.ZipFile(epub_path, "r") as zf:
            front = zf.read("OEBPS/frontpage.xhtml").decode("utf-8")
            ET.fromstring(front.encode("utf-8"))
            self.assertIn('class="editors-note"', front)
            self.assertIn("Editor's Note", front)
            self.assertIn("From manifest: three essays on calm computing.", front)
            self.assertLess(front.index('class="editors-note"'), front.index('class="edition-toc"'))

            s1 = zf.read("OEBPS/story_01.xhtml").decode("utf-8")
            ET.fromstring(s1.encode("utf-8"))
            self.assertIn('class="tldr-box"', s1)
            self.assertIn("TL;DR · 2 min read", s1)
            self.assertIn("E-ink screens reward slower, more deliberate reading.", s1)
            self.assertLess(s1.index('class="story-header"'), s1.index('class="tldr-box"'))

            s2 = zf.read("OEBPS/story_02.xhtml").decode("utf-8")
            ET.fromstring(s2.encode("utf-8"))
            self.assertIn("TL;DR · 3 min read", s2)
            self.assertIn("Small composable tools age better than monoliths.", s2)

        # 2. CLI --editors-note overrides manifest editors_note
        rc2, res2 = self._run_cli([
            "convert",
            "--manifest", str(manifest_path),
            "--newspaper",
            "--date", "2026-12-25",
            "--editors-note", "CLI note overrides the manifest.",
            "--out", str(self.root / "out2"),
            "--no-images",
        ])
        self.assertEqual(rc2, 0)
        with zipfile.ZipFile(Path(res2["converted"][0]["epub_path"]), "r") as zf:
            front2 = zf.read("OEBPS/frontpage.xhtml").decode("utf-8")
            self.assertIn("CLI note overrides the manifest.", front2)
            self.assertNotIn("From manifest:", front2)

        # 3. Single article with --tldr CLI flag
        note = self.root / "single.md"
        note.write_text("# Solo Dispatch\n\n" + " ".join(["word"] * 230), encoding="utf-8")
        rc3, res3 = self._run_cli([
            "convert",
            str(note),
            "--tldr", "A concise one-sentence takeaway.",
            "--out", str(self.root / "out3"),
            "--no-images",
        ])
        self.assertEqual(rc3, 0)
        xhtml3 = assert_valid_epub3(self, Path(res3["converted"][0]["epub_path"]), "Solo Dispatch")
        self.assertIn('class="tldr-box"', xhtml3)
        self.assertIn("TL;DR · 1 min read", xhtml3)
        self.assertIn("A concise one-sentence takeaway.", xhtml3)

    def test_numbered_issue_cover_top_three_headlines_and_persistent_state(self) -> None:
        articles = [
            {"title": "Lead Story on Paper Screens", "source": "E-Ink Times", "author": "Ada", "word_count": 920},
            {"title": "Second Story About Quiet Tools", "source": "Calm Weekly", "word_count": 690},
            {"title": "Third Story on Local First Software", "source": "Craft Press", "word_count": 460},
            {"title": "Fourth Story Inside the Issue", "source": "Deep Digest", "word_count": 230},
        ]
        svg = to_epub.generate_newspaper_cover_svg(
            "The Daily Edition",
            articles,
            date="2026-12-25",
            issue_number=42,
        )
        ET.fromstring(svg.encode("utf-8"))
        self.assertIn("THE DAILY EDITION", svg)
        self.assertIn("NO. 42 · FRIDAY, DECEMBER 25, 2026 · 4 STORIES · 10 MIN", svg)
        self.assertIn("Lead Story on Paper Screens", svg)
        self.assertIn("Second Story About Quiet Tools", svg)
        self.assertIn("Third Story on Local First", svg)
        self.assertIn("Software", svg)
        self.assertNotIn("Fourth Story Inside the Issue", svg)
        self.assertIn("+ 1 MORE STORY INSIDE", svg)

        # Persistent issue_number tracking via prepare -> record -> state -> next prepare
        state_file = self.root / "sent.json"
        m1 = self.root / "day1.json"
        m1.write_text(json.dumps({
            "items": [{"kind": "content", "title": "Day One Story", "format": "text", "body": "Hello day one.", "url": "https://example.com/d1"}]
        }), encoding="utf-8")

        rc1, prep1 = self._run_cli([
            "prepare", "--manifest", str(m1), "--state", str(state_file),
            "--out-dir", str(self.root / "p1"), "--newspaper", "--date", "2026-12-25", "--no-images",
        ])
        self.assertEqual(rc1, 0)
        self.assertEqual(prep1["ready"][0]["issue_number"], 1)

        rc_rec, rec1 = self._run_cli([
            "record", "--prepared", prep1["prepared_file"], "--state", str(state_file), "--tz", "UTC",
        ])
        self.assertEqual(rc_rec, 0)
        self.assertEqual(rec1["issue_number"], 1)

        rc_st, st1 = self._run_cli(["state", "--state", str(state_file)])
        self.assertEqual(rc_st, 0)
        self.assertEqual(st1["issue_number"], 1)

        m2 = self.root / "day2.json"
        m2.write_text(json.dumps({
            "items": [{"kind": "content", "title": "Day Two Story", "format": "text", "body": "Hello day two.", "url": "https://example.com/d2"}]
        }), encoding="utf-8")
        rc2, prep2 = self._run_cli([
            "prepare", "--manifest", str(m2), "--state", str(state_file),
            "--out-dir", str(self.root / "p2"), "--newspaper", "--date", "2026-12-26", "--no-images",
        ])
        self.assertEqual(rc2, 0)
        self.assertEqual(prep2["ready"][0]["issue_number"], 2)
        with zipfile.ZipFile(Path(prep2["ready"][0]["epub_path"]), "r") as zf:
            front = zf.read("OEBPS/frontpage.xhtml").decode("utf-8")
            self.assertIn("No. 2", front)


class SundayLongreadEditionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.state_file = self.root / "sent.json"
        self.queue_file = self.root / "sunday_queue.json"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = to_epub.main(argv)
        return rc, json.loads(buf.getvalue())

    def test_hold_longreads_dedupes_queue_and_sunday_edition_builds_and_clears(self) -> None:
        short_body = " ".join(["morning"] * 500)  # ~2 min
        long_body = " ".join(["longread"] * 4500)  # > 20 min at 220 wpm (4400 words)

        manifest_path = self.root / "weekday.json"
        manifest_path.write_text(json.dumps({
            "items": [
                {
                    "kind": "content",
                    "title": "Quick Morning Brief",
                    "source": "Daily Desk",
                    "format": "text",
                    "body": short_body,
                    "url": "https://example.com/brief",
                },
                {
                    "kind": "content",
                    "title": "The Deep History of Paper",
                    "source": "Longform Quarterly",
                    "format": "text",
                    "tldr": "Two millennia of paper-making shaped modern reading.",
                    "body": long_body,
                    "url": "https://example.com/paper-history",
                },
            ]
        }), encoding="utf-8")

        # 1. Weekday prepare with --hold-longreads holds the 4500-word essay and bundles the short one.
        rc, prep = self._run_cli([
            "prepare",
            "--manifest", str(manifest_path),
            "--state", str(self.state_file),
            "--out-dir", str(self.root / "weekday_out"),
            "--newspaper",
            "--date", "2026-12-25",
            "--hold-longreads",
            "--longread-minutes", "20",
            "--sunday-queue", str(self.queue_file),
            "--no-images",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(len(prep["ready"]), 1)
        self.assertEqual(prep["ready"][0]["stories"], ["Quick Morning Brief"])
        self.assertEqual(len(prep["held_for_sunday"]), 1)
        self.assertEqual(prep["held_for_sunday"][0]["title"], "The Deep History of Paper")

        queued = json.loads(self.queue_file.read_text(encoding="utf-8"))
        self.assertEqual(len(queued["items"]), 1)

        # 2. Running again with the same longread deduplicates by URL/title in sunday_queue.json.
        rc_dup, prep_dup = self._run_cli([
            "prepare",
            "--manifest", str(manifest_path),
            "--state", str(self.state_file),
            "--out-dir", str(self.root / "weekday_out2"),
            "--newspaper",
            "--date", "2026-12-26",
            "--hold-longreads",
            "--sunday-queue", str(self.queue_file),
            "--no-images",
        ])
        self.assertEqual(rc_dup, 0)
        self.assertEqual(prep_dup["held_for_sunday"], [])
        self.assertEqual(len(json.loads(self.queue_file.read_text(encoding="utf-8"))["items"]), 1)

        # 3. Sunday dry-run builds '2026-12-27 — The Sunday Edition.epub' without clearing queue.
        rc_dry, sun_dry = self._run_cli([
            "prepare",
            "--state", str(self.state_file),
            "--out-dir", str(self.root / "sunday_dry"),
            "--sunday",
            "--date", "2026-12-27",
            "--sunday-queue", str(self.queue_file),
            "--issue-number", "7",
            "--dry-run",
            "--no-images",
        ])
        self.assertEqual(rc_dry, 0)
        self.assertEqual(len(sun_dry["ready"]), 1)
        dry_epub = Path(sun_dry["ready"][0]["epub_path"])
        self.assertEqual(dry_epub.name, "2026-12-27 — The Sunday Edition.epub")
        self.assertEqual(len(json.loads(self.queue_file.read_text(encoding="utf-8"))["items"]), 1)

        # 4. Real Sunday run builds the EPUB, renders THE SUNDAY EDITION cover, and clears the queue.
        rc_sun, sun = self._run_cli([
            "prepare",
            "--state", str(self.state_file),
            "--out-dir", str(self.root / "sunday_out"),
            "--sunday",
            "--date", "2026-12-27",
            "--sunday-queue", str(self.queue_file),
            "--issue-number", "7",
            "--no-images",
        ])
        self.assertEqual(rc_sun, 0)
        sun_epub = Path(sun["ready"][0]["epub_path"])
        self.assertEqual(sun_epub.name, "2026-12-27 — The Sunday Edition.epub")
        self.assertEqual(sun["ready"][0]["stories"], ["The Deep History of Paper"])
        self.assertEqual(json.loads(self.queue_file.read_text(encoding="utf-8"))["items"], [])

        with zipfile.ZipFile(sun_epub, "r") as zf:
            front = zf.read("OEBPS/frontpage.xhtml").decode("utf-8")
            self.assertIn("The Sunday Edition", front)
            self.assertIn("No. 7", front)
            story1 = zf.read("OEBPS/story_01.xhtml").decode("utf-8")
            self.assertIn("Two millennia of paper-making shaped modern reading.", story1)
            if "OEBPS/cover.svg" in zf.namelist():
                cover_svg = zf.read("OEBPS/cover.svg").decode("utf-8")
                self.assertIn("THE SUNDAY EDITION", cover_svg)
                self.assertIn("NO. 7", cover_svg)
                self.assertIn("E-INK SUNDAY EDITION", cover_svg)


if __name__ == "__main__":
    unittest.main()
