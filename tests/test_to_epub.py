#!/usr/bin/env python3
"""Offline unit tests for skills/install-githubsync/scripts/to_epub.py."""

from __future__ import annotations

import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock
from xml.etree import ElementTree as ET

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "skills" / "install-githubsync" / "scripts" / "to_epub.py"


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


if __name__ == "__main__":
    unittest.main()
