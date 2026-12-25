#!/usr/bin/env python3
"""
to_epub.py — Convert web articles, HTML, Markdown, or text into clean e-ink EPUB 3 files
and optionally deliver them to a Kindle via Send-to-Kindle email (SMTP).

Subcommands:
  convert      Directly convert one or more URLs or local files (.html/.htm/.md/.txt/.epub)
               into clean EPUB 3 files in --out (optionally emailing via --send-kindle).
  state        Inspect state JSON (default: ./sent.json) and print known IDs/URLs.
  prepare      Deduplicate a manifest of candidate items (url, content, epub), fetch/extract
               articles, convert to clean e-ink EPUB 3 files, or pass through existing EPUBs.
  record       Atomically append newly delivered items to the state JSON file (idempotent).
  fetch-rss    Turn RSS/Atom feed entries into a manifest JSON file for convert/prepare.
  send-kindle  Email one or more .epub files to a Send-to-Kindle address via SMTP.
"""

from __future__ import annotations

import argparse
import hashlib
import html
import io
import json
import os
import re
import shutil
import smtplib
import ssl
import sys
import tempfile
import textwrap
import uuid
import zipfile
from datetime import datetime, timedelta, timezone, tzinfo
from email.message import EmailMessage
from email.utils import parsedate_to_datetime
from pathlib import Path
from typing import Any
from urllib.parse import parse_qsl, urlencode, urljoin, urlsplit, urlunsplit
from xml.etree import ElementTree as ET
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]

_MISSING_DEPS: list[str] = []

try:
    import requests
except ImportError:
    requests = None  # type: ignore[assignment]
    _MISSING_DEPS.append("requests")

try:
    from bs4 import BeautifulSoup, Comment, NavigableString, Tag, UnicodeDammit
except ImportError:
    BeautifulSoup = None  # type: ignore[assignment]
    Comment = None  # type: ignore[assignment]
    NavigableString = None  # type: ignore[assignment]
    Tag = None  # type: ignore[assignment]
    UnicodeDammit = None  # type: ignore[assignment]
    _MISSING_DEPS.append("beautifulsoup4")

DEFAULT_STATE_FILE = Path("sent.json")
DEFAULT_OUT_DIR = Path("out")
DEFAULT_PREPARED_FILE = DEFAULT_OUT_DIR / "prepared.json"

DEFAULT_RSS_LIMIT = 10
RSS_FULL_TEXT_MIN_WORDS = 250  # shorter feed bodies are treated as excerpts
RSS_FALLBACK_MIN_WORDS = 25  # shorter excerpts (e.g. "Comments") are not worth a story

KINDLE_MAX_EMAIL_BYTES = 50 * 1024 * 1024  # Amazon Send-to-Kindle 50 MB per-email limit
KINDLE_MAX_ATTACHMENTS = 25  # Amazon Send-to-Kindle 25 attachments per-email limit
DEFAULT_SMTP_PORT_STARTTLS = 587
DEFAULT_SMTP_PORT_SSL = 465
DEFAULT_SMTP_TIMEOUT = 30
_EMAIL_RE = re.compile(r"^[^@\s\r\n]+@[^@\s\r\n]+\.[^@\s\r\n]+$")
_LEGACY_KINDLE_EXTENSIONS = {".mobi", ".azw", ".azw3"}

TRACKING_QUERY_KEYS = {
    "fbclid",
    "gclid",
    "dclid",
    "msclkid",
    "mc_cid",
    "mc_eid",
    "ref",
    "ref_src",
    "ref_url",
    "s",
    "t",
    "si",
    "igsh",
    "igshid",
    "feature",
    "source",
    "share",
}

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)

EPUB_CSS = """\
@charset "utf-8";
body {
  font-family: Georgia, "Palatino Linotype", Palatino, "Book Antiqua", "Liberation Serif", serif;
  line-height: 1.58;
  margin: 0;
  padding: 0;
  color: #111;
}
h1, h2, h3, h4, h5, h6 {
  font-family: Georgia, "Palatino Linotype", Palatino, "Liberation Serif", serif;
  font-weight: bold;
  line-height: 1.22;
  margin-top: 1.35em;
  margin-bottom: 0.45em;
  page-break-after: avoid;
}
h1 {
  font-size: 1.65em;
  margin-top: 0;
  margin-bottom: 0.35em;
}
h2 {
  font-size: 1.28em;
  border-bottom: 1px solid #888;
  padding-bottom: 0.15em;
}
h3 {
  font-size: 1.1em;
}
.story-header {
  margin: 0 0 1.35em 0;
  padding-bottom: 0.85em;
  border-bottom: 2px solid #111;
}
.story-kicker {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.76em;
  font-weight: bold;
  letter-spacing: 0.08em;
  text-transform: uppercase;
  color: #333;
  margin: 0 0 0.45em 0;
}
.meta {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.84em;
  color: #333;
  margin: 0.35em 0 0 0;
  line-height: 1.45;
}
.meta a {
  color: #222;
  word-break: break-all;
}
.read-time {
  display: inline-block;
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.78em;
  font-weight: bold;
  letter-spacing: 0.04em;
  text-transform: uppercase;
  border: 1px solid #222;
  padding: 0.1em 0.45em;
  margin-left: 0.35em;
}
.masthead {
  text-align: center;
  padding: 0.6em 0 0.7em 0;
  border-top: 3px solid #111;
  border-bottom: 3px double #111;
  margin: 0 0 1.2em 0;
}
.masthead-title {
  font-family: Georgia, "Palatino Linotype", Palatino, "Liberation Serif", serif;
  font-size: 1.85em;
  font-weight: bold;
  letter-spacing: 0.05em;
  text-transform: uppercase;
  margin: 0 0 0.25em 0;
}
.dateline {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.82em;
  letter-spacing: 0.06em;
  text-transform: uppercase;
  color: #333;
  margin: 0;
}
.edition-toc {
  list-style: none;
  margin: 1em 0 0 0;
  padding: 0;
}
.edition-toc li {
  margin: 0;
  padding: 0.65em 0;
  border-bottom: 1px solid #999;
  page-break-inside: avoid;
}
.edition-toc-num {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.78em;
  font-weight: bold;
  letter-spacing: 0.05em;
  color: #333;
  margin-right: 0.45em;
}
.edition-toc-title {
  font-weight: bold;
  font-size: 1.05em;
  text-decoration: none;
  color: #111;
}
.edition-toc-meta {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.8em;
  color: #444;
  margin: 0.2em 0 0 0;
}
p {
  margin: 0 0 0.88em 0;
  text-align: left;
}
blockquote {
  margin: 1.15em 0.4em;
  padding: 0.35em 0 0.35em 1.05em;
  border-left: 3px solid #222;
  font-style: italic;
  color: #111;
}
blockquote p:last-child {
  margin-bottom: 0;
}
pre, code {
  font-family: "SFMono-Regular", Consolas, "Liberation Mono", Menlo, monospace;
  font-size: 0.86em;
}
pre {
  white-space: pre-wrap;
  word-wrap: break-word;
  padding: 0.65em 0.85em;
  border: 1px solid #888;
  background-color: #f6f6f6;
  margin: 1em 0;
}
ul, ol {
  margin: 0.6em 0 0.9em 0;
  padding-left: 1.5em;
}
li {
  margin-bottom: 0.35em;
}
hr {
  border: 0;
  border-top: 1px solid #666;
  margin: 1.5em 0;
}
img, svg {
  max-width: 100%;
  height: auto;
}
figure {
  margin: 1.1em 0;
}
figcaption {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.82em;
  color: #444;
  margin-top: 0.35em;
}
table {
  border-collapse: collapse;
  width: 100%;
  margin: 1em 0;
  font-size: 0.9em;
}
th, td {
  border: 1px solid #555;
  padding: 0.35em 0.5em;
  text-align: left;
}
th {
  font-weight: bold;
  border-bottom: 2px solid #111;
}
a {
  color: #111;
  text-decoration: underline;
}
.cover-page {
  margin: 0;
  padding: 0;
  text-align: center;
}
.cover-wrap {
  margin: 0;
  padding: 0;
  text-align: center;
}
.cover-img {
  max-width: 100%;
  max-height: 98vh;
  height: auto;
}
"""

NOISE_TAGS = {
    "script",
    "style",
    "noscript",
    "iframe",
    "svg",
    "canvas",
    "form",
    "button",
    "input",
    "select",
    "textarea",
    "nav",
    "footer",
    "aside",
    "dialog",
    "template",
}

NOISE_CLASS_ID_RE = re.compile(
    r"(comment|sidebar|footer|header|navbar|nav-bar|menu|breadcrumb|share|social|"
    r"subscribe|newsletter|signup|sign-up|paywall|related|recommend|promo|advert|"
    r"cookie|banner|modal|popup|toast|author-bio|bio-box|pagination)",
    re.IGNORECASE,
)

PAYWALL_PATTERNS = [
    re.compile(r"\benable javascript\b", re.IGNORECASE),
    re.compile(r"\bjust a moment\b.*\bcloudflare\b", re.IGNORECASE),
    re.compile(r"\bplease verify you are a human\b", re.IGNORECASE),
    re.compile(r"\bsign in to (continue|read|view)\b", re.IGNORECASE),
    re.compile(r"\blog in to (continue|read|view)\b", re.IGNORECASE),
    re.compile(r"\baccess denied\b", re.IGNORECASE),
]

ALLOWED_TAGS = {
    "h1", "h2", "h3", "h4", "h5", "h6",
    "p", "br", "hr",
    "blockquote", "pre", "code",
    "ul", "ol", "li", "dl", "dt", "dd",
    "strong", "b", "em", "i", "u", "s", "sup", "sub",
    "a",
    "table", "thead", "tbody", "tfoot", "tr", "th", "td",
    "figure", "figcaption",
}

VOID_TAGS = {"br", "hr"}

INLINE_CODE_RE = re.compile("\x60([^\x60]+)\x60")
FENCE_PREFIX = "\x60\x60\x60"

HTML_EXTENSIONS = {".html", ".htm", ".xhtml"}
MARKDOWN_EXTENSIONS = {".md", ".markdown"}
TEXT_EXTENSIONS = {".txt", ".text"}


def _ensure_dependencies(require_requests: bool = False) -> None:
    missing = [
        dep for dep in _MISSING_DEPS
        if dep != "requests" or require_requests
    ]
    if missing:
        pkg_list = ", ".join(missing)
        raise SystemExit(
            f"Error: Missing required Python package(s): {pkg_list}\n"
            "Install them with:\n"
            "  pip install -r scripts/requirements.txt"
        )


def resolve_timezone(tz_name: str | None) -> tzinfo:
    """Resolve an optional IANA timezone name, defaulting to local system tz or UTC."""
    if tz_name and tz_name.strip():
        try:
            return ZoneInfo(tz_name.strip())
        except ZoneInfoNotFoundError as exc:
            raise ValueError(f"Unknown timezone: {tz_name!r}") from exc
    return datetime.now().astimezone().tzinfo or timezone.utc


def _make_soup(markup: str) -> BeautifulSoup:
    _ensure_dependencies(require_requests=False)
    return BeautifulSoup(markup, "html.parser")


# ---------------------------------------------------------------------------
# Normalization & state file helpers
# ---------------------------------------------------------------------------


def normalize_url(url: str | None) -> str:
    """Normalize a URL for reliable deduplication."""
    if not url or not isinstance(url, str):
        return ""
    raw = url.strip()
    if not raw:
        return ""
    try:
        parts = urlsplit(raw)
    except Exception:
        return raw.rstrip("/")
    scheme = (parts.scheme or "https").lower()
    netloc = parts.netloc.lower()
    if netloc.endswith(":80") and scheme == "http":
        netloc = netloc[:-3]
    elif netloc.endswith(":443") and scheme == "https":
        netloc = netloc[:-4]
    path = re.sub(r"/+", "/", parts.path or "")
    if path != "/" and path.endswith("/"):
        path = path.rstrip("/")
    elif path == "/":
        path = ""
    kept_params = []
    for k, v in parse_qsl(parts.query, keep_blank_values=False):
        kl = k.lower()
        if kl.startswith("utm_") or kl in TRACKING_QUERY_KEYS:
            continue
        kept_params.append((k, v))
    kept_params.sort()
    query = urlencode(kept_params, doseq=True)
    return urlunsplit((scheme, netloc, path, query, ""))


def normalize_title(title: str | None) -> str:
    if not title or not isinstance(title, str):
        return ""
    return re.sub(r"\s+", " ", title).strip().lower()


def load_sent(state_file: Path, create_if_missing: bool = False) -> dict[str, Any]:
    if not state_file.exists():
        data: dict[str, Any] = {"items": []}
        if create_if_missing:
            atomic_write_json(state_file, data)
        return data
    with state_file.open("r", encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or not isinstance(data.get("items"), list):
        raise ValueError(f'Invalid state JSON format in {state_file}: expected {{"items": [...]}}')
    return data


def atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, ensure_ascii=False)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


class SentIndex:
    """Fast lookup index for deduplicating against state JSON (and within a batch)."""

    def __init__(self, items: list[dict[str, Any]]):
        self.bookmark_ids: set[str] = set()
        self.attachment_ids: set[str] = set()
        self.email_message_ids: set[str] = set()
        self.email_title_pairs: set[tuple[str, str]] = set()
        self.urls: set[str] = set()
        self.feed_entry_ids: set[str] = set()
        for item in items:
            self.add(item)

    def add(self, item: dict[str, Any]) -> None:
        bid = str(item.get("bookmark_id") or "").strip()
        aid = str(item.get("attachment_id") or "").strip()
        eid = str(item.get("email_message_id") or "").strip()
        url = normalize_url(item.get("url"))
        title = normalize_title(item.get("title"))
        if bid:
            self.bookmark_ids.add(bid)
        if aid:
            self.attachment_ids.add(aid)
        if eid:
            self.email_message_ids.add(eid)
            if title:
                self.email_title_pairs.add((eid, title))
        if url:
            self.urls.add(url)
        fid = str(item.get("feed_entry_id") or "").strip()
        if fid:
            self.feed_entry_ids.add(fid)

    def duplicate_reason(self, item: dict[str, Any], kind: str | None = None) -> str | None:
        bid = str(item.get("bookmark_id") or "").strip()
        aid = str(item.get("attachment_id") or "").strip()
        eid = str(item.get("email_message_id") or "").strip()
        url = normalize_url(item.get("url"))
        title = normalize_title(item.get("title"))

        if bid and bid in self.bookmark_ids:
            return f"bookmark_id:{bid}"
        if aid and aid in self.attachment_ids:
            return f"attachment_id:{aid}"
        if url and url in self.urls:
            return f"url:{url}"
        fid = str(item.get("feed_entry_id") or "").strip()
        if fid and fid in self.feed_entry_ids:
            return f"feed_entry_id:{fid}"

        if kind == "epub" or aid:
            # Multi-attachment emails share an email_message_id across distinct attachments.
            if not aid and eid and title and (eid, title) in self.email_title_pairs:
                return f"email_message_id+title:{eid}"
        else:
            if eid and eid in self.email_message_ids:
                return f"email_message_id:{eid}"
        return None


def sanitize_filename(name: str, max_len: int = 90) -> str:
    cleaned = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", " ", name or "")
    cleaned = re.sub(r"\s+", " ", cleaned).strip(" .-_")
    if not cleaned:
        cleaned = "untitled"
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].rstrip(" .-_")
    return cleaned or "untitled"


def unique_epub_path(
    out_dir: Path,
    title: str,
    used_paths: set[Path],
    *,
    overwrite: bool = False,
) -> Path:
    base = sanitize_filename(title)
    candidate = out_dir / f"{base}.epub"
    if overwrite and candidate not in used_paths:
        used_paths.add(candidate)
        return candidate
    idx = 2
    while candidate in used_paths or (not overwrite and candidate.exists()):
        candidate = out_dir / f"{base} ({idx}).epub"
        idx += 1
    used_paths.add(candidate)
    return candidate


# ---------------------------------------------------------------------------
# HTML / Markdown / Text -> clean XHTML conversion
# ---------------------------------------------------------------------------


def clean_xml_text(text: str) -> str:
    return re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", text)


def _escape_attr(val: str) -> str:
    return html.escape(clean_xml_text(val), quote=True)


def _escape_text(val: str) -> str:
    return html.escape(clean_xml_text(val), quote=False)


def serialize_clean_xhtml(node: Tag | NavigableString, base_url: str | None = None) -> str:
    """Recursively serialize a BeautifulSoup subtree into strict, clean XHTML."""
    if isinstance(node, Comment):
        return ""
    if isinstance(node, NavigableString):
        return _escape_text(str(node))
    if not isinstance(node, Tag):
        return ""

    name = (node.name or "").lower()
    if name in NOISE_TAGS or name in {"img", "picture", "source", "video", "audio", "object", "embed"}:
        return ""

    if name in VOID_TAGS:
        return f"<{name}/>"

    children_html = "".join(serialize_clean_xhtml(child, base_url) for child in node.children)

    if name not in ALLOWED_TAGS:
        return children_html

    if name == "a":
        href = (node.get("href") or "").strip()
        if href and base_url:
            href = urljoin(base_url, href)
        if href and href.lower().startswith(("http://", "https://", "mailto:")):
            if not children_html.strip():
                return ""
            return f'<a href="{_escape_attr(href)}">{children_html}</a>'
        return children_html

    if name in {"p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "blockquote", "figcaption"}:
        if not children_html.strip():
            return ""

    if name in {"ul", "ol", "table", "thead", "tbody", "tfoot", "tr", "figure", "dl"}:
        if not children_html.strip():
            return ""

    return f"<{name}>{children_html}</{name}>"


def sanitize_html_fragment(raw_html: str, base_url: str | None = None) -> tuple[str, int]:
    """Parse an HTML fragment and return (strict_xhtml_body, word_count)."""
    soup = _make_soup(raw_html)
    body = soup.body or soup
    for tag in body.find_all(list(NOISE_TAGS)):
        tag.decompose()
    xhtml = serialize_clean_xhtml(body, base_url=base_url)
    xhtml = re.sub(r"\n{3,}", "\n\n", xhtml).strip()
    plain = _make_soup(xhtml).get_text(" ", strip=True)
    word_count = len(plain.split())
    return xhtml, word_count


def _format_inline_md(text: str) -> str:
    """Convert inline Markdown (code, links, bold, italic, strike) to strict XHTML."""
    code_slots: list[str] = []

    def _repl_code(m: re.Match[str]) -> str:
        idx = len(code_slots)
        code_slots.append(f"<code>{_escape_text(m.group(1))}</code>")
        return f"\ue000CODE{idx}\ue001"

    text = INLINE_CODE_RE.sub(_repl_code, text)

    link_slots: list[str] = []

    def _repl_link(m: re.Match[str]) -> str:
        label = _escape_text(m.group(1))
        href = m.group(2).strip()
        if href.lower().startswith(("http://", "https://", "mailto:")):
            idx = len(link_slots)
            link_slots.append(f'<a href="{_escape_attr(href)}">{label}</a>')
            return f"\ue000LINK{idx}\ue001"
        return label

    text = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", _repl_link, text)

    text = _escape_text(text)

    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"__(.+?)__", r"<strong>\1</strong>", text)
    text = re.sub(r"(?<!\*)\*(?!\*)(.+?)(?<!\*)\*(?!\*)", r"<em>\1</em>", text)
    text = re.sub(r"(?<!\w)_([^_]+)_(?!\w)", r"<em>\1</em>", text)
    text = re.sub(r"~~(.+?)~~", r"<s>\1</s>", text)

    for idx, val in enumerate(link_slots):
        text = text.replace(f"\ue000LINK{idx}\ue001", val)
    for idx, val in enumerate(code_slots):
        text = text.replace(f"\ue000CODE{idx}\ue001", val)
    return text


def _split_markdown_frontmatter(md: str) -> tuple[dict[str, str], str]:
    """Extract simple YAML frontmatter key/value pairs if present at the top of a Markdown file."""
    normalized = clean_xml_text(md).replace("\r\n", "\n").replace("\r", "\n")
    if not normalized.startswith("---\n"):
        return {}, normalized
    lines = normalized.split("\n")
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        return {}, normalized

    meta: dict[str, str] = {}
    for line in lines[1:end_idx]:
        m = re.match(r"^\s*([A-Za-z0-9_-]+)\s*:\s*(.*?)\s*$", line)
        if m:
            key = m.group(1).lower()
            val = m.group(2).strip().strip("\"'")
            if val:
                meta[key] = val
    body = "\n".join(lines[end_idx + 1 :])
    return meta, body


def _extract_leading_md_title(md: str) -> tuple[str, str]:
    """If Markdown begins with an H1 heading, return (title, remaining_markdown)."""
    lines = md.split("\n")
    idx = 0
    while idx < len(lines) and not lines[idx].strip():
        idx += 1
    if idx < len(lines):
        m = re.match(r"^#\s+(.*)$", lines[idx].strip())
        if m:
            title = m.group(1).strip().rstrip("#").strip()
            rest = "\n".join(lines[idx + 1 :])
            return title, rest
    return "", md


def markdown_to_xhtml(md: str) -> tuple[str, int]:
    """Convert Markdown text to clean, strict XHTML."""
    lines = clean_xml_text(md).replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: list[str] = []
    i = 0
    n = len(lines)

    while i < n:
        line = lines[i]
        stripped = line.strip()

        if not stripped:
            i += 1
            continue

        if stripped.startswith(FENCE_PREFIX):
            code_lines: list[str] = []
            i += 1
            while i < n and not lines[i].strip().startswith(FENCE_PREFIX):
                code_lines.append(lines[i])
                i += 1
            if i < n:
                i += 1
            out.append(f"<pre><code>{_escape_text(chr(10).join(code_lines))}</code></pre>")
            continue

        if re.match(r"^(\*{3,}|-{3,}|_{3,})$", stripped):
            out.append("<hr/>")
            i += 1
            continue

        m_head = re.match(r"^(#{1,6})\s+(.*)$", stripped)
        if m_head:
            level = len(m_head.group(1))
            content = _format_inline_md(m_head.group(2).strip().rstrip("#").strip())
            out.append(f"<h{level}>{content}</h{level}>")
            i += 1
            continue

        if stripped.startswith(">"):
            bq_lines: list[str] = []
            while i < n and lines[i].strip().startswith(">"):
                bq_lines.append(re.sub(r"^>\s?", "", lines[i].strip()))
                i += 1
            inner_html, _ = markdown_to_xhtml("\n".join(bq_lines))
            out.append(f"<blockquote>{inner_html}</blockquote>")
            continue

        if re.match(r"^[-*+]\s+", stripped):
            items: list[str] = []
            while i < n and re.match(r"^[-*+]\s+", lines[i].strip()):
                item_text = re.sub(r"^[-*+]\s+", "", lines[i].strip())
                items.append(f"<li>{_format_inline_md(item_text)}</li>")
                i += 1
            out.append("<ul>\n" + "\n".join(items) + "\n</ul>")
            continue

        if re.match(r"^\d+[.)]\s+", stripped):
            items = []
            while i < n and re.match(r"^\d+[.)]\s+", lines[i].strip()):
                item_text = re.sub(r"^\d+[.)]\s+", "", lines[i].strip())
                items.append(f"<li>{_format_inline_md(item_text)}</li>")
                i += 1
            out.append("<ol>\n" + "\n".join(items) + "\n</ol>")
            continue

        para_lines: list[str] = []
        while i < n:
            cur = lines[i].strip()
            if not cur:
                break
            if (
                cur.startswith(FENCE_PREFIX)
                or cur.startswith(">")
                or re.match(r"^#{1,6}\s+", cur)
                or re.match(r"^[-*+]\s+", cur)
                or re.match(r"^\d+[.)]\s+", cur)
                or re.match(r"^(\*{3,}|-{3,}|_{3,})$", cur)
            ):
                break
            para_lines.append(cur)
            i += 1
        out.append(f"<p>{_format_inline_md(' '.join(para_lines))}</p>")

    xhtml = "\n".join(out)
    plain = _make_soup(xhtml).get_text(" ", strip=True)
    return xhtml, len(plain.split())


def plain_text_to_xhtml(text: str) -> tuple[str, int]:
    cleaned = clean_xml_text(text).replace("\r\n", "\n").replace("\r", "\n").strip()
    blocks = re.split(r"\n\s*\n+", cleaned)
    paras = []
    for block in blocks:
        lines = [_escape_text(ln.strip()) for ln in block.split("\n") if ln.strip()]
        if lines:
            paras.append("<p>" + "<br/>".join(lines) + "</p>")
    xhtml = "\n".join(paras)
    return xhtml, len(cleaned.split())


# ---------------------------------------------------------------------------
# Web article fetching & extraction
# ---------------------------------------------------------------------------


def _extract_jsonld_meta(soup: BeautifulSoup) -> dict[str, str]:
    meta: dict[str, str] = {}
    for script in soup.find_all("script", attrs={"type": re.compile(r"ld\+json", re.I)}):
        raw = script.string or script.get_text() or ""
        if not raw.strip():
            continue
        try:
            parsed = json.loads(raw)
        except Exception:
            continue
        candidates = parsed if isinstance(parsed, list) else [parsed]
        expanded: list[dict[str, Any]] = []
        for obj in candidates:
            if isinstance(obj, dict):
                if isinstance(obj.get("@graph"), list):
                    expanded.extend(g for g in obj["@graph"] if isinstance(g, dict))
                else:
                    expanded.append(obj)
        for obj in expanded:
            t = obj.get("@type")
            types = t if isinstance(t, list) else [t]
            if any(str(x) in {"Article", "NewsArticle", "BlogPosting", "WebPage"} for x in types):
                if not meta.get("title") and isinstance(obj.get("headline"), str):
                    meta["title"] = obj["headline"].strip()
                if not meta.get("date") and isinstance(obj.get("datePublished"), str):
                    meta["date"] = obj["datePublished"].strip()
                if not meta.get("author"):
                    auth = obj.get("author")
                    if isinstance(auth, str):
                        meta["author"] = auth.strip()
                    elif isinstance(auth, dict) and isinstance(auth.get("name"), str):
                        meta["author"] = auth["name"].strip()
                    elif isinstance(auth, list):
                        names = [
                            a.get("name", "").strip()
                            for a in auth
                            if isinstance(a, dict) and a.get("name")
                        ]
                        if names:
                            meta["author"] = ", ".join(names)
    return meta


def _extract_page_metadata(soup: BeautifulSoup, url: str) -> dict[str, str]:
    meta = _extract_jsonld_meta(soup)

    def get_meta(*keys: tuple[str, str]) -> str:
        for attr, val in keys:
            tag = soup.find("meta", attrs={attr: val})
            if tag and tag.get("content"):
                return str(tag["content"]).strip()
        return ""

    if not meta.get("title"):
        meta["title"] = (
            get_meta(("property", "og:title"), ("name", "twitter:title"))
            or (soup.h1.get_text(" ", strip=True) if soup.h1 else "")
            or (soup.title.get_text(" ", strip=True) if soup.title else "")
        )
    if not meta.get("author"):
        raw_author = get_meta(("name", "author"), ("property", "article:author"))
        raw_author = re.sub(r"\s*<https?://[^>]+>\s*", "", raw_author).strip()
        meta["author"] = raw_author
    if not meta.get("date"):
        meta["date"] = get_meta(
            ("property", "article:published_time"),
            ("name", "datePublished"),
            ("name", "pubdate"),
            ("name", "date"),
        )
        if not meta["date"]:
            time_tag = soup.find("time", attrs={"datetime": True})
            if time_tag:
                meta["date"] = str(time_tag["datetime"]).strip()
    if not meta.get("source"):
        meta["source"] = get_meta(("property", "og:site_name")) or urlsplit(url).netloc

    if meta.get("date"):
        m = re.match(r"^(\d{4}-\d{2}-\d{2})", meta["date"])
        if m:
            meta["date"] = m.group(1)
    return meta


def _is_noise_element(tag: Tag) -> bool:
    if tag.name in NOISE_TAGS:
        return True
    if tag.get("aria-hidden") == "true" or tag.has_attr("hidden"):
        return True
    classes = " ".join(tag.get("class") or [])
    ident = str(tag.get("id") or "")
    combined = f"{classes} {ident}".strip()
    if combined and NOISE_CLASS_ID_RE.search(combined):
        text_len = len(tag.get_text(" ", strip=True))
        if text_len < 1200:
            return True
    return False


def _score_container(tag: Tag) -> float:
    paragraphs = tag.find_all("p")
    p_text = sum(
        len(p.get_text(" ", strip=True))
        for p in paragraphs
        if len(p.get_text(" ", strip=True)) >= 25
    )
    total_text = len(tag.get_text(" ", strip=True))
    if total_text == 0:
        return 0.0
    link_text = sum(len(a.get_text(" ", strip=True)) for a in tag.find_all("a"))
    link_density = link_text / max(total_text, 1)
    bonus = 1.25 if tag.name in {"article", "main"} else 1.0
    return (p_text + 0.25 * total_text) * (1.0 - min(link_density, 0.85)) * bonus


def extract_article_from_html(raw_html: str, url: str = "") -> dict[str, Any]:
    soup = _make_soup(raw_html)
    meta = _extract_page_metadata(soup, url)

    for tag in soup.find_all(list(NOISE_TAGS)):
        tag.decompose()

    selectors = [
        "article",
        "main",
        "[role='main']",
        ".post-content",
        ".article-content",
        ".entry-content",
        ".body.markup",
        ".available-content",
        ".post-body",
        ".story-body",
    ]
    best_node: Tag | None = None
    best_score = 0.0

    candidates: list[Tag] = []
    for sel in selectors:
        candidates.extend(soup.select(sel))

    for cand in candidates:
        score = _score_container(cand)
        if score > best_score:
            best_score = score
            best_node = cand

    if best_node is None or best_score < 200:
        fallback_node: Tag | None = best_node
        fallback_score = best_score
        for cand in soup.find_all(["div", "section", "article", "main"]):
            score = _score_container(cand)
            if score > fallback_score:
                fallback_score = score
                fallback_node = cand
        if fallback_score >= 200 or (fallback_node is not None and fallback_node.name in {"article", "main"}):
            best_node = fallback_node

    target = best_node or soup.body or soup

    for sub in list(target.find_all(True)):
        if sub is target or sub.parent is None:
            continue
        if _is_noise_element(sub):
            sub.decompose()

    first_h1 = target.find("h1")
    if first_h1 and meta.get("title"):
        if normalize_title(first_h1.get_text(" ", strip=True)) == normalize_title(meta["title"]):
            first_h1.decompose()

    xhtml = serialize_clean_xhtml(target, base_url=url or None)
    xhtml = re.sub(r"\n{3,}", "\n\n", xhtml).strip()
    plain = _make_soup(xhtml).get_text(" ", strip=True)
    word_count = len(plain.split())

    return {
        "title": meta.get("title") or urlsplit(url).netloc,
        "author": meta.get("author") or "",
        "date": meta.get("date") or "",
        "source": meta.get("source") or urlsplit(url).netloc,
        "body_xhtml": xhtml,
        "plain_text": plain,
        "word_count": word_count,
    }


def decode_html_bytes(raw: bytes, header_charset: str | None = None) -> str:
    """Decode HTML using the HTTP charset, then UTF-8, then the page's own declaration."""
    decoded = UnicodeDammit(raw, [header_charset or "utf-8"], is_html=True).unicode_markup
    return decoded if decoded is not None else raw.decode("utf-8", errors="replace")


def fetch_url_article(
    url: str,
    timeout: int = 25,
    max_bytes: int = 10 * 1024 * 1024,
) -> tuple[dict[str, Any] | None, str | None]:
    """Fetch a URL and extract readable article content. Returns (article_dict, error_reason)."""
    _ensure_dependencies(require_requests=True)
    headers = {
        "User-Agent": USER_AGENT,
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language": "en-US,en;q=0.9",
    }
    try:
        with requests.get(url, headers=headers, timeout=timeout, allow_redirects=True, stream=True) as resp:
            if resp.status_code >= 400:
                return None, f"HTTP {resp.status_code}"
            ctype = (resp.headers.get("Content-Type") or "").lower()
            if ctype and not any(t in ctype for t in ("text/html", "application/xhtml", "text/plain", "application/xml")):
                return None, f"Unsupported Content-Type: {ctype.split(';')[0]}"
            chunks: list[bytes] = []
            total = 0
            for chunk in resp.iter_content(chunk_size=65536):
                if not chunk:
                    continue
                total += len(chunk)
                if total > max_bytes:
                    return None, f"Response exceeded {max_bytes} bytes"
                chunks.append(chunk)
            raw_bytes = b"".join(chunks)
            # requests assumes ISO-8859-1 for text/* without a charset, which garbles UTF-8 pages.
            header_charset = resp.encoding if "charset=" in ctype else None
            raw_text = decode_html_bytes(raw_bytes, header_charset)
            final_url = resp.url or url
    except requests.Timeout:
        return None, f"Request timed out after {timeout}s"
    except requests.RequestException as exc:
        return None, f"Fetch error: {exc.__class__.__name__}: {exc}"

    article = extract_article_from_html(raw_text, final_url)
    return article, None


# ---------------------------------------------------------------------------
# RSS / Atom feeds
# ---------------------------------------------------------------------------

_ATOM = "{http://www.w3.org/2005/Atom}"
_DC = "{http://purl.org/dc/elements/1.1/}"
_CONTENT_ENCODED = "{http://purl.org/rss/1.0/modules/content/}encoded"
_XML_BASE = "{http://www.w3.org/XML/1998/namespace}base"
_RSS_NAMESPACES = ("", "{http://purl.org/rss/1.0/}")


def _strip_markup(markup: str) -> str:
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", markup))).strip()


def _plain_title(raw: str) -> str:
    text = re.sub(r"</?(?:a|b|i|em|strong|code|span|sup|sub)\b[^>]*>", "", html.unescape(raw), flags=re.I)
    return re.sub(r"\s+", " ", text).strip()


def _node_text(node: ET.Element | None) -> str:
    return "".join(node.itertext()).strip() if node is not None else ""


def _parse_feed_date(raw: str) -> datetime | None:
    raw = raw.strip()
    if not raw:
        return None
    # Python < 3.11 rejects a trailing "Z" and unusual fraction lengths.
    iso = re.sub(r"\.\d+", "", re.sub(r"[Zz]$", "+00:00", raw))
    try:
        parsed = datetime.fromisoformat(iso)
    except ValueError:
        try:
            parsed = parsedate_to_datetime(raw)
        except (TypeError, ValueError, IndexError):
            return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def _atom_body(node: ET.Element | None) -> str:
    if node is None or node.get("src"):
        return ""
    kind = (node.get("type") or "text").lower()
    if kind == "xhtml":
        for child in node.iter():
            if isinstance(child.tag, str):
                child.tag = child.tag.rsplit("}", 1)[-1]
        return "".join(ET.tostring(child, encoding="unicode") for child in node).strip()
    text = _node_text(node)
    return text if kind in {"html", "text/html"} else html.escape(text, quote=False)  # pragma: allowlist secret


def _atom_link(node: ET.Element) -> str:
    links = [
        link for link in node.findall(f"{_ATOM}link")
        if link.get("href") and (link.get("rel") or "alternate") == "alternate"
    ]
    links.sort(key=lambda link: "html" not in (link.get("type") or "html"))
    return links[0].get("href", "").strip() if links else ""


def parse_feed(raw: bytes, feed_url: str) -> tuple[str, list[dict[str, Any]]]:
    """Parse RSS 2.0 / RSS 1.0 / Atom bytes into (feed_title, entries), newest first."""
    raw = raw.lstrip()
    if b"<!ENTITY" in raw:
        raise ValueError("Feed declares XML entities, which are not supported")
    try:
        root = ET.fromstring(raw)
    except (ET.ParseError, LookupError, ValueError) as exc:
        raise ValueError(f"Malformed feed XML: {exc}") from exc

    entries: list[dict[str, Any]] = []
    if root.tag == f"{_ATOM}feed":
        feed_title = _plain_title(_node_text(root.find(f"{_ATOM}title")))
        feed_base = urljoin(feed_url, root.get(_XML_BASE, ""))
        for node in root.findall(f"{_ATOM}entry"):
            base = urljoin(feed_base, node.get(_XML_BASE, ""))
            link = _atom_link(node)
            entries.append({
                "title": _plain_title(_node_text(node.find(f"{_ATOM}title"))),
                "url": urljoin(base, link) if link else "",
                "guid": _node_text(node.find(f"{_ATOM}id")),
                "author": _node_text(node.find(f"{_ATOM}author/{_ATOM}name"))
                or _node_text(root.find(f"{_ATOM}author/{_ATOM}name")),
                "published": _parse_feed_date(
                    _node_text(node.find(f"{_ATOM}published")) or _node_text(node.find(f"{_ATOM}updated"))
                ),
                "bodies": [_atom_body(node.find(f"{_ATOM}{tag}")) for tag in ("content", "summary")],
            })
    elif root.tag == "rss" or root.tag.endswith("}RDF"):
        def child(node: ET.Element | None, tag: str) -> str:
            if node is None:
                return ""
            return next((t for ns in _RSS_NAMESPACES if (t := _node_text(node.find(ns + tag)))), "")

        channel = next((c for ns in _RSS_NAMESPACES if (c := root.find(f"{ns}channel")) is not None), None)
        feed_title = _plain_title(child(channel, "title"))
        for node in root.iter():
            if node.tag not in {f"{ns}item" for ns in _RSS_NAMESPACES}:
                continue
            guid = child(node, "guid")
            link = child(node, "link")
            guid_node = node.find("guid")
            if not link and guid_node is not None and guid_node.get("isPermaLink", "true").lower() == "true":
                link = guid if guid.lower().startswith(("http://", "https://")) else ""
            entries.append({
                "title": _plain_title(child(node, "title")),
                "url": urljoin(feed_url, link) if link else "",
                "guid": guid,
                "author": _node_text(node.find(f"{_DC}creator")) or child(node, "author"),
                "published": _parse_feed_date(child(node, "pubDate") or _node_text(node.find(f"{_DC}date"))),
                "bodies": [_node_text(node.find(_CONTENT_ENCODED)), child(node, "description")],
            })
    else:
        raise ValueError(f"Not an RSS or Atom feed (root element <{root.tag.rsplit('}', 1)[-1]}>)")

    # Changelog-style feeds point every entry at one page, so that URL cannot identify an entry.
    link_counts: dict[str, int] = {}
    for entry in entries:
        key = normalize_url(entry["url"])
        link_counts[key] = link_counts.get(key, 0) + 1
    for entry in entries:
        if link_counts[normalize_url(entry["url"])] > 1:
            entry["url"] = ""

    oldest = datetime.min.replace(tzinfo=timezone.utc)
    if all(entry["published"] for entry in entries):
        entries.sort(key=lambda entry: entry["published"] or oldest, reverse=True)
    return feed_title, entries


def feed_entries_to_items(
    feed_title: str,
    entries: list[dict[str, Any]],
    *,
    feed_url: str,
    limit: int = DEFAULT_RSS_LIMIT,
    since_hours: float | None = None,
    fetch_full: bool = True,
    source: str = "",
    now: datetime | None = None,
) -> list[dict[str, Any]]:
    """Convert parsed entries to manifest items.

    The limit applies before deduplication; otherwise each daily run would work backwards
    through the feed's archive once the newest entries had been delivered.
    """
    if since_hours is not None:
        cutoff = (now or datetime.now(timezone.utc)) - timedelta(hours=since_hours)
        # Undated entries are kept: the state file still prevents repeats.
        entries = [e for e in entries if e["published"] is None or e["published"] >= cutoff]

    items: list[dict[str, Any]] = []
    for entry in entries[:limit]:
        body = max(entry["bodies"], key=lambda b: len(_strip_markup(b).split()), default="")
        plain = _strip_markup(body)
        title = entry["title"] or textwrap.shorten(plain, 80, placeholder="…") or "Untitled"
        published = entry["published"]
        identity = entry["guid"] or entry["url"] or hashlib.sha256(
            f"{title}\n{published}\n{plain}".encode("utf-8")
        ).hexdigest()
        item: dict[str, Any] = {
            "title": title,
            "url": entry["url"],
            "source": source or feed_title or urlsplit(feed_url).netloc,
            "author": entry["author"],
            "date": published.strftime("%Y-%m-%d") if published else "",
            "feed_entry_id": f"{feed_url}#{identity}",
        }
        if entry["url"] and fetch_full and len(plain.split()) < RSS_FULL_TEXT_MIN_WORDS:
            item.update({"kind": "url", "fallback_body": body})
        else:
            item.update({"kind": "content", "format": "html", "body": body})
        items.append(item)
    return items


def fetch_feed_bytes(feed: str, timeout: int = 25, max_bytes: int = 10 * 1024 * 1024) -> bytes:
    """Read a feed from an http(s) URL or a local file."""
    if not feed.lower().startswith(("http://", "https://")):
        return Path(feed).read_bytes()
    _ensure_dependencies(require_requests=True)
    headers = {
        "User-Agent": USER_AGENT,
        "Accept": "application/rss+xml,application/atom+xml,application/xml;q=0.9,*/*;q=0.8",
    }
    with requests.get(feed, headers=headers, timeout=timeout, stream=True) as resp:
        if resp.status_code >= 400:
            raise ValueError(f"HTTP {resp.status_code}")
        raw = bytearray()
        for chunk in resp.iter_content(chunk_size=65536):
            raw.extend(chunk)
            if len(raw) > max_bytes:
                raise ValueError(f"Response exceeded {max_bytes} bytes")
    return bytes(raw)


def expand_feed_items(
    candidates: list[Any],
    args: argparse.Namespace,
) -> tuple[list[Any], list[dict[str, Any]]]:
    """Replace kind "rss" items with one item per feed entry. Returns (items, errors)."""
    expanded: list[Any] = []
    errors: list[dict[str, Any]] = []
    for item in candidates:
        if not isinstance(item, dict) or str(item.get("kind") or "").strip().lower() != "rss":
            expanded.append(item)
            continue
        feed = str(item.get("url") or "").strip()
        try:
            if not feed:
                raise ValueError("Missing required field 'url'")
            limit = _positive_int(item.get("limit", args.limit))
            since = item.get("since_hours", args.since_hours)
            feed_title, entries = parse_feed(fetch_feed_bytes(feed, timeout=args.timeout), feed)
            expanded.extend(feed_entries_to_items(
                feed_title,
                entries,
                feed_url=feed,
                limit=limit,
                since_hours=None if since is None else _positive_float(since),
                fetch_full=bool(item.get("fetch_full", not args.no_fetch_full)),
                source=str(item.get("source") or "").strip(),
            ))
        except Exception as exc:
            errors.append({"kind": "rss", "url": feed, "error": f"{exc.__class__.__name__}: {exc}"})
    return expanded, errors


def _positive_int(raw: Any) -> int:
    value = int(raw)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def _positive_float(raw: Any) -> float:
    value = float(raw)
    if not 0 < value < 1_000_000:
        raise argparse.ArgumentTypeError("must be greater than 0")
    return value


# ---------------------------------------------------------------------------
# Reading time, date formatting, & monochrome e-ink cover generation
# ---------------------------------------------------------------------------

WORDS_PER_MINUTE = 230
COVER_WIDTH = 1200
COVER_HEIGHT = 1600

_SERIF_BOLD_FONT_PATHS = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSerif-Bold.ttf",
    "/System/Library/Fonts/Supplemental/Georgia Bold.ttf",
    "/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf",
)
_SERIF_REGULAR_FONT_PATHS = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSerif-Regular.ttf",
    "/System/Library/Fonts/Supplemental/Georgia.ttf",
    "/System/Library/Fonts/Supplemental/Times New Roman.ttf",
)
_SANS_BOLD_FONT_PATHS = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
)
_SANS_REGULAR_FONT_PATHS = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
    "/System/Library/Fonts/Supplemental/Arial.ttf",
)


def estimate_reading_time_minutes(word_count: int, wpm: int = WORDS_PER_MINUTE) -> int:
    """Estimate reading time in whole minutes (minimum 1)."""
    words = max(0, int(word_count))
    rate = max(1, int(wpm))
    return max(1, int(round(words / rate)))


def format_reading_time(word_count: int, wpm: int = WORDS_PER_MINUTE) -> str:
    """Return a concise reading-time label such as '12 min read'."""
    return f"{estimate_reading_time_minutes(word_count, wpm=wpm)} min read"


def count_words_in_xhtml(xhtml: str) -> int:
    """Count plain-text words in an XHTML fragment."""
    if not xhtml:
        return 0
    if BeautifulSoup is not None:
        plain = BeautifulSoup(xhtml, "html.parser").get_text(" ", strip=True)
    else:
        plain = re.sub(r"<[^>]+>", " ", xhtml)
    return len(plain.split())


def format_display_date(date_str: str) -> str:
    """Format an ISO YYYY-MM-DD date into a newspaper dateline (e.g. 'Friday, December 25, 2026')."""
    raw = (date_str or "").strip()
    if not raw:
        return ""
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})", raw)
    if not m:
        return raw
    try:
        dt = datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)))
    except ValueError:
        return raw
    return f"{dt.strftime('%A')}, {dt.strftime('%B')} {dt.day}, {dt.year}"


def format_short_date(date_str: str) -> str:
    """Format an ISO YYYY-MM-DD date into a compact cover date (e.g. 'Dec 25, 2026')."""
    raw = (date_str or "").strip()
    if not raw:
        return ""
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})", raw)
    if not m:
        return raw
    try:
        dt = datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)))
    except ValueError:
        return raw
    return f"{dt.strftime('%b')} {dt.day}, {dt.year}"


def _wrap_lines(text: str, width: int, max_lines: int) -> list[str]:
    """Wrap text cleanly to at most max_lines, adding an ellipsis if truncated."""
    cleaned = re.sub(r"\s+", " ", (text or "").strip())
    if not cleaned:
        return []
    lines = textwrap.wrap(cleaned, width=max(8, width), break_long_words=True, break_on_hyphens=True)
    if len(lines) <= max_lines:
        return lines
    kept = lines[:max_lines]
    last = kept[-1].rstrip(" .,;:-")
    if len(last) >= width:
        last = last[: max(1, width - 1)].rstrip(" .,;:-")
    kept[-1] = last + "…"
    return kept


def _truncate_text(text: str, max_chars: int) -> str:
    cleaned = re.sub(r"\s+", " ", (text or "").strip())
    if len(cleaned) <= max_chars:
        return cleaned
    return cleaned[: max(1, max_chars - 1)].rstrip(" .,;:-") + "…"


def generate_article_cover_svg(
    title: str,
    *,
    source: str = "",
    author: str = "",
    date: str = "",
    word_count: int = 0,
) -> str:
    """Generate a crisp monochrome magazine/newspaper card SVG cover for e-ink."""
    kicker = _truncate_text((source or "SAVED READING").upper(), 42)
    date_label = _truncate_text(format_short_date(date).upper(), 24) if date else ""
    read_label = format_reading_time(word_count).upper() if word_count > 0 else "ARTICLE"
    words_label = f"{word_count:,} WORDS" if word_count > 0 else ""

    title_clean = re.sub(r"\s+", " ", (title or "Untitled").strip())
    if len(title_clean) <= 26:
        title_size, wrap_width, line_height = 88, 18, 108
    elif len(title_clean) <= 55:
        title_size, wrap_width, line_height = 74, 22, 92
    elif len(title_clean) <= 95:
        title_size, wrap_width, line_height = 62, 26, 78
    else:
        title_size, wrap_width, line_height = 52, 30, 66
    title_lines = _wrap_lines(title_clean, wrap_width, max_lines=6)

    y_title_start = 420
    title_svg_parts: list[str] = []
    for idx, line in enumerate(title_lines):
        y = y_title_start + idx * line_height
        title_svg_parts.append(
            f'  <text x="110" y="{y}" font-family="Georgia, \'Times New Roman\', serif" '
            f'font-size="{title_size}" font-weight="bold" fill="#000000">{_escape_text(line)}</text>'
        )

    after_title_y = y_title_start + max(1, len(title_lines)) * line_height + 36
    author_svg = ""
    if author:
        author_line = _truncate_text(f"By {author}", 48)
        author_svg = (
            f'  <line x1="110" y1="{after_title_y}" x2="260" y2="{after_title_y}" '
            f'stroke="#000000" stroke-width="4"/>\n'
            f'  <text x="110" y="{after_title_y + 62}" font-family="Georgia, \'Times New Roman\', serif" '
            f'font-size="38" font-style="italic" fill="#222222">{_escape_text(author_line)}</text>\n'
        )

    date_svg = ""
    if date_label:
        date_svg = (
            f'  <text x="1090" y="156" text-anchor="end" '
            f'font-family="Helvetica, Arial, sans-serif" font-size="28" '
            f'letter-spacing="2" fill="#333333">{_escape_text(date_label)}</text>\n'
        )

    words_svg = ""
    if words_label:
        words_svg = (
            f'  <text x="1090" y="1442" text-anchor="end" '
            f'font-family="Helvetica, Arial, sans-serif" font-size="28" '
            f'letter-spacing="2" fill="#333333">{_escape_text(words_label)}</text>\n'
        )

    svg = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {COVER_WIDTH} {COVER_HEIGHT}" '
        f'width="{COVER_WIDTH}" height="{COVER_HEIGHT}">\n'
        f'  <rect x="0" y="0" width="{COVER_WIDTH}" height="{COVER_HEIGHT}" fill="#ffffff"/>\n'
        '  <rect x="52" y="52" width="1096" height="1496" fill="none" stroke="#000000" stroke-width="5"/>\n'
        '  <rect x="66" y="66" width="1068" height="1468" fill="none" stroke="#000000" stroke-width="1.5"/>\n'
        f'  <text x="110" y="156" font-family="Helvetica, Arial, sans-serif" font-size="30" '
        f'font-weight="bold" letter-spacing="3" fill="#000000">{_escape_text(kicker)}</text>\n'
        f'{date_svg}'
        '  <line x1="110" y1="186" x2="1090" y2="186" stroke="#000000" stroke-width="4"/>\n'
        '  <line x1="110" y1="196" x2="1090" y2="196" stroke="#000000" stroke-width="1.5"/>\n'
        + "\n".join(title_svg_parts)
        + "\n"
        + author_svg
        + '  <line x1="110" y1="1365" x2="1090" y2="1365" stroke="#000000" stroke-width="2"/>\n'
        '  <rect x="110" y="1402" width="320" height="58" fill="#000000"/>\n'
        f'  <text x="270" y="1441" text-anchor="middle" font-family="Helvetica, Arial, sans-serif" '
        f'font-size="28" font-weight="bold" letter-spacing="2" fill="#ffffff">{_escape_text(read_label)}</text>\n'
        f'{words_svg}'
        "</svg>\n"
    )
    _validate_xml(svg, "article cover SVG")
    return svg


def generate_newspaper_cover_svg(
    masthead: str,
    articles: list[dict[str, Any]],
    *,
    date: str = "",
) -> str:
    """Generate a crisp monochrome newspaper front-page SVG cover for a Daily Edition."""
    masthead_clean = re.sub(r"\s+", " ", (masthead or "The Daily Edition").strip()).upper()
    if len(masthead_clean) <= 18:
        masthead_size = 76
    elif len(masthead_clean) <= 28:
        masthead_size = 60
    else:
        masthead_size = 46

    total_words = sum(int(a.get("word_count") or 0) for a in articles)
    story_count = len(articles)
    story_label = "1 STORY" if story_count == 1 else f"{story_count} STORIES"
    dateline_left = _truncate_text(format_display_date(date).upper() if date else "SPECIAL EDITION", 36)
    dateline_right = f"{story_label} · {format_reading_time(total_words).upper()}"

    body_parts: list[str] = []

    if articles:
        lead = articles[0]
        lead_source = _truncate_text(str(lead.get("source") or "FEATURED").upper(), 36)
        lead_read = format_reading_time(int(lead.get("word_count") or 0)).upper()
        lead_lines = _wrap_lines(str(lead.get("title") or "Untitled"), 26, max_lines=3)
        body_parts.append(
            f'  <text x="100" y="340" font-family="Helvetica, Arial, sans-serif" font-size="24" '
            f'font-weight="bold" letter-spacing="2" fill="#333333">'
            f'{_escape_text(f"LEAD STORY · {lead_source} · {lead_read}")}</text>'
        )
        y = 415
        for line in lead_lines:
            body_parts.append(
                f'  <text x="100" y="{y}" font-family="Georgia, \'Times New Roman\', serif" '
                f'font-size="58" font-weight="bold" fill="#000000">{_escape_text(line)}</text>'
            )
            y += 70
        lead_author = str(lead.get("author") or "").strip()
        if lead_author:
            body_parts.append(
                f'  <text x="100" y="{y + 6}" font-family="Georgia, \'Times New Roman\', serif" '
                f'font-size="30" font-style="italic" fill="#333333">'
                f'{_escape_text(_truncate_text(f"By {lead_author}", 54))}</text>'
            )
            y += 46

        rule_y = max(y + 18, 600)
        body_parts.append(
            f'  <line x1="100" y1="{rule_y}" x2="1100" y2="{rule_y}" stroke="#000000" stroke-width="3"/>'
        )
        body_parts.append(
            f'  <text x="100" y="{rule_y + 50}" font-family="Helvetica, Arial, sans-serif" font-size="24" '
            f'font-weight="bold" letter-spacing="3" fill="#000000">IN THIS EDITION</text>'
        )

        list_y = rule_y + 104
        max_rows = 6
        shown = articles[:max_rows]
        for idx, art in enumerate(shown, start=1):
            num = f"{idx:02d}"
            art_title = _truncate_text(str(art.get("title") or "Untitled"), 52)
            art_src = str(art.get("source") or "").strip()
            art_read = format_reading_time(int(art.get("word_count") or 0))
            meta_txt = f"{art_src} · {art_read}" if art_src else art_read
            meta_txt = _truncate_text(meta_txt, 60)

            body_parts.append(
                f'  <text x="100" y="{list_y}" font-family="Helvetica, Arial, sans-serif" '
                f'font-size="28" font-weight="bold" fill="#000000">{num}</text>'
            )
            body_parts.append(
                f'  <text x="160" y="{list_y}" font-family="Georgia, \'Times New Roman\', serif" '
                f'font-size="31" font-weight="bold" fill="#000000">{_escape_text(art_title)}</text>'
            )
            body_parts.append(
                f'  <text x="160" y="{list_y + 34}" font-family="Helvetica, Arial, sans-serif" '
                f'font-size="22" fill="#444444">{_escape_text(meta_txt)}</text>'
            )
            if idx < len(shown):
                body_parts.append(
                    f'  <line x1="160" y1="{list_y + 56}" x2="1100" y2="{list_y + 56}" '
                    f'stroke="#999999" stroke-width="1"/>'
                )
            list_y += 98

        remaining = len(articles) - len(shown)
        if remaining > 0:
            more_label = "+ 1 more story inside" if remaining == 1 else f"+ {remaining} more stories inside"
            body_parts.append(
                f'  <text x="160" y="{min(list_y + 10, 1455)}" font-family="Helvetica, Arial, sans-serif" '
                f'font-size="24" font-style="italic" fill="#333333">{_escape_text(more_label)}</text>'
            )

    svg = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {COVER_WIDTH} {COVER_HEIGHT}" '
        f'width="{COVER_WIDTH}" height="{COVER_HEIGHT}">\n'
        f'  <rect x="0" y="0" width="{COVER_WIDTH}" height="{COVER_HEIGHT}" fill="#ffffff"/>\n'
        '  <rect x="44" y="44" width="1112" height="1512" fill="none" stroke="#000000" stroke-width="4"/>\n'
        '  <line x1="100" y1="98" x2="1100" y2="98" stroke="#000000" stroke-width="6"/>\n'
        f'  <text x="600" y="182" text-anchor="middle" font-family="Georgia, \'Times New Roman\', serif" '
        f'font-size="{masthead_size}" font-weight="bold" letter-spacing="4" fill="#000000">'
        f'{_escape_text(masthead_clean)}</text>\n'
        '  <line x1="100" y1="214" x2="1100" y2="214" stroke="#000000" stroke-width="3"/>\n'
        f'  <text x="100" y="250" font-family="Helvetica, Arial, sans-serif" font-size="24" '
        f'font-weight="bold" letter-spacing="2" fill="#111111">{_escape_text(dateline_left)}</text>\n'
        f'  <text x="1100" y="250" text-anchor="end" font-family="Helvetica, Arial, sans-serif" '
        f'font-size="24" font-weight="bold" letter-spacing="2" fill="#111111">{_escape_text(dateline_right)}</text>\n'
        '  <line x1="100" y1="270" x2="1100" y2="270" stroke="#000000" stroke-width="1.5"/>\n'
        '  <line x1="100" y1="277" x2="1100" y2="277" stroke="#000000" stroke-width="4"/>\n'
        + "\n".join(body_parts)
        + "\n"
        '  <line x1="100" y1="1490" x2="1100" y2="1490" stroke="#000000" stroke-width="3"/>\n'
        '  <text x="600" y="1526" text-anchor="middle" font-family="Helvetica, Arial, sans-serif" '
        'font-size="20" letter-spacing="3" fill="#333333">E-INK DAILY EDITION</text>\n'
        "</svg>\n"
    )
    _validate_xml(svg, "newspaper cover SVG")
    return svg


def _load_pil_font(paths: tuple[str, ...], size: int) -> Any | None:
    if ImageFont is None:
        return None
    for path in paths:
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size=size)
            except Exception:
                continue
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return None


def _try_render_article_cover_png(
    title: str,
    *,
    source: str = "",
    author: str = "",
    date: str = "",
    word_count: int = 0,
) -> bytes | None:
    """Render a crisp grayscale PNG cover using Pillow when available, else return None."""
    if Image is None or ImageDraw is None or ImageFont is None:
        return None
    title_clean = re.sub(r"\s+", " ", (title or "Untitled").strip())
    if len(title_clean) <= 26:
        title_size, wrap_width, line_height = 84, 18, 102
    elif len(title_clean) <= 55:
        title_size, wrap_width, line_height = 70, 22, 86
    elif len(title_clean) <= 95:
        title_size, wrap_width, line_height = 58, 26, 74
    else:
        title_size, wrap_width, line_height = 48, 30, 62

    f_title = _load_pil_font(_SERIF_BOLD_FONT_PATHS, title_size)
    f_kicker = _load_pil_font(_SANS_BOLD_FONT_PATHS, 28)
    f_meta = _load_pil_font(_SANS_REGULAR_FONT_PATHS, 26)
    f_author = _load_pil_font(_SERIF_REGULAR_FONT_PATHS, 36)
    if not (f_title and f_kicker and f_meta and f_author):
        return None

    img = Image.new("L", (COVER_WIDTH, COVER_HEIGHT), color=255)
    draw = ImageDraw.Draw(img)
    draw.rectangle([52, 52, 1148, 1548], outline=0, width=5)
    draw.rectangle([66, 66, 1134, 1534], outline=0, width=2)

    kicker = _truncate_text((source or "SAVED READING").upper(), 42)
    draw.text((110, 126), kicker, fill=0, font=f_kicker)
    if date:
        date_label = _truncate_text(format_short_date(date).upper(), 24)
        draw.text((1090, 128), date_label, fill=50, font=f_meta, anchor="ra")

    draw.line([(110, 186), (1090, 186)], fill=0, width=4)
    draw.line([(110, 196), (1090, 196)], fill=0, width=2)

    y = 350
    for line in _wrap_lines(title_clean, wrap_width, max_lines=6):
        draw.text((110, y), line, fill=0, font=f_title)
        y += line_height

    if author:
        y += 30
        draw.line([(110, y), (260, y)], fill=0, width=4)
        draw.text((110, y + 26), _truncate_text(f"By {author}", 48), fill=35, font=f_author)

    draw.line([(110, 1365), (1090, 1365)], fill=0, width=2)
    read_label = format_reading_time(word_count).upper() if word_count > 0 else "ARTICLE"
    draw.rectangle([110, 1402, 430, 1460], fill=0)
    draw.text((270, 1431), read_label, fill=255, font=f_kicker, anchor="mm")
    if word_count > 0:
        draw.text((1090, 1431), f"{word_count:,} WORDS", fill=50, font=f_meta, anchor="rm")

    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def _try_render_newspaper_cover_png(
    masthead: str,
    articles: list[dict[str, Any]],
    *,
    date: str = "",
) -> bytes | None:
    """Render a crisp grayscale PNG newspaper front-page cover via Pillow when available."""
    if Image is None or ImageDraw is None or ImageFont is None:
        return None
    masthead_clean = re.sub(r"\s+", " ", (masthead or "The Daily Edition").strip()).upper()
    masthead_size = 72 if len(masthead_clean) <= 18 else (56 if len(masthead_clean) <= 28 else 44)

    f_mast = _load_pil_font(_SERIF_BOLD_FONT_PATHS, masthead_size)
    f_lead = _load_pil_font(_SERIF_BOLD_FONT_PATHS, 54)
    f_item = _load_pil_font(_SERIF_BOLD_FONT_PATHS, 29)
    f_sans_bold = _load_pil_font(_SANS_BOLD_FONT_PATHS, 23)
    f_sans = _load_pil_font(_SANS_REGULAR_FONT_PATHS, 21)
    f_author = _load_pil_font(_SERIF_REGULAR_FONT_PATHS, 28)
    if not (f_mast and f_lead and f_item and f_sans_bold and f_sans and f_author):
        return None

    img = Image.new("L", (COVER_WIDTH, COVER_HEIGHT), color=255)
    draw = ImageDraw.Draw(img)
    draw.rectangle([44, 44, 1156, 1556], outline=0, width=4)
    draw.line([(100, 98), (1100, 98)], fill=0, width=6)
    draw.text((600, 154), masthead_clean, fill=0, font=f_mast, anchor="mm")
    draw.line([(100, 214), (1100, 214)], fill=0, width=3)

    total_words = sum(int(a.get("word_count") or 0) for a in articles)
    story_count = len(articles)
    story_label = "1 STORY" if story_count == 1 else f"{story_count} STORIES"
    dateline_left = _truncate_text(format_display_date(date).upper() if date else "SPECIAL EDITION", 36)
    dateline_right = f"{story_label} · {format_reading_time(total_words).upper()}"
    draw.text((100, 242), dateline_left, fill=15, font=f_sans_bold, anchor="lm")
    draw.text((1100, 242), dateline_right, fill=15, font=f_sans_bold, anchor="rm")
    draw.line([(100, 270), (1100, 270)], fill=0, width=2)
    draw.line([(100, 277), (1100, 277)], fill=0, width=4)

    if articles:
        lead = articles[0]
        lead_source = _truncate_text(str(lead.get("source") or "FEATURED").upper(), 36)
        lead_read = format_reading_time(int(lead.get("word_count") or 0)).upper()
        draw.text((100, 318), f"LEAD STORY · {lead_source} · {lead_read}", fill=50, font=f_sans_bold)
        y = 362
        for line in _wrap_lines(str(lead.get("title") or "Untitled"), 26, max_lines=3):
            draw.text((100, y), line, fill=0, font=f_lead)
            y += 66
        lead_author = str(lead.get("author") or "").strip()
        if lead_author:
            draw.text((100, y + 6), _truncate_text(f"By {lead_author}", 54), fill=50, font=f_author)
            y += 46

        rule_y = max(y + 18, 600)
        draw.line([(100, rule_y), (1100, rule_y)], fill=0, width=3)
        draw.text((100, rule_y + 26), "IN THIS EDITION", fill=0, font=f_sans_bold)

        list_y = rule_y + 78
        shown = articles[:6]
        for idx, art in enumerate(shown, start=1):
            num = f"{idx:02d}"
            art_title = _truncate_text(str(art.get("title") or "Untitled"), 52)
            art_src = str(art.get("source") or "").strip()
            art_read = format_reading_time(int(art.get("word_count") or 0))
            meta_txt = _truncate_text(f"{art_src} · {art_read}" if art_src else art_read, 60)

            draw.text((100, list_y + 2), num, fill=0, font=f_sans_bold)
            draw.text((160, list_y), art_title, fill=0, font=f_item)
            draw.text((160, list_y + 38), meta_txt, fill=68, font=f_sans)
            if idx < len(shown):
                draw.line([(160, list_y + 76), (1100, list_y + 76)], fill=150, width=1)
            list_y += 98

        remaining = len(articles) - len(shown)
        if remaining > 0:
            more_label = "+ 1 more story inside" if remaining == 1 else f"+ {remaining} more stories inside"
            draw.text((160, min(list_y, 1445)), more_label, fill=50, font=f_sans)

    draw.line([(100, 1490), (1100, 1490)], fill=0, width=3)
    draw.text((600, 1522), "E-INK DAILY EDITION", fill=50, font=f_sans, anchor="mm")

    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def create_article_cover(
    title: str,
    *,
    source: str = "",
    author: str = "",
    date: str = "",
    word_count: int = 0,
    prefer_png: bool = True,
) -> tuple[str, str, bytes]:
    """Return (filename, media_type, bytes) for an article cover (PNG via Pillow or pure-Python SVG)."""
    if prefer_png:
        png = _try_render_article_cover_png(
            title, source=source, author=author, date=date, word_count=word_count
        )
        if png is not None:
            return "cover.png", "image/png", png
    svg = generate_article_cover_svg(
        title, source=source, author=author, date=date, word_count=word_count
    )
    return "cover.svg", "image/svg+xml", svg.encode("utf-8")


def create_newspaper_cover(
    masthead: str,
    articles: list[dict[str, Any]],
    *,
    date: str = "",
    prefer_png: bool = True,
) -> tuple[str, str, bytes]:
    """Return (filename, media_type, bytes) for a Daily Edition cover (PNG via Pillow or pure-Python SVG)."""
    if prefer_png:
        png = _try_render_newspaper_cover_png(masthead, articles, date=date)
        if png is not None:
            return "cover.png", "image/png", png
    svg = generate_newspaper_cover_svg(masthead, articles, date=date)
    return "cover.svg", "image/svg+xml", svg.encode("utf-8")


# ---------------------------------------------------------------------------
# EPUB 3.0 builder, Daily Edition bundler, & validator
# ---------------------------------------------------------------------------


def _validate_xml(xml_text: str, label: str) -> None:
    try:
        ET.fromstring(xml_text.encode("utf-8"))
    except ET.ParseError as exc:
        raise ValueError(f"Generated {label} is not well-formed XML: {exc}") from exc


def _build_container_xml() -> str:
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
        "  <rootfiles>\n"
        '    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>\n'
        "  </rootfiles>\n"
        "</container>\n"
    )


def _build_cover_xhtml(language: str, title: str, cover_href: str) -> str:
    xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        f"  <title>{_escape_text(title)}</title>\n"
        '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
        "</head>\n"
        '<body class="cover-page">\n'
        '  <div class="cover-wrap">\n'
        f'    <img src="{_escape_attr(cover_href)}" alt="{_escape_attr(title)}" class="cover-img"/>\n'
        "  </div>\n"
        "</body>\n"
        "</html>\n"
    )
    _validate_xml(xhtml, "cover.xhtml")
    return xhtml


def _build_nav_xhtml(
    language: str,
    entries: list[tuple[str, str]],
    *,
    landmarks: list[tuple[str, str, str]] | None = None,
) -> str:
    li_lines = [
        f'      <li><a href="{_escape_attr(href)}">{_escape_text(label)}</a></li>'
        for label, href in entries
    ]
    landmarks_block = ""
    if landmarks:
        lm_lines = [
            f'      <li><a epub:type="{_escape_attr(ep_type)}" href="{_escape_attr(href)}">{_escape_text(label)}</a></li>'
            for ep_type, label, href in landmarks
        ]
        landmarks_block = (
            '  <nav epub:type="landmarks" id="landmarks" hidden="">\n'
            "    <h2>Landmarks</h2>\n"
            "    <ol>\n"
            + "\n".join(lm_lines)
            + "\n    </ol>\n"
            "  </nav>\n"
        )
    nav_xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        "  <title>Contents</title>\n"
        '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
        "</head>\n"
        "<body>\n"
        '  <nav epub:type="toc" id="toc">\n'
        "    <h1>Contents</h1>\n"
        "    <ol>\n"
        + "\n".join(li_lines)
        + "\n    </ol>\n"
        "  </nav>\n"
        + landmarks_block
        + "</body>\n"
        "</html>\n"
    )
    _validate_xml(nav_xhtml, "nav.xhtml")
    return nav_xhtml


def _build_toc_ncx(book_id: str, title: str, entries: list[tuple[str, str]]) -> str:
    """Build EPUB 2 NCX table of contents so KOReader renders chapter ticks for every entry."""
    nav_points: list[str] = []
    for order, (label, href) in enumerate(entries, start=1):
        nav_points.append(
            f'    <navPoint id="navPoint-{order}" playOrder="{order}">\n'
            f"      <navLabel><text>{_escape_text(label)}</text></navLabel>\n"
            f'      <content src="{_escape_attr(href)}"/>\n'
            "    </navPoint>"
        )
    ncx = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">\n'
        "  <head>\n"
        f'    <meta name="dtb:uid" content="{_escape_attr(book_id)}"/>\n'
        '    <meta name="dtb:depth" content="1"/>\n'
        '    <meta name="dtb:totalPageCount" content="0"/>\n'
        '    <meta name="dtb:maxPageNumber" content="0"/>\n'
        "  </head>\n"
        f"  <docTitle><text>{_escape_text(title)}</text></docTitle>\n"
        "  <navMap>\n"
        + "\n".join(nav_points)
        + "\n  </navMap>\n"
        "</ncx>\n"
    )
    _validate_xml(ncx, "toc.ncx")
    return ncx


def _build_story_header_html(
    title: str,
    *,
    author: str = "",
    source: str = "",
    date: str = "",
    url: str = "",
    word_count: int = 0,
    kicker: str = "",
) -> str:
    kicker_parts: list[str] = []
    if kicker:
        kicker_parts.append(kicker)
    if source:
        kicker_parts.append(source)
    kicker_html = (
        f'  <p class="story-kicker">{_escape_text(" · ".join(kicker_parts))}</p>\n'
        if kicker_parts
        else ""
    )

    meta_parts: list[str] = []
    if author:
        meta_parts.append(_escape_text(author))
    if source and source.lower() != author.lower():
        meta_parts.append(_escape_text(source))
    if date:
        meta_parts.append(_escape_text(date))
    meta_line = " · ".join(meta_parts)
    read_badge = (
        f'<span class="read-time">{_escape_text(format_reading_time(word_count))}</span>'
        if word_count > 0
        else ""
    )
    link_line = (
        f'<br/><a href="{_escape_attr(url)}">{_escape_text(url)}</a>'
        if url and url.lower().startswith(("http://", "https://"))
        else ""
    )
    if meta_line or read_badge or link_line:
        meta_block = f'  <p class="meta">{meta_line}{read_badge}{link_line}</p>\n'
    else:
        meta_block = ""

    return (
        '  <div class="story-header">\n'
        f"{kicker_html}"
        f"  <h1>{_escape_text(title)}</h1>\n"
        f"{meta_block}"
        "  </div>"
    )


def build_epub(
    output_path: Path,
    title: str,
    body_xhtml: str,
    *,
    author: str = "",
    source: str = "",
    date: str = "",
    url: str = "",
    identifier: str = "",
    language: str = "en",
    word_count: int | None = None,
    include_cover: bool = True,
) -> None:
    """Create a clean, valid, e-ink-friendly EPUB 3.0 file with cover and NCX/Nav TOC."""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    book_id = identifier or f"urn:uuid:{uuid.uuid4()}"
    creator = author or source or "Saved Reading"
    modified_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    words = word_count if word_count is not None else count_words_in_xhtml(body_xhtml)

    header_html = _build_story_header_html(
        title,
        author=author,
        source=source,
        date=date,
        url=url,
        word_count=words,
    )

    content_xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        f"  <title>{_escape_text(title)}</title>\n"
        '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
        "</head>\n"
        "<body>\n"
        f"{header_html}\n"
        f"  {body_xhtml}\n"
        "</body>\n"
        "</html>\n"
    )
    _validate_xml(content_xhtml, "XHTML")

    toc_entries = [(title, "content.xhtml")]
    landmarks: list[tuple[str, str, str]] = []
    manifest_extra: list[str] = []
    spine_extra: list[str] = []
    meta_extra: list[str] = []
    cover_files: list[tuple[str, bytes]] = []

    if include_cover:
        cover_name, cover_mime, cover_bytes = create_article_cover(
            title,
            source=source,
            author=author,
            date=date,
            word_count=words,
        )
        cover_xhtml = _build_cover_xhtml(language, title, cover_name)
        meta_extra.append('    <meta name="cover" content="cover-image"/>')
        manifest_extra.append(
            f'    <item id="cover-image" href="{_escape_attr(cover_name)}" '
            f'media-type="{_escape_attr(cover_mime)}" properties="cover-image"/>'
        )
        manifest_extra.append(
            '    <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>'
        )
        spine_extra.append('    <itemref idref="cover"/>')
        landmarks.append(("cover", "Cover", "cover.xhtml"))
        cover_files.append((f"OEBPS/{cover_name}", cover_bytes))
        cover_files.append(("OEBPS/cover.xhtml", cover_xhtml.encode("utf-8")))

    landmarks.append(("bodymatter", title, "content.xhtml"))
    nav_xhtml = _build_nav_xhtml(language, toc_entries, landmarks=landmarks)
    toc_ncx = _build_toc_ncx(book_id, title, toc_entries)

    meta_extra_block = ("\n" + "\n".join(meta_extra)) if meta_extra else ""
    manifest_extra_block = ("\n" + "\n".join(manifest_extra)) if manifest_extra else ""
    spine_extra_block = ("\n" + "\n".join(spine_extra)) if spine_extra else ""

    content_opf = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">\n'
        '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        f'    <dc:identifier id="bookid">{_escape_text(book_id)}</dc:identifier>\n'
        f'    <dc:title>{_escape_text(title)}</dc:title>\n'
        f'    <dc:language>{_escape_text(language)}</dc:language>\n'
        f'    <dc:creator>{_escape_text(creator)}</dc:creator>\n'
        f'    <meta property="dcterms:modified">{modified_utc}</meta>{meta_extra_block}\n'
        "  </metadata>\n"
        "  <manifest>\n"
        '    <item id="content" href="content.xhtml" media-type="application/xhtml+xml"/>\n'
        '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\n'
        '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>\n'
        '    <item id="css" href="style.css" media-type="text/css"/>'
        f"{manifest_extra_block}\n"
        "  </manifest>\n"
        '  <spine toc="ncx">'
        f"{spine_extra_block}\n"
        '    <itemref idref="content"/>\n'
        "  </spine>\n"
        "</package>\n"
    )
    _validate_xml(content_opf, "content.opf")

    container_xml = _build_container_xml()

    with zipfile.ZipFile(output_path, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container_xml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", content_opf.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/nav.xhtml", nav_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/toc.ncx", toc_ncx.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/style.css", EPUB_CSS.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        for zip_name, payload in cover_files:
            zf.writestr(zip_name, payload, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.xhtml", content_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)


def build_newspaper_epub(
    output_path: Path,
    articles: list[dict[str, Any]],
    *,
    title: str = "The Daily Edition",
    date: str = "",
    language: str = "en",
    identifier: str = "",
    include_cover: bool = True,
) -> None:
    """Compile multiple articles into a single newspaper-style Daily Edition EPUB 3 file."""
    if not articles:
        raise ValueError("Cannot build a newspaper Daily Edition with no articles")

    output_path.parent.mkdir(parents=True, exist_ok=True)
    edition_date = (date or datetime.now().strftime("%Y-%m-%d")).strip()
    display_date = format_display_date(edition_date) or edition_date
    masthead = (title or "The Daily Edition").strip()
    book_title = f"{masthead} — {edition_date}" if edition_date and edition_date not in masthead else masthead
    book_id = identifier or f"urn:uuid:{uuid.uuid4()}"
    modified_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    normalized_articles: list[dict[str, Any]] = []
    for idx, art in enumerate(articles, start=1):
        body = str(art.get("body_xhtml") or "")
        wc = art.get("word_count")
        words = int(wc) if wc is not None else count_words_in_xhtml(body)
        normalized_articles.append({
            "index": idx,
            "href": f"story_{idx:02d}.xhtml",
            "id": f"story_{idx:02d}",
            "title": str(art.get("title") or f"Story {idx}").strip(),
            "author": str(art.get("author") or "").strip(),
            "source": str(art.get("source") or "").strip(),
            "date": str(art.get("date") or "").strip(),
            "url": str(art.get("url") or "").strip(),
            "body_xhtml": body,
            "word_count": words,
        })

    total_words = sum(a["word_count"] for a in normalized_articles)
    total_stories = len(normalized_articles)
    story_count_label = "1 story" if total_stories == 1 else f"{total_stories} stories"
    total_read_label = format_reading_time(total_words)

    front_items: list[str] = []
    for art in normalized_articles:
        meta_bits: list[str] = []
        if art["source"]:
            meta_bits.append(art["source"])
        if art["author"]:
            meta_bits.append(art["author"])
        meta_bits.append(format_reading_time(art["word_count"]))
        meta_str = " · ".join(meta_bits)
        front_items.append(
            "      <li>\n"
            f'        <span class="edition-toc-num">{art["index"]:02d}</span>'
            f'<a class="edition-toc-title" href="{_escape_attr(art["href"])}">{_escape_text(art["title"])}</a>\n'
            f'        <p class="edition-toc-meta">{_escape_text(meta_str)}</p>\n'
            "      </li>"
        )

    frontpage_xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        f"  <title>{_escape_text(book_title)}</title>\n"
        '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
        "</head>\n"
        "<body>\n"
        '  <div class="masthead">\n'
        f'    <p class="masthead-title">{_escape_text(masthead)}</p>\n'
        f'    <p class="dateline">{_escape_text(display_date)} · {_escape_text(story_count_label)} · {_escape_text(total_read_label)}</p>\n'
        "  </div>\n"
        '  <ol class="edition-toc">\n'
        + "\n".join(front_items)
        + "\n  </ol>\n"
        "</body>\n"
        "</html>\n"
    )
    _validate_xml(frontpage_xhtml, "frontpage.xhtml")

    story_files: list[tuple[str, bytes]] = []
    manifest_items: list[str] = [
        '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
        '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
        '    <item id="css" href="style.css" media-type="text/css"/>',
        '    <item id="frontpage" href="frontpage.xhtml" media-type="application/xhtml+xml"/>',
    ]
    spine_items: list[str] = []
    meta_extra: list[str] = []
    landmarks: list[tuple[str, str, str]] = []
    cover_files: list[tuple[str, bytes]] = []

    if include_cover:
        cover_name, cover_mime, cover_bytes = create_newspaper_cover(
            masthead,
            normalized_articles,
            date=edition_date,
        )
        cover_xhtml = _build_cover_xhtml(language, book_title, cover_name)
        meta_extra.append('    <meta name="cover" content="cover-image"/>')
        manifest_items.append(
            f'    <item id="cover-image" href="{_escape_attr(cover_name)}" '
            f'media-type="{_escape_attr(cover_mime)}" properties="cover-image"/>'
        )
        manifest_items.append(
            '    <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>'
        )
        spine_items.append('    <itemref idref="cover"/>')
        landmarks.append(("cover", "Cover", "cover.xhtml"))
        cover_files.append((f"OEBPS/{cover_name}", cover_bytes))
        cover_files.append(("OEBPS/cover.xhtml", cover_xhtml.encode("utf-8")))

    spine_items.append('    <itemref idref="frontpage"/>')
    landmarks.append(("toc", "Front Page", "frontpage.xhtml"))
    landmarks.append(("bodymatter", normalized_articles[0]["title"], normalized_articles[0]["href"]))

    toc_entries: list[tuple[str, str]] = [("Front Page", "frontpage.xhtml")]

    for art in normalized_articles:
        kicker = f"Story {art['index']} of {total_stories}"
        header_html = _build_story_header_html(
            art["title"],
            author=art["author"],
            source=art["source"],
            date=art["date"],
            url=art["url"],
            word_count=art["word_count"],
            kicker=kicker,
        )
        story_xhtml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<!DOCTYPE html>\n'
            f'<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="{_escape_attr(language)}">\n'
            "<head>\n"
            f"  <title>{_escape_text(art['title'])}</title>\n"
            '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
            "</head>\n"
            "<body>\n"
            f"{header_html}\n"
            f"  {art['body_xhtml']}\n"
            "</body>\n"
            "</html>\n"
        )
        _validate_xml(story_xhtml, art["href"])
        story_files.append((f"OEBPS/{art['href']}", story_xhtml.encode("utf-8")))
        manifest_items.append(
            f'    <item id="{_escape_attr(art["id"])}" href="{_escape_attr(art["href"])}" '
            'media-type="application/xhtml+xml"/>'
        )
        spine_items.append(f'    <itemref idref="{_escape_attr(art["id"])}"/>')
        toc_entries.append(
            (f"{art['title']} ({format_reading_time(art['word_count'])})", art["href"])
        )

    nav_xhtml = _build_nav_xhtml(language, toc_entries, landmarks=landmarks)
    toc_ncx = _build_toc_ncx(book_id, book_title, toc_entries)
    meta_extra_block = ("\n" + "\n".join(meta_extra)) if meta_extra else ""

    content_opf = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">\n'
        '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        f'    <dc:identifier id="bookid">{_escape_text(book_id)}</dc:identifier>\n'
        f'    <dc:title>{_escape_text(book_title)}</dc:title>\n'
        f'    <dc:language>{_escape_text(language)}</dc:language>\n'
        f'    <dc:creator>{_escape_text(masthead)}</dc:creator>\n'
        f'    <meta property="dcterms:modified">{modified_utc}</meta>{meta_extra_block}\n'
        "  </metadata>\n"
        "  <manifest>\n"
        + "\n".join(manifest_items)
        + "\n  </manifest>\n"
        '  <spine toc="ncx">\n'
        + "\n".join(spine_items)
        + "\n  </spine>\n"
        "</package>\n"
    )
    _validate_xml(content_opf, "content.opf")

    container_xml = _build_container_xml()

    with zipfile.ZipFile(output_path, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container_xml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", content_opf.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/nav.xhtml", nav_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/toc.ncx", toc_ncx.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/style.css", EPUB_CSS.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        for zip_name, payload in cover_files:
            zf.writestr(zip_name, payload, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/frontpage.xhtml", frontpage_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        for zip_name, payload in story_files:
            zf.writestr(zip_name, payload, compress_type=zipfile.ZIP_DEFLATED)


def validate_existing_epub(path: Path) -> str | None:
    """Validate that an existing EPUB file is a readable ZIP containing container.xml."""
    if not path.exists() or not path.is_file():
        return f"EPUB file not found: {path}"
    if not zipfile.is_zipfile(path):
        return f"File is not a valid ZIP/EPUB archive: {path}"
    try:
        with zipfile.ZipFile(path, "r") as zf:
            names = set(zf.namelist())
            if "META-INF/container.xml" not in names:
                return f"Missing META-INF/container.xml in {path}"
            if zf.testzip() is not None:
                return f"Corrupt ZIP entry in {path}"
    except Exception as exc:
        return f"Invalid EPUB archive: {exc}"
    return None


# ---------------------------------------------------------------------------
# Send-to-Kindle email delivery (stdlib smtplib + EmailMessage)
# ---------------------------------------------------------------------------


def _is_valid_email(value: str) -> bool:
    if not value or "\r" in value or "\n" in value or "\x00" in value:
        return False  # pragma: allowlist secret
    return bool(_EMAIL_RE.match(value.strip()))


def _env_bool(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() in {"1", "true", "yes", "on"}


def _clean_attachment_filename(path: Path) -> str:
    name = path.name.replace("\r", "").replace("\n", "").replace("\x00", "").strip()
    return name or "document.epub"


def _resolve_kindle_config(args: argparse.Namespace) -> dict[str, Any]:
    kindle_email = (getattr(args, "kindle_email", "") or os.environ.get("KINDLE_EMAIL", "")).strip()
    smtp_host = (getattr(args, "smtp_host", "") or os.environ.get("SMTP_HOST", "")).strip()
    smtp_ssl = bool(getattr(args, "smtp_ssl", None)) or _env_bool("SMTP_SSL")

    cli_port = getattr(args, "smtp_port", None)
    if cli_port is not None:
        smtp_port = int(cli_port)
    elif os.environ.get("SMTP_PORT", "").strip():
        raw_port = os.environ["SMTP_PORT"].strip()
        try:
            smtp_port = int(raw_port)
        except ValueError as exc:
            raise ValueError(f"Invalid SMTP_PORT value {raw_port!r}: must be an integer.") from exc
    else:
        smtp_port = DEFAULT_SMTP_PORT_SSL if smtp_ssl else DEFAULT_SMTP_PORT_STARTTLS

    smtp_user = (getattr(args, "smtp_user", "") or os.environ.get("SMTP_USER", "")).strip()
    cli_pass = getattr(args, "smtp_password", None)
    smtp_password = cli_pass if (cli_pass is not None and cli_pass != "") else os.environ.get("SMTP_PASSWORD", "")
    from_email = (getattr(args, "from_email", "") or os.environ.get("SMTP_FROM", "") or smtp_user).strip()
    subject = (getattr(args, "subject", "") or "").strip()
    body = getattr(args, "body", "") or ""
    dry_run = bool(getattr(args, "dry_run", None))
    smtp_timeout = int(getattr(args, "smtp_timeout", DEFAULT_SMTP_TIMEOUT) or DEFAULT_SMTP_TIMEOUT)

    return {
        "kindle_email": kindle_email,
        "from_email": from_email,
        "smtp_host": smtp_host,
        "smtp_port": smtp_port,
        "smtp_ssl": smtp_ssl,
        "smtp_user": smtp_user,
        "smtp_password": smtp_password,
        "subject": subject,
        "body": body,
        "dry_run": dry_run,
        "timeout": smtp_timeout,
    }


def validate_kindle_attachments(epub_paths: list[Path]) -> tuple[list[dict[str, Any]], int]:
    """Validate attachments against Amazon Send-to-Kindle format, count, and size limits."""
    if not epub_paths:
        raise ValueError("At least one .epub file is required.")

    if len(epub_paths) > KINDLE_MAX_ATTACHMENTS:
        raise ValueError(
            f"Too many attachments ({len(epub_paths)}): Amazon Send-to-Kindle allows at most "
            f"{KINDLE_MAX_ATTACHMENTS} files per email. Split them across multiple emails."
        )

    attachments: list[dict[str, Any]] = []
    total_bytes = 0

    for path in epub_paths:
        if not path.exists() or not path.is_file():
            raise ValueError(f"Attachment not found: {path}")

        ext = path.suffix.lower()
        if ext in _LEGACY_KINDLE_EXTENSIONS:
            raise ValueError(
                f"Unsupported legacy Kindle format {path.name!r}: Amazon deprecated {ext} "
                "for Send-to-Kindle email. Send an .epub file instead (Amazon converts EPUB natively)."
            )
        if ext != ".epub":
            raise ValueError(
                f"Unsupported attachment {path.name!r}: Send-to-Kindle requires .epub files."
            )

        err = validate_existing_epub(path)
        if err:
            raise ValueError(err)

        size_bytes = path.stat().st_size
        total_bytes += size_bytes
        attachments.append({
            "path": str(path),
            "filename": _clean_attachment_filename(path),
            "size_bytes": size_bytes,
            "size_mb": round(size_bytes / (1024 * 1024), 3),
            "mime_type": "application/epub+zip",
        })

    if total_bytes > KINDLE_MAX_EMAIL_BYTES:
        mb = total_bytes / (1024 * 1024)
        raise ValueError(
            f"Total attachment size ({mb:.2f} MB) exceeds Amazon Send-to-Kindle's 50 MB per-email limit. "
            "Send fewer files per email or reduce embedded image sizes."
        )

    return attachments, total_bytes


def build_kindle_email_message(
    kindle_email: str,
    from_email: str,
    epub_paths: list[Path],
    *,
    subject: str = "",
    body: str = "",
) -> EmailMessage:
    """Build a MIME EmailMessage attaching one or more .epub files as application/epub+zip."""
    resolved_subject = subject.strip()
    if not resolved_subject:
        if len(epub_paths) == 1:
            resolved_subject = f"Kindle Delivery: {epub_paths[0].stem}"
        else:
            resolved_subject = f"Kindle Delivery ({len(epub_paths)} EPUBs)"

    msg = EmailMessage()
    msg["To"] = kindle_email
    msg["From"] = from_email
    msg["Subject"] = resolved_subject
    msg.set_content(body or "Delivered via to_epub.py.")

    for path in epub_paths:
        msg.add_attachment(
            path.read_bytes(),
            maintype="application",
            subtype="epub+zip",
            filename=_clean_attachment_filename(path),
        )
    return msg


def send_epubs_to_kindle(
    epub_paths: list[Path],
    *,
    kindle_email: str,
    from_email: str = "",
    smtp_host: str = "",
    smtp_port: int | None = None,
    smtp_ssl: bool = False,  # pragma: allowlist secret
    smtp_user: str = "",
    smtp_password: str = "",
    subject: str = "",
    body: str = "",
    dry_run: bool = False,  # pragma: allowlist secret
    timeout: int = DEFAULT_SMTP_TIMEOUT,
) -> dict[str, Any]:
    """Validate and email one or more .epub files to a Send-to-Kindle address via SMTP."""
    target = kindle_email.strip()
    if not target:
        raise ValueError(
            "Missing Kindle email address. Pass --kindle-email <name>@kindle.com or set KINDLE_EMAIL."
        )
    if not _is_valid_email(target):
        raise ValueError(f"Invalid Kindle email address: {target!r}")

    warnings: list[str] = []
    if not target.lower().endswith("@kindle.com"):
        warnings.append(
            f"Recipient {target!r} does not end with '@kindle.com'. Verify that this address "
            "forwards to your Kindle or double-check your Send-to-Kindle email in Amazon settings."
        )

    resolved_from = (from_email or smtp_user).strip()
    if resolved_from and not _is_valid_email(resolved_from):
        raise ValueError(f"Invalid sender email address: {resolved_from!r}")

    attachments, total_bytes = validate_kindle_attachments(epub_paths)

    resolved_port = (
        int(smtp_port)
        if smtp_port is not None
        else (DEFAULT_SMTP_PORT_SSL if smtp_ssl else DEFAULT_SMTP_PORT_STARTTLS)
    )
    resolved_subject = subject.strip() or (
        f"Kindle Delivery: {epub_paths[0].stem}"
        if len(epub_paths) == 1
        else f"Kindle Delivery ({len(epub_paths)} EPUBs)"
    )

    result: dict[str, Any] = {
        "status": "dry_run" if dry_run else "sent",
        "dry_run": dry_run,
        "to": target,
        "from": resolved_from,
        "subject": resolved_subject,
        "smtp_host": smtp_host.strip(),
        "smtp_port": resolved_port,
        "smtp_ssl": bool(smtp_ssl),
        "attachments": attachments,
        "attachment_count": len(attachments),
        "total_bytes": total_bytes,
        "total_mb": round(total_bytes / (1024 * 1024), 3),
        "warnings": warnings,
    }

    if dry_run:
        return result

    host = smtp_host.strip()
    if not host:
        raise ValueError(
            "Missing SMTP host. Pass --smtp-host or set SMTP_HOST (for example smtp.gmail.com)."
        )
    if not resolved_from:
        raise ValueError(
            "Missing sender email. Pass --from-email / --smtp-user or set SMTP_FROM / SMTP_USER. "
            "Ensure this exact address is listed in Amazon's Approved Personal Document E-mail List."
        )
    if not smtp_user.strip():
        raise ValueError(
            "Missing SMTP username. Pass --smtp-user or set SMTP_USER in your environment."
        )
    if not smtp_password:
        raise ValueError(
            "Missing SMTP password. Set SMTP_PASSWORD in your environment (never hardcode passwords "
            "in files) or pass --smtp-password."
        )

    msg = build_kindle_email_message(
        target,
        resolved_from,
        epub_paths,
        subject=resolved_subject,
        body=body,
    )

    ssl_ctx = ssl.create_default_context()
    try:
        if smtp_ssl:
            with smtplib.SMTP_SSL(host, resolved_port, timeout=timeout, context=ssl_ctx) as server:
                server.login(smtp_user.strip(), smtp_password)
                server.send_message(msg)
        else:
            with smtplib.SMTP(host, resolved_port, timeout=timeout) as server:
                server.ehlo()
                server.starttls(context=ssl_ctx)
                server.ehlo()
                server.login(smtp_user.strip(), smtp_password)
                server.send_message(msg)
    except smtplib.SMTPAuthenticationError as exc:
        raise RuntimeError(
            f"SMTP authentication failed for {smtp_user.strip()!r} on {host}:{resolved_port}. "
            "Check SMTP_USER and SMTP_PASSWORD — Gmail, iCloud, and Outlook require an App Password "
            f"when 2FA is enabled. ({exc})"
        ) from exc
    except smtplib.SMTPSenderRefused as exc:
        raise RuntimeError(
            f"SMTP server rejected sender {resolved_from!r}: {exc}. Verify SMTP_FROM matches your "
            "authenticated SMTP account and is listed in Amazon's Approved Personal Document E-mail List."
        ) from exc
    except smtplib.SMTPRecipientsRefused as exc:
        raise RuntimeError(
            f"SMTP server rejected recipient {target!r}: {exc}. Double-check your Send-to-Kindle "
            "email address in Amazon Manage Your Content and Devices."
        ) from exc
    except (smtplib.SMTPException, OSError) as exc:
        raise RuntimeError(
            f"Failed to send email via {host}:{resolved_port}: {exc}. Check SMTP host/port/TLS "
            f"settings and confirm {resolved_from!r} is on Amazon's Approved Personal Document E-mail List."
        ) from exc

    return result


# ---------------------------------------------------------------------------
# Subcommand handlers
# ---------------------------------------------------------------------------


def _load_manifest_items(manifest_arg: str) -> list[Any]:
    if manifest_arg == "-":
        manifest = json.load(sys.stdin)
    else:
        with Path(manifest_arg).open("r", encoding="utf-8") as fh:
            manifest = json.load(fh)
    if isinstance(manifest, dict) and isinstance(manifest.get("items"), list):
        return manifest["items"]
    if isinstance(manifest, list):
        return manifest
    raise ValueError('Manifest must be {"items": [...]} or a JSON list')


def _extract_manifest_article(
    item: dict[str, Any],
    *,
    timeout: int,
    min_words: int,
) -> tuple[dict[str, Any] | None, str | None, str | None]:
    """Extract a url/content manifest item into a normalized article dict.

    Returns (article_dict, skip_reason, error_reason).
    """
    kind = str(item.get("kind") or "").strip().lower()
    if kind == "url":
        url = str(item.get("url") or "").strip()
        if not url:
            return None, None, "Missing required field 'url'"
        article, fetch_err = fetch_url_article(url, timeout=timeout)
        excerpt = str(item.get("fallback_body") or "")
        if excerpt:
            excerpt_xhtml, excerpt_words = sanitize_html_fragment(excerpt, base_url=url)
            fetched_words = article["word_count"] if article else 0
            if excerpt_words >= RSS_FALLBACK_MIN_WORDS and fetched_words < max(min_words, excerpt_words):
                return {
                    "kind": "url",
                    "title": str(item.get("title") or "Untitled").strip(),
                    "author": str(item.get("author") or "").strip(),
                    "date": str(item.get("date") or "").strip(),
                    "source": str(item.get("source") or "").strip(),
                    "url": url,
                    "body_xhtml": excerpt_xhtml,
                    "word_count": excerpt_words,
                    "excerpt_only": True,
                }, None, None
        if fetch_err or article is None:
            return None, fetch_err or "Failed to extract article", None
        word_count = article["word_count"]
        plain = article["plain_text"]
        if min_words > 0 and word_count < min_words:
            paywall_hit = any(p.search(plain) for p in PAYWALL_PATTERNS)
            reason = (
                f"Likely login wall/bot block ({word_count} words < {min_words} minimum)"
                if paywall_hit
                else f"Too short for long-form ({word_count} words < {min_words} minimum)"
            )
            return None, reason, None
        return {
            "kind": "url",
            "title": str(item.get("title") or article["title"]).strip(),
            "author": str(item.get("author") or article["author"]).strip(),
            "date": str(item.get("date") or article["date"]).strip(),
            "source": str(item.get("source") or article["source"]).strip(),
            "url": url,
            "body_xhtml": article["body_xhtml"],
            "word_count": word_count,
        }, None, None

    if kind == "content":
        title = str(item.get("title") or "").strip()
        if not title:
            return None, None, "Missing required field 'title'"
        if item.get("body_file"):
            body_raw = Path(item["body_file"]).read_text(encoding="utf-8")
        elif item.get("body") is not None:
            body_raw = str(item["body"])
        else:
            return None, None, "Missing 'body' or 'body_file'"

        fmt = str(item.get("format") or "html").strip().lower()
        if fmt == "html":
            body_xhtml, word_count = sanitize_html_fragment(body_raw, base_url=item.get("url"))
        elif fmt in {"markdown", "md"}:
            body_xhtml, word_count = markdown_to_xhtml(body_raw)
        elif fmt in {"text", "txt", "plain"}:
            body_xhtml, word_count = plain_text_to_xhtml(body_raw)
        else:
            return None, None, f"Unsupported format: {fmt!r}"

        if not body_xhtml.strip():
            return None, "Empty body after conversion", None

        return {
            "kind": "content",
            "title": title,
            "author": str(item.get("author") or "").strip(),
            "date": str(item.get("date") or "").strip(),
            "source": str(item.get("source") or "").strip(),
            "url": str(item.get("url") or "").strip(),
            "body_xhtml": body_xhtml,
            "word_count": word_count,
        }, None, None

    return None, None, f"Unsupported manifest kind: {kind!r}"


def cmd_convert(args: argparse.Namespace) -> int:
    _ensure_dependencies(require_requests=False)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    inputs = list(args.inputs or [])
    if not inputs and not args.manifest and not args.rss:
        raise SystemExit("Error: provide at least one URL/file input, --manifest, or --rss")

    newspaper_mode = bool(args.newspaper)
    include_cover = not bool(args.no_cover)

    converted: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = []
    used_paths: set[Path] = set()
    newspaper_articles: list[dict[str, Any]] = []
    single_input = (not newspaper_mode) and len(inputs) == 1 and not args.manifest and not args.rss

    for raw in inputs:
        is_url = raw.lower().startswith(("http://", "https://"))
        try:
            if is_url:
                article, fetch_err = fetch_url_article(raw, timeout=args.timeout)
                if fetch_err or article is None:
                    errors.append({"input": raw, "error": fetch_err or "Failed to extract article"})
                    continue

                word_count = article["word_count"]
                if args.min_words > 0 and word_count < args.min_words:
                    paywall_hit = any(p.search(article["plain_text"]) for p in PAYWALL_PATTERNS)
                    reason = (
                        f"Likely login wall/bot block ({word_count} words < {args.min_words} minimum)"
                        if paywall_hit
                        else f"Too short ({word_count} words < {args.min_words} minimum)"
                    )
                    errors.append({"input": raw, "error": reason})
                    continue

                title = (args.title if (single_input and args.title) else "") or article["title"] or "Untitled"
                author = args.author or article["author"]
                date = ("" if newspaper_mode else args.date) or article["date"]
                source = args.source or article["source"]
                if newspaper_mode:
                    newspaper_articles.append({
                        "title": title,
                        "author": author,
                        "source": source,
                        "date": date,
                        "url": raw,
                        "body_xhtml": article["body_xhtml"],
                        "word_count": word_count,
                    })
                    continue

                epub_path = unique_epub_path(out_dir, title, used_paths, overwrite=args.overwrite)
                build_epub(
                    epub_path,
                    title,
                    article["body_xhtml"],
                    author=author,
                    source=source,
                    date=date,
                    url=raw,
                    identifier=normalize_url(raw),
                    language=args.language,
                    word_count=word_count,
                    include_cover=include_cover,
                )
                converted.append({
                    "input": raw,
                    "epub_path": str(epub_path),
                    "title": title,
                    "kind": "url",
                    "word_count": word_count,
                })
                continue

            src_path = Path(raw)
            if not src_path.exists() or not src_path.is_file():
                errors.append({"input": raw, "error": f"File not found: {src_path}"})
                continue

            ext = src_path.suffix.lower()
            if ext == ".epub":
                if newspaper_mode:
                    errors.append({
                        "input": raw,
                        "error": "Existing .epub files cannot be merged into a --newspaper Daily Edition",
                    })
                    continue
                err = validate_existing_epub(src_path)
                if err:
                    errors.append({"input": raw, "error": err})
                    continue
                title = (args.title if (single_input and args.title) else "") or src_path.stem
                dest_path = unique_epub_path(out_dir, title, used_paths, overwrite=args.overwrite)
                if src_path.resolve() != dest_path.resolve():
                    shutil.copy2(src_path, dest_path)
                converted.append({
                    "input": raw,
                    "epub_path": str(dest_path),
                    "title": title,
                    "kind": "epub",
                    "word_count": None,
                })
                continue

            raw_text = src_path.read_text(encoding="utf-8")

            if ext in HTML_EXTENSIONS:
                article = extract_article_from_html(raw_text, url="")
                body_xhtml = article["body_xhtml"]
                word_count = article["word_count"]
                if not body_xhtml.strip():
                    body_xhtml, word_count = sanitize_html_fragment(raw_text)
                if not body_xhtml.strip():
                    errors.append({"input": raw, "error": "Empty HTML content after sanitization"})
                    continue
                title = (args.title if (single_input and args.title) else "") or article["title"] or src_path.stem
                author = args.author or article["author"]
                date = ("" if newspaper_mode else args.date) or article["date"]
                source = args.source or article["source"]
                kind = "html"

            elif ext in MARKDOWN_EXTENSIONS:
                fm, md_body = _split_markdown_frontmatter(raw_text)
                leading_title, md_rest = _extract_leading_md_title(md_body)
                if leading_title and not (single_input and args.title) and not fm.get("title"):
                    md_for_body = md_rest
                elif leading_title and normalize_title(leading_title) == normalize_title(
                    (args.title if single_input else "") or fm.get("title") or ""
                ):
                    md_for_body = md_rest
                else:
                    md_for_body = md_body
                body_xhtml, word_count = markdown_to_xhtml(md_for_body)
                if not body_xhtml.strip():
                    errors.append({"input": raw, "error": "Empty Markdown content after conversion"})
                    continue
                title = (
                    (args.title if (single_input and args.title) else "")
                    or fm.get("title")
                    or leading_title
                    or src_path.stem
                )
                author = args.author or fm.get("author", "")
                date = ("" if newspaper_mode else args.date) or fm.get("date", "")
                source = args.source or fm.get("source", "")
                kind = "markdown"

            elif ext in TEXT_EXTENSIONS:
                body_xhtml, word_count = plain_text_to_xhtml(raw_text)
                if not body_xhtml.strip():
                    errors.append({"input": raw, "error": "Empty text content"})
                    continue
                title = (args.title if (single_input and args.title) else "") or src_path.stem
                author = args.author or ""
                date = "" if newspaper_mode else args.date
                source = args.source or ""
                kind = "text"

            else:
                errors.append({
                    "input": raw,
                    "error": (
                        f"Unsupported file extension {ext!r}. "
                        "Supported inputs: http(s):// URLs, .html, .htm, .xhtml, .md, .markdown, .txt, .epub"
                    ),
                })
                continue

            if newspaper_mode:
                newspaper_articles.append({
                    "title": title,
                    "author": author,
                    "source": source,
                    "date": date,
                    "url": "",
                    "body_xhtml": body_xhtml,
                    "word_count": word_count,
                })
                continue

            epub_path = unique_epub_path(out_dir, title, used_paths, overwrite=args.overwrite)
            build_epub(
                epub_path,
                title,
                body_xhtml,
                author=author,
                source=source,
                date=date,
                language=args.language,
                word_count=word_count,
                include_cover=include_cover,
            )
            converted.append({
                "input": raw,
                "epub_path": str(epub_path),
                "title": title,
                "kind": kind,
                "word_count": word_count,
            })

        except Exception as exc:
            errors.append({
                "input": raw,
                "error": f"{exc.__class__.__name__}: {exc}",
            })

    if args.manifest or args.rss:
        candidates: list[Any] = []
        if args.manifest:
            try:
                candidates = list(_load_manifest_items(args.manifest))
            except Exception as exc:
                errors.append({"input": args.manifest, "error": f"{exc.__class__.__name__}: {exc}"})
        candidates.extend({"kind": "rss", "url": feed} for feed in args.rss)
        candidates, feed_errors = expand_feed_items(candidates, args)
        errors.extend({"input": err["url"], "error": err["error"]} for err in feed_errors)

        for idx, item in enumerate(candidates):
            if not isinstance(item, dict):
                errors.append({"input": f"manifest[{idx}]", "error": "Manifest entry must be a JSON object"})
                continue
            try:
                art, skip_reason, err_reason = _extract_manifest_article(
                    item, timeout=args.timeout, min_words=args.min_words
                )
                if err_reason or skip_reason or art is None:
                    errors.append({
                        "input": item.get("url") or item.get("title") or f"manifest[{idx}]",
                        "error": err_reason or skip_reason or "Failed to extract item",
                    })
                    continue
                if newspaper_mode:
                    newspaper_articles.append(art)
                else:
                    epub_path = unique_epub_path(out_dir, art["title"], used_paths, overwrite=args.overwrite)
                    build_epub(
                        epub_path,
                        art["title"],
                        art["body_xhtml"],
                        author=art["author"],
                        source=art["source"],
                        date=art["date"],
                        url=art["url"],
                        identifier=normalize_url(art["url"]) if art["url"] else "",
                        language=args.language,
                        word_count=art["word_count"],
                        include_cover=include_cover,
                    )
                    converted.append({
                        "input": item.get("url") or item.get("title") or f"manifest[{idx}]",
                        "epub_path": str(epub_path),
                        "title": art["title"],
                        "kind": art["kind"],
                        "word_count": art["word_count"],
                    })
            except Exception as exc:
                errors.append({
                    "input": item.get("url") or item.get("title") or f"manifest[{idx}]",
                    "error": f"{exc.__class__.__name__}: {exc}",
                })

    if newspaper_mode and newspaper_articles:
        masthead = args.title.strip() if args.title and args.title.strip() else "The Daily Edition"
        edition_date = (args.date or datetime.now().strftime("%Y-%m-%d")).strip()
        filename_title = f"{masthead} - {edition_date}" if edition_date else masthead
        epub_path = unique_epub_path(out_dir, filename_title, used_paths, overwrite=args.overwrite)
        build_newspaper_epub(
            epub_path,
            newspaper_articles,
            title=masthead,
            date=edition_date,
            language=args.language,
            include_cover=include_cover,
        )
        total_words = sum(int(a.get("word_count") or 0) for a in newspaper_articles)
        converted.append({
            "epub_path": str(epub_path),
            "title": f"{masthead} — {edition_date}" if edition_date else masthead,
            "kind": "newspaper",
            "date": edition_date,
            "story_count": len(newspaper_articles),
            "word_count": total_words,
            "stories": [a["title"] for a in newspaper_articles],
        })

    output: dict[str, Any] = {"converted": converted, "errors": errors}
    rc = 0 if not errors else 1

    if getattr(args, "send_kindle", None):
        epub_paths = [Path(e["epub_path"]) for e in converted if e.get("epub_path")]
        if epub_paths:
            try:
                cfg = _resolve_kindle_config(args)
                delivery = send_epubs_to_kindle(epub_paths, **cfg)
                for warning in delivery.get("warnings", []):
                    print(f"Warning: {warning}", file=sys.stderr)
                output["kindle_delivery"] = delivery
            except (ValueError, RuntimeError) as exc:
                print(f"Error: {exc}", file=sys.stderr)
                output["kindle_delivery"] = {"status": "error", "error": str(exc)}
                rc = 1
        else:
            output["kindle_delivery"] = {"status": "skipped", "reason": "No EPUBs generated to send"}

    print(json.dumps(output, ensure_ascii=False))  # pragma: allowlist secret
    return rc


def cmd_state(args: argparse.Namespace) -> int:
    state_file = Path(args.state_file)
    data = load_sent(state_file, create_if_missing=True)
    items = data["items"]

    bookmark_ids: list[str] = []
    seen_b: set[str] = set()
    email_ids: list[str] = []
    seen_e: set[str] = set()
    attachment_ids: list[str] = []
    seen_a: set[str] = set()
    urls: list[str] = []
    seen_u: set[str] = set()

    latest_bookmark_id: str | None = None
    latest_bookmark_key: tuple[str, int] | None = None

    for idx, item in enumerate(items):
        bid = str(item.get("bookmark_id") or "").strip()
        if bid:
            if bid not in seen_b:
                seen_b.add(bid)
                bookmark_ids.append(bid)
            key = (str(item.get("sent_at") or ""), idx)
            if latest_bookmark_key is None or key >= latest_bookmark_key:
                latest_bookmark_key = key
                latest_bookmark_id = bid

        eid = str(item.get("email_message_id") or "").strip()
        if eid and eid not in seen_e:
            seen_e.add(eid)
            email_ids.append(eid)

        aid = str(item.get("attachment_id") or "").strip()
        if aid and aid not in seen_a:
            seen_a.add(aid)
            attachment_ids.append(aid)

        norm_u = normalize_url(item.get("url"))
        if norm_u and norm_u not in seen_u:
            seen_u.add(norm_u)
            urls.append(norm_u)

    result = {
        "bookmark_ids": bookmark_ids,
        "latest_bookmark_id": latest_bookmark_id,
        "email_message_ids": email_ids,
        "attachment_ids": attachment_ids,
        "urls": urls,
        "feed_entry_ids": sorted(SentIndex(items).feed_entry_ids),
        "count": len(items),
    }
    print(json.dumps(result, ensure_ascii=False))
    return 0


def _build_record_metadata(item: dict[str, Any], resolved_title: str) -> dict[str, Any]:
    meta: dict[str, Any] = {"title": resolved_title}
    for key in ("url", "bookmark_id", "email_message_id", "attachment_id", "feed_entry_id"):
        val = item.get(key)
        if val is not None and str(val).strip():
            meta[key] = str(val).strip()
    return meta


def cmd_prepare(args: argparse.Namespace) -> int:
    _ensure_dependencies(require_requests=False)
    state_file = Path(args.state_file)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    sent_data = load_sent(state_file, create_if_missing=False)
    index = SentIndex(sent_data["items"])
    if not args.manifest and not args.rss:
        raise SystemExit("Error: provide --manifest or --rss")
    candidates = list(_load_manifest_items(args.manifest)) if args.manifest else []
    candidates.extend({"kind": "rss", "url": feed} for feed in args.rss)
    candidates, feed_errors = expand_feed_items(candidates, args)

    newspaper_mode = bool(getattr(args, "newspaper", None))
    include_cover = not bool(getattr(args, "no_cover", None))

    ready: list[dict[str, Any]] = []
    record_items: list[dict[str, Any]] = []
    newspaper_articles: list[dict[str, Any]] = []
    skipped_duplicate: list[dict[str, Any]] = []
    skipped_unreadable: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = list(feed_errors)
    used_paths: set[Path] = set()

    for idx, item in enumerate(candidates):
        if not isinstance(item, dict):
            errors.append({"index": idx, "error": "Manifest entry must be a JSON object"})
            continue

        kind = str(item.get("kind") or "").strip().lower()
        if kind not in {"url", "content", "epub"}:
            errors.append({"index": idx, "title": item.get("title"), "error": f"Unknown kind: {kind!r}"})
            continue

        dup_reason = index.duplicate_reason(item, kind=kind)
        if dup_reason:
            skipped_duplicate.append({
                "kind": kind,
                "title": item.get("title") or "",
                "url": item.get("url") or "",
                "bookmark_id": item.get("bookmark_id") or "",
                "email_message_id": item.get("email_message_id") or "",
                "attachment_id": item.get("attachment_id") or "",
                "reason": f"duplicate ({dup_reason})",
            })
            continue

        try:
            if kind in {"url", "content"}:
                art, skip_reason, err_reason = _extract_manifest_article(
                    item, timeout=args.timeout, min_words=args.min_words
                )
                if err_reason:
                    err_entry: dict[str, Any] = {"index": idx, "kind": kind, "error": err_reason}
                    if item.get("title"):
                        err_entry["title"] = item.get("title")
                    errors.append(err_entry)
                    continue
                if skip_reason or art is None:
                    skipped_unreadable.append({
                        "url": item.get("url") or "",
                        "title": item.get("title") or "",
                        "reason": skip_reason or "Failed to extract article",
                    })
                    continue

                meta = _build_record_metadata(item, art["title"])
                index.add(meta)

                if newspaper_mode:
                    newspaper_articles.append(art)
                    record_items.append({
                        "title": art["title"],
                        "kind": kind,
                        "word_count": art["word_count"],
                        "metadata": meta,
                    })
                else:
                    epub_path = unique_epub_path(out_dir, art["title"], used_paths)
                    ident = (
                        f"bookmark-{item['bookmark_id']}"
                        if item.get("bookmark_id")
                        else (normalize_url(art["url"]) if art["url"] else f"urn:uuid:{uuid.uuid4()}")
                    )
                    build_epub(
                        epub_path,
                        art["title"],
                        art["body_xhtml"],
                        author=art["author"],
                        source=art["source"],
                        date=art["date"],
                        url=art["url"],
                        identifier=ident,
                        language=args.language,
                        word_count=art["word_count"],
                        include_cover=include_cover,
                    )
                    entry = {
                        "epub_path": str(epub_path),
                        "title": art["title"],
                        "kind": kind,
                        "word_count": art["word_count"],
                        "metadata": meta,
                    }
                    ready.append(entry)
                    record_items.append(entry)

            elif kind == "epub":
                src_raw = str(item.get("epub_path") or "").strip()
                if not src_raw:
                    errors.append({"index": idx, "kind": kind, "error": "Missing required field 'epub_path'"})
                    continue
                src_path = Path(src_raw)
                err = validate_existing_epub(src_path)
                if err:
                    skipped_unreadable.append({
                        "url": item.get("url") or "",
                        "title": item.get("title") or src_path.stem,
                        "reason": err,
                    })
                    continue

                title = str(item.get("title") or src_path.stem).strip()
                dest_path = unique_epub_path(out_dir, title, used_paths)
                if src_path.resolve() != dest_path.resolve():
                    shutil.copy2(src_path, dest_path)

                meta = _build_record_metadata(item, title)
                index.add(meta)
                entry = {
                    "epub_path": str(dest_path),
                    "title": title,
                    "kind": "epub",
                    "word_count": None,
                    "metadata": meta,
                }
                ready.append(entry)
                record_items.append(entry)

        except Exception as exc:
            errors.append({
                "index": idx,
                "kind": kind,
                "title": item.get("title") or "",
                "url": item.get("url") or "",
                "error": f"{exc.__class__.__name__}: {exc}",
            })

    if newspaper_mode and newspaper_articles:
        masthead = (getattr(args, "title", "") or "").strip() or "The Daily Edition"
        edition_date = (getattr(args, "date", "") or datetime.now().strftime("%Y-%m-%d")).strip()
        filename_title = f"{masthead} - {edition_date}" if edition_date else masthead
        epub_path = unique_epub_path(out_dir, filename_title, used_paths)
        build_newspaper_epub(
            epub_path,
            newspaper_articles,
            title=masthead,
            date=edition_date,
            language=args.language,
            include_cover=include_cover,
        )
        total_words = sum(int(a.get("word_count") or 0) for a in newspaper_articles)
        ready.insert(0, {
            "epub_path": str(epub_path),
            "title": f"{masthead} — {edition_date}" if edition_date else masthead,
            "kind": "newspaper",
            "date": edition_date,
            "story_count": len(newspaper_articles),
            "word_count": total_words,
            "stories": [a["title"] for a in newspaper_articles],
        })

    prepared_path = out_dir / "prepared.json"
    atomic_write_json(prepared_path, {"items": record_items})

    summary: dict[str, Any] = {
        "ready": ready,
        "skipped_duplicate": skipped_duplicate,
        "skipped_unreadable": skipped_unreadable,
        "errors": errors,
        "prepared_file": str(prepared_path),
    }
    rc = 0

    if getattr(args, "send_kindle", None):
        epub_paths = [Path(e["epub_path"]) for e in ready if e.get("epub_path")]
        if epub_paths:
            try:
                cfg = _resolve_kindle_config(args)
                delivery = send_epubs_to_kindle(epub_paths, **cfg)
                for warning in delivery.get("warnings", []):
                    print(f"Warning: {warning}", file=sys.stderr)
                summary["kindle_delivery"] = delivery
            except (ValueError, RuntimeError) as exc:
                print(f"Error: {exc}", file=sys.stderr)
                summary["kindle_delivery"] = {"status": "error", "error": str(exc)}
                rc = 1
        else:
            summary["kindle_delivery"] = {"status": "skipped", "reason": "No new EPUBs ready to send"}

    print(json.dumps(summary, ensure_ascii=False))
    return rc


def cmd_record(args: argparse.Namespace) -> int:
    state_file = Path(args.state_file)
    source_arg = args.items_json if args.items_json is not None else args.prepared

    if source_arg == "-":
        raw = json.load(sys.stdin)
    else:
        with Path(source_arg).open("r", encoding="utf-8") as fh:
            raw = json.load(fh)

    if isinstance(raw, dict) and isinstance(raw.get("items"), list):
        entries = raw["items"]
    elif isinstance(raw, dict) and isinstance(raw.get("ready"), list):
        entries = raw["ready"]
    elif isinstance(raw, list):
        entries = raw
    else:
        raise ValueError("Input must be a JSON list or an object containing 'items' or 'ready'")

    sent_data = load_sent(state_file, create_if_missing=True)
    index = SentIndex(sent_data["items"])
    tz = resolve_timezone(args.tz)
    now_iso = datetime.now(tz).isoformat(timespec="seconds")

    added = 0
    skipped_existing = 0

    for entry in entries:
        if not isinstance(entry, dict):
            continue
        meta = entry["metadata"] if isinstance(entry.get("metadata"), dict) else entry
        kind = entry.get("kind")
        if index.duplicate_reason(meta, kind=kind):
            skipped_existing += 1
            continue

        record: dict[str, Any] = {"title": str(meta.get("title") or "Untitled").strip()}
        for key in ("url", "bookmark_id", "email_message_id", "attachment_id", "feed_entry_id"):
            val = meta.get(key)
            if val is not None and str(val).strip():
                record[key] = str(val).strip()
        record["sent_at"] = str(meta.get("sent_at") or now_iso)
        dest = str(meta.get("to") or args.to or "").strip()
        if dest:
            record["to"] = dest

        sent_data["items"].append(record)
        index.add(record)
        added += 1

    if added > 0 or not state_file.exists():
        atomic_write_json(state_file, sent_data)

    print(json.dumps({
        "added": added,
        "skipped_existing": skipped_existing,
        "total": len(sent_data["items"]),
        "state_file": str(state_file),
    }, ensure_ascii=False))
    return 0


def cmd_fetch_rss(args: argparse.Namespace) -> int:
    index = SentIndex(load_sent(Path(args.state_file))["items"])
    feeds = [{"kind": "rss", "url": feed} for feed in args.feeds]
    entries, errors = expand_feed_items(feeds, args)

    items: list[Any] = []
    if args.append and args.out != "-" and Path(args.out).exists():
        items = list(_load_manifest_items(args.out))
        for item in items:
            if isinstance(item, dict):
                index.add(item)

    added = 0
    skipped_duplicate = 0
    for entry in entries:
        if index.duplicate_reason(entry, kind=entry["kind"]):
            skipped_duplicate += 1
            continue
        index.add(entry)
        items.append(entry)
        added += 1

    for err in errors:
        print(f"Warning: {err['url']}: {err['error']}", file=sys.stderr)
    if args.out == "-":
        print(json.dumps({"items": items}, ensure_ascii=False))  # pragma: allowlist secret
    else:
        atomic_write_json(Path(args.out), {"items": items})
        print(json.dumps({
            "manifest": args.out,
            "added": added,
            "total": len(items),
            "skipped_duplicate": skipped_duplicate,
            "errors": errors,
        }, ensure_ascii=False))  # pragma: allowlist secret
    return 1 if len(errors) == len(feeds) else 0


def cmd_send_kindle(args: argparse.Namespace) -> int:
    epub_paths = [Path(p) for p in args.epubs]
    try:
        cfg = _resolve_kindle_config(args)
        result = send_epubs_to_kindle(epub_paths, **cfg)
    except (ValueError, RuntimeError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        print(json.dumps({"status": "error", "error": str(exc)}, ensure_ascii=False))  # pragma: allowlist secret
        return 1

    for warning in result.get("warnings", []):
        print(f"Warning: {warning}", file=sys.stderr)
    print(json.dumps(result, ensure_ascii=False))  # pragma: allowlist secret
    return 0


def _add_feed_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--limit",
        type=_positive_int,
        default=DEFAULT_RSS_LIMIT,
        help=f"Newest entries to consider per feed (default: {DEFAULT_RSS_LIMIT})",
    )
    parser.add_argument(
        "--since-hours",
        type=_positive_float,
        default=None,
        help="Ignore feed entries published more than this many hours ago (undated entries are kept)",
    )
    parser.add_argument(
        "--no-fetch-full",
        action="store_true",
        help="Use the feed's own text even when it is only an excerpt, instead of fetching the article",
    )


def _add_kindle_args(
    parser: argparse.ArgumentParser,
    *,
    include_send_flag: bool,
    allow_timeout_alias: bool = False,  # pragma: allowlist secret
) -> None:
    if include_send_flag:
        parser.add_argument(
            "--send-kindle",
            action="store_true",
            help="Email the generated .epub file(s) to --kindle-email (or KINDLE_EMAIL) via SMTP",
        )
    parser.add_argument(
        "--kindle-email",
        default="",
        help="Destination Send-to-Kindle email (or set KINDLE_EMAIL env var)",
    )
    parser.add_argument(
        "--from-email",
        default="",
        help="Approved sender From: address (or set SMTP_FROM; defaults to SMTP_USER)",
    )
    parser.add_argument(
        "--smtp-host",
        default="",
        help="SMTP server hostname (or set SMTP_HOST, e.g. smtp.gmail.com)",
    )
    parser.add_argument(
        "--smtp-port",
        type=int,
        default=None,
        help="SMTP server port (or set SMTP_PORT; defaults to 587 for STARTTLS or 465 with --smtp-ssl)",
    )
    parser.add_argument(
        "--smtp-ssl",
        action="store_true",
        help="Use implicit TLS (SMTP_SSL, typically port 465) instead of STARTTLS (or set SMTP_SSL=1)",
    )
    parser.add_argument(
        "--smtp-user",
        default="",
        help="SMTP login username (or set SMTP_USER env var)",
    )
    parser.add_argument(
        "--smtp-password",
        default="",
        help="SMTP login password / App Password (prefer SMTP_PASSWORD env var; never hardcode in files)",
    )
    parser.add_argument(
        "--subject",
        default="",
        help="Optional email subject line",
    )
    parser.add_argument(
        "--body",
        default="",
        help="Optional plain-text email body",
    )
    if allow_timeout_alias:
        parser.add_argument(
            "--smtp-timeout",
            "--timeout",
            dest="smtp_timeout",
            type=int,
            default=DEFAULT_SMTP_TIMEOUT,
            help=f"SMTP connection timeout in seconds (default: {DEFAULT_SMTP_TIMEOUT})",
        )
    else:
        parser.add_argument(
            "--smtp-timeout",
            dest="smtp_timeout",
            type=int,
            default=DEFAULT_SMTP_TIMEOUT,
            help=f"SMTP connection timeout in seconds (default: {DEFAULT_SMTP_TIMEOUT})",
        )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate attachments and print what would be emailed without connecting to SMTP",
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="to_epub.py",
        description="Convert web articles, HTML, Markdown, or text into clean e-ink EPUB 3 files and optionally deliver them to Kindle.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_conv = sub.add_parser(
        "convert",
        help="Directly convert URLs or local files (.html/.htm/.md/.txt/.epub) into EPUB 3 files",
    )
    p_conv.add_argument(
        "inputs",
        nargs="*",
        metavar="URL_OR_FILE",
        help="One or more web URLs or local file paths (.html, .htm, .md, .txt, .epub)",
    )
    p_conv.add_argument(
        "--manifest",
        default="",
        help="Optional JSON manifest file (or '-' for stdin) of url/content items to convert",
    )
    p_conv.add_argument(
        "--out",
        "--out-dir",
        dest="out_dir",
        default=str(DEFAULT_OUT_DIR),
        help="Output directory for generated EPUB files (default: ./out)",
    )
    p_conv.add_argument(
        "--newspaper",
        action="store_true",
        help="Bundle all converted articles into a single newspaper-style Daily Edition EPUB",
    )
    p_conv.add_argument(
        "--no-cover",
        action="store_true",
        help="Omit the generated monochrome e-ink cover page",
    )
    p_conv.add_argument(
        "--title",
        default="",
        help="Override document title (single input) or Daily Edition masthead (--newspaper)",
    )
    p_conv.add_argument("--author", default="", help="Override document author")
    p_conv.add_argument("--source", default="", help="Override source/publication name")
    p_conv.add_argument("--date", default="", help="Override publication or edition date (e.g. YYYY-MM-DD)")
    p_conv.add_argument("--language", default="en", help="EPUB language tag (default: en)")
    p_conv.add_argument(
        "--min-words",
        type=int,
        default=0,
        help="Minimum word count for URL articles (default: 0, disabled)",
    )
    p_conv.add_argument("--timeout", type=int, default=25, help="HTTP timeout in seconds (default: 25)")
    p_conv.add_argument(
        "--overwrite",
        action="store_true",
        help="Overwrite existing EPUB with the same filename instead of adding a numeric suffix",
    )
    p_conv.add_argument(
        "--rss",
        action="append",
        default=[],
        metavar="FEED",
        help="RSS/Atom feed URL (or local file) to include; repeat for several feeds",
    )
    _add_feed_args(p_conv)
    _add_kindle_args(p_conv, include_send_flag=True)
    p_conv.set_defaults(func=cmd_convert)

    p_state = sub.add_parser("state", help="Print known IDs and URLs from the state JSON file")
    p_state.add_argument(
        "--state-file",
        "--sent-file",
        dest="state_file",
        default=str(DEFAULT_STATE_FILE),
        help="Path to state JSON file (default: ./sent.json)",
    )
    p_state.set_defaults(func=cmd_state)

    p_prep = sub.add_parser("prepare", help="Deduplicate and prepare EPUBs from a JSON manifest")
    p_prep.add_argument("--manifest", default="", help="Path to manifest JSON (or '-' for stdin)")
    p_prep.add_argument(
        "--out-dir",
        default=str(DEFAULT_OUT_DIR),
        help="Output directory for EPUBs (default: ./out)",
    )
    p_prep.add_argument(
        "--state-file",
        "--sent-file",
        dest="state_file",
        default=str(DEFAULT_STATE_FILE),
        help="Path to state JSON file (default: ./sent.json)",
    )
    p_prep.add_argument(
        "--newspaper",
        action="store_true",
        help="Bundle deduplicated articles into a single newspaper-style Daily Edition EPUB",
    )
    p_prep.add_argument(
        "--title",
        default="",
        help="Daily Edition masthead when using --newspaper (default: The Daily Edition)",
    )
    p_prep.add_argument(
        "--date",
        default="",
        help="Daily Edition date YYYY-MM-DD when using --newspaper (default: today)",
    )
    p_prep.add_argument(
        "--no-cover",
        action="store_true",
        help="Omit the generated monochrome e-ink cover page",
    )
    p_prep.add_argument("--language", default="en", help="EPUB language tag (default: en)")
    p_prep.add_argument("--min-words", type=int, default=250, help="Minimum words for url articles (default: 250)")
    p_prep.add_argument("--timeout", type=int, default=25, help="HTTP timeout in seconds (default: 25)")
    p_prep.add_argument(
        "--rss",
        action="append",
        default=[],
        metavar="FEED",
        help="RSS/Atom feed URL (or local file) to include; repeat for several feeds",
    )
    _add_feed_args(p_prep)
    _add_kindle_args(p_prep, include_send_flag=True)
    p_prep.set_defaults(func=cmd_prepare)

    p_rec = sub.add_parser("record", help="Record delivered items in the state JSON file (idempotent)")
    p_rec.add_argument(
        "--prepared",
        default=str(DEFAULT_PREPARED_FILE),
        help="Path to prepared.json (default: ./out/prepared.json)",
    )
    p_rec.add_argument("--items-json", default=None, help="Alternative JSON file (or '-' for stdin)")
    p_rec.add_argument(
        "--state-file",
        "--sent-file",
        dest="state_file",
        default=str(DEFAULT_STATE_FILE),
        help="Path to state JSON file (default: ./sent.json)",
    )
    p_rec.add_argument("--to", default="", help="Optional destination label (e.g. repo or device name)")
    p_rec.add_argument(
        "--tz",
        default=None,
        help="Optional IANA timezone name for timestamps (e.g. UTC, America/New_York); defaults to local system timezone",
    )
    p_rec.set_defaults(func=cmd_record)

    p_rss = sub.add_parser("fetch-rss", help="Write new RSS/Atom entries to a manifest JSON file")
    p_rss.add_argument("feeds", nargs="+", metavar="FEED", help="RSS/Atom feed URLs (or local files)")
    p_rss.add_argument(
        "--out",
        default="manifest.json",
        help="Manifest file to write, or '-' for stdout (default: ./manifest.json)",
    )
    p_rss.add_argument(
        "--append",
        action="store_true",
        help="Add to an existing manifest instead of replacing it",
    )
    p_rss.add_argument(
        "--state-file",
        "--sent-file",
        dest="state_file",
        default=str(DEFAULT_STATE_FILE),
        help="Path to state JSON file used to skip delivered entries (default: ./sent.json)",
    )
    p_rss.add_argument("--timeout", type=int, default=25, help="HTTP timeout in seconds (default: 25)")
    _add_feed_args(p_rss)
    p_rss.set_defaults(func=cmd_fetch_rss)

    p_send = sub.add_parser(
        "send-kindle",
        help="Email one or more .epub files to a Send-to-Kindle address via SMTP",
    )
    p_send.add_argument(
        "epubs",
        nargs="+",
        metavar="EPUB_FILE",
        help="One or more .epub files to attach and email to Kindle",
    )
    _add_kindle_args(p_send, include_send_flag=False, allow_timeout_alias=True)  # pragma: allowlist secret
    p_send.set_defaults(func=cmd_send_kindle)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
