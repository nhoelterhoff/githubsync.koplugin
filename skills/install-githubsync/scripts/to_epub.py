#!/usr/bin/env python3
"""
to_epub.py — Convert web articles, HTML, Markdown, or text into clean e-ink EPUB 3 files.

Subcommands:
  convert  Directly convert one or more URLs or local files (.html/.htm/.md/.txt/.epub)
           into clean EPUB 3 files in --out.
  state    Inspect state JSON (default: ./sent.json) and print known IDs/URLs.
  prepare  Deduplicate a manifest of candidate items (url, content, epub), fetch/extract
           articles, convert to clean e-ink EPUB 3 files, or pass through existing EPUBs.
  record   Atomically append newly delivered items to the state JSON file (idempotent).
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import shutil
import sys
import tempfile
import uuid
import zipfile
from datetime import datetime, timezone, tzinfo
from pathlib import Path
from typing import Any
from urllib.parse import parse_qsl, urlencode, urljoin, urlsplit, urlunsplit
from xml.etree import ElementTree as ET
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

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
  font-family: Georgia, "Palatino Linotype", Palatino, "Book Antiqua", serif;
  line-height: 1.55;
  margin: 0;
  padding: 0;
  color: #111;
}
h1, h2, h3, h4, h5, h6 {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  line-height: 1.25;
  margin-top: 1.35em;
  margin-bottom: 0.45em;
  page-break-after: avoid;
}
h1 {
  font-size: 1.55em;
  margin-top: 0;
  margin-bottom: 0.35em;
}
h2 { font-size: 1.25em; }
h3 { font-size: 1.1em; }
.meta {
  font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
  font-size: 0.85em;
  color: #444;
  margin: 0 0 1.25em 0;
  padding-bottom: 0.75em;
  border-bottom: 1px solid #bbb;
}
.meta a {
  color: #333;
  word-break: break-all;
}
p {
  margin: 0 0 0.85em 0;
  text-align: left;
}
blockquote {
  margin: 1em 0;
  padding: 0.25em 0 0.25em 1em;
  border-left: 3px solid #777;
  font-style: italic;
}
pre, code {
  font-family: "SFMono-Regular", Consolas, "Liberation Mono", Menlo, monospace;
  font-size: 0.88em;
}
pre {
  white-space: pre-wrap;
  word-wrap: break-word;
  padding: 0.65em 0.8em;
  border: 1px solid #ccc;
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
  border-top: 1px solid #bbb;
  margin: 1.5em 0;
}
table {
  border-collapse: collapse;
  width: 100%;
  margin: 1em 0;
  font-size: 0.9em;
}
th, td {
  border: 1px solid #999;
  padding: 0.35em 0.5em;
  text-align: left;
}
th {
  font-weight: bold;
}
a {
  color: #111;
  text-decoration: underline;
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
# EPUB 3.0 builder & validator
# ---------------------------------------------------------------------------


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
) -> None:
    """Create a clean, valid, e-ink-friendly EPUB 3.0 file."""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    book_id = identifier or f"urn:uuid:{uuid.uuid4()}"
    creator = author or source or "Saved Reading"
    modified_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    meta_parts: list[str] = []
    if author:
        meta_parts.append(_escape_text(author))
    if source and source.lower() != author.lower():
        meta_parts.append(_escape_text(source))
    if date:
        meta_parts.append(_escape_text(date))
    meta_line = " · ".join(meta_parts)
    link_line = (
        f'<br/><a href="{_escape_attr(url)}">{_escape_text(url)}</a>'
        if url and url.lower().startswith(("http://", "https://"))
        else ""
    )
    meta_block = f'<p class="meta">{meta_line}{link_line}</p>' if (meta_line or link_line) else ""

    content_xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        f"  <title>{_escape_text(title)}</title>\n"
        '  <link rel="stylesheet" type="text/css" href="style.css"/>\n'
        "</head>\n"
        "<body>\n"
        f"  <h1>{_escape_text(title)}</h1>\n"
        f"  {meta_block}\n"
        f"  {body_xhtml}\n"
        "</body>\n"
        "</html>\n"
    )

    try:
        ET.fromstring(content_xhtml.encode("utf-8"))
    except ET.ParseError as exc:
        raise ValueError(f"Generated XHTML is not well-formed XML: {exc}") from exc

    nav_xhtml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<!DOCTYPE html>\n'
        f'<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="{_escape_attr(language)}">\n'
        "<head>\n"
        "  <title>Contents</title>\n"
        "</head>\n"
        "<body>\n"
        '  <nav epub:type="toc" id="toc">\n'
        "    <h1>Contents</h1>\n"
        "    <ol>\n"
        f'      <li><a href="content.xhtml">{_escape_text(title)}</a></li>\n'
        "    </ol>\n"
        "  </nav>\n"
        "</body>\n"
        "</html>\n"
    )

    content_opf = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">\n'
        '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        f'    <dc:identifier id="bookid">{_escape_text(book_id)}</dc:identifier>\n'
        f'    <dc:title>{_escape_text(title)}</dc:title>\n'
        f'    <dc:language>{_escape_text(language)}</dc:language>\n'
        f'    <dc:creator>{_escape_text(creator)}</dc:creator>\n'
        f'    <meta property="dcterms:modified">{modified_utc}</meta>\n'
        "  </metadata>\n"
        "  <manifest>\n"
        '    <item id="content" href="content.xhtml" media-type="application/xhtml+xml"/>\n'
        '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\n'
        '    <item id="css" href="style.css" media-type="text/css"/>\n'
        "  </manifest>\n"
        "  <spine>\n"
        '    <itemref idref="content"/>\n'
        "  </spine>\n"
        "</package>\n"
    )

    container_xml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
        "  <rootfiles>\n"
        '    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>\n'
        "  </rootfiles>\n"
        "</container>\n"
    )

    with zipfile.ZipFile(output_path, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container_xml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", content_opf.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/nav.xhtml", nav_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/style.css", EPUB_CSS.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.xhtml", content_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)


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
# Subcommand handlers
# ---------------------------------------------------------------------------


def cmd_convert(args: argparse.Namespace) -> int:
    _ensure_dependencies(require_requests=False)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    converted: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = []
    used_paths: set[Path] = set()
    single_input = len(args.inputs) == 1

    for raw in args.inputs:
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
                date = args.date or article["date"]
                source = args.source or article["source"]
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
                date = args.date or article["date"]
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
                date = args.date or fm.get("date", "")
                source = args.source or fm.get("source", "")
                kind = "markdown"

            elif ext in TEXT_EXTENSIONS:
                body_xhtml, word_count = plain_text_to_xhtml(raw_text)
                if not body_xhtml.strip():
                    errors.append({"input": raw, "error": "Empty text content"})
                    continue
                title = (args.title if (single_input and args.title) else "") or src_path.stem
                author = args.author or ""
                date = args.date or ""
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

            epub_path = unique_epub_path(out_dir, title, used_paths, overwrite=args.overwrite)
            build_epub(
                epub_path,
                title,
                body_xhtml,
                author=author,
                source=source,
                date=date,
                language=args.language,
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

    print(json.dumps({"converted": converted, "errors": errors}, ensure_ascii=False))
    return 0 if not errors else 1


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
        "count": len(items),
    }
    print(json.dumps(result, ensure_ascii=False))
    return 0


def _build_record_metadata(item: dict[str, Any], resolved_title: str) -> dict[str, Any]:
    meta: dict[str, Any] = {"title": resolved_title}
    for key in ("url", "bookmark_id", "email_message_id", "attachment_id"):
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

    if args.manifest == "-":
        manifest = json.load(sys.stdin)
    else:
        with Path(args.manifest).open("r", encoding="utf-8") as fh:
            manifest = json.load(fh)

    if isinstance(manifest, dict) and isinstance(manifest.get("items"), list):
        candidates = manifest["items"]
    elif isinstance(manifest, list):
        candidates = manifest
    else:
        raise ValueError('Manifest must be {"items": [...]} or a JSON list')

    ready: list[dict[str, Any]] = []
    skipped_duplicate: list[dict[str, Any]] = []
    skipped_unreadable: list[dict[str, Any]] = []
    errors: list[dict[str, Any]] = []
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
            if kind == "url":
                url = str(item.get("url") or "").strip()
                if not url:
                    errors.append({"index": idx, "kind": kind, "error": "Missing required field 'url'"})
                    continue

                article, fetch_err = fetch_url_article(url, timeout=args.timeout)
                if fetch_err or article is None:
                    skipped_unreadable.append({
                        "url": url,
                        "title": item.get("title") or "",
                        "reason": fetch_err or "Failed to extract article",
                    })
                    continue

                word_count = article["word_count"]
                plain = article["plain_text"]
                if word_count < args.min_words:
                    paywall_hit = any(p.search(plain) for p in PAYWALL_PATTERNS)
                    reason = (
                        f"Likely login wall/bot block ({word_count} words < {args.min_words} minimum)"
                        if paywall_hit
                        else f"Too short for long-form ({word_count} words < {args.min_words} minimum)"
                    )
                    skipped_unreadable.append({
                        "url": url,
                        "title": item.get("title") or article["title"],
                        "reason": reason,
                    })
                    continue

                title = str(item.get("title") or article["title"]).strip()
                author = str(item.get("author") or article["author"]).strip()
                date = str(item.get("date") or article["date"]).strip()
                source = str(item.get("source") or article["source"]).strip()
                epub_path = unique_epub_path(out_dir, title, used_paths)
                ident = (
                    f"bookmark-{item['bookmark_id']}"
                    if item.get("bookmark_id")
                    else normalize_url(url)
                )
                build_epub(
                    epub_path,
                    title,
                    article["body_xhtml"],
                    author=author,
                    source=source,
                    date=date,
                    url=url,
                    identifier=ident,
                    language=args.language,
                )
                meta = _build_record_metadata(item, title)
                index.add(meta)
                ready.append({
                    "epub_path": str(epub_path),
                    "title": title,
                    "kind": "url",
                    "word_count": word_count,
                    "metadata": meta,
                })

            elif kind == "content":
                title = str(item.get("title") or "").strip()
                if not title:
                    errors.append({"index": idx, "kind": kind, "error": "Missing required field 'title'"})
                    continue
                if item.get("body_file"):
                    body_raw = Path(item["body_file"]).read_text(encoding="utf-8")
                elif item.get("body") is not None:
                    body_raw = str(item["body"])
                else:
                    errors.append({"index": idx, "kind": kind, "title": title, "error": "Missing 'body' or 'body_file'"})
                    continue

                fmt = str(item.get("format") or "html").strip().lower()
                if fmt == "html":
                    body_xhtml, word_count = sanitize_html_fragment(body_raw, base_url=item.get("url"))
                elif fmt in {"markdown", "md"}:
                    body_xhtml, word_count = markdown_to_xhtml(body_raw)
                elif fmt in {"text", "txt", "plain"}:
                    body_xhtml, word_count = plain_text_to_xhtml(body_raw)
                else:
                    errors.append({"index": idx, "kind": kind, "title": title, "error": f"Unsupported format: {fmt!r}"})
                    continue

                if not body_xhtml.strip():
                    skipped_unreadable.append({
                        "url": item.get("url") or "",
                        "title": title,
                        "reason": "Empty body after conversion",
                    })
                    continue

                epub_path = unique_epub_path(out_dir, title, used_paths)
                ident = (
                    f"bookmark-{item['bookmark_id']}"
                    if item.get("bookmark_id")
                    else (normalize_url(item.get("url")) or f"urn:uuid:{uuid.uuid4()}")
                )
                build_epub(
                    epub_path,
                    title,
                    body_xhtml,
                    author=str(item.get("author") or "").strip(),
                    source=str(item.get("source") or "").strip(),
                    date=str(item.get("date") or "").strip(),
                    url=str(item.get("url") or "").strip(),
                    identifier=ident,
                    language=args.language,
                )
                meta = _build_record_metadata(item, title)
                index.add(meta)
                ready.append({
                    "epub_path": str(epub_path),
                    "title": title,
                    "kind": "content",
                    "word_count": word_count,
                    "metadata": meta,
                })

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
                ready.append({
                    "epub_path": str(dest_path),
                    "title": title,
                    "kind": "epub",
                    "word_count": None,
                    "metadata": meta,
                })

        except Exception as exc:
            errors.append({
                "index": idx,
                "kind": kind,
                "title": item.get("title") or "",
                "url": item.get("url") or "",
                "error": f"{exc.__class__.__name__}: {exc}",
            })

    prepared_path = out_dir / "prepared.json"
    atomic_write_json(prepared_path, {"items": ready})

    summary = {
        "ready": ready,
        "skipped_duplicate": skipped_duplicate,
        "skipped_unreadable": skipped_unreadable,
        "errors": errors,
        "prepared_file": str(prepared_path),
    }
    print(json.dumps(summary, ensure_ascii=False))
    return 0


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
        for key in ("url", "bookmark_id", "email_message_id", "attachment_id"):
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


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="to_epub.py",
        description="Convert web articles, HTML, Markdown, or text into clean e-ink EPUB 3 files.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_conv = sub.add_parser(
        "convert",
        help="Directly convert URLs or local files (.html/.htm/.md/.txt/.epub) into EPUB 3 files",
    )
    p_conv.add_argument(
        "inputs",
        nargs="+",
        metavar="URL_OR_FILE",
        help="One or more web URLs or local file paths (.html, .htm, .md, .txt, .epub)",
    )
    p_conv.add_argument(
        "--out",
        "--out-dir",
        dest="out_dir",
        default=str(DEFAULT_OUT_DIR),
        help="Output directory for generated EPUB files (default: ./out)",
    )
    p_conv.add_argument("--title", default="", help="Override document title (applies to single input)")
    p_conv.add_argument("--author", default="", help="Override document author")
    p_conv.add_argument("--source", default="", help="Override source/publication name")
    p_conv.add_argument("--date", default="", help="Override publication date (e.g. YYYY-MM-DD)")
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
    p_prep.add_argument("--manifest", required=True, help="Path to manifest JSON (or '-' for stdin)")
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
    p_prep.add_argument("--language", default="en", help="EPUB language tag (default: en)")
    p_prep.add_argument("--min-words", type=int, default=250, help="Minimum words for url articles (default: 250)")
    p_prep.add_argument("--timeout", type=int, default=25, help="HTTP timeout in seconds (default: 25)")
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

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
