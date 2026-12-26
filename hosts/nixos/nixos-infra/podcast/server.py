"""Read-later podcast: intake API, job queue, TTS worker and RSS feed.

One process, two threads:

- intake (stdlib ThreadingHTTPServer): POST /enqueue takes {"url": …} or
  {"text": …, "title": …} with a bearer token, stores a job and answers
  202 at once. Untitled text that is really a link is queued as the link;
  other untitled text is titled from its opening (speech.from_text).
  GET /healthz for Gatus.
- worker: one job at a time. Fetch → speech.extract_html / from_text →
  one Kokoro request per piece → ffmpeg concat → MP3 → feed.xml. A failed
  job keeps its reason in the jobs table and never reaches the feed.

State is one SQLite file (the jobs table is both queue and episode list)
plus public/, which holds feed.xml and the MP3s. public/ is the only part
of the state dir the ts-podcast sidecar serves through Funnel.

Settings come from the environment (podcast.nix); PODCAST_INTAKE_TOKEN and
PODCAST_FEED_TOKEN come from sops.
"""

from __future__ import annotations

import hmac
import ipaddress
import json
import os
import re
import shutil
import socket
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
import uuid
import wave
import xml.etree.ElementTree as ET
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import UTC, datetime
from email.utils import format_datetime
from html import unescape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import speech

STATE = Path(os.environ.get("PODCAST_STATE_DIR", "/var/lib/podcast"))
PUBLIC = STATE / "public"
DB = STATE / "podcast.db"
BIND = os.environ.get("PODCAST_BIND", "0.0.0.0")
PORT = int(os.environ.get("PODCAST_PORT", "8095"))
KOKORO = os.environ.get("KOKORO_URL", "http://127.0.0.1:8880").rstrip("/")
VOICE = os.environ.get("PODCAST_VOICE", "af_heart")
PUBLIC_BASE = os.environ["PODCAST_PUBLIC_BASE"].rstrip("/")
RETENTION_DAYS = int(os.environ.get("PODCAST_RETENTION_DAYS", "30"))
FEED_TITLE = os.environ.get("PODCAST_FEED_TITLE", "Read Later")
INTAKE_TOKEN = os.environ["PODCAST_INTAKE_TOKEN"]
FEED_TOKEN = os.environ["PODCAST_FEED_TOKEN"]
# Feed artwork (a PNG in the Nix store), copied into public/ at startup
# because ts-podcast only sees public/.
COVER = os.environ.get("PODCAST_COVER", "")
# Where a failed job is reported: ntfy's JSON publish endpoint (base URL)
# and a topic. Either one empty turns the alert off.
NTFY_URL = os.environ.get("PODCAST_NTFY_URL", "").rstrip("/")
NTFY_TOPIC = os.environ.get("PODCAST_NTFY_TOPIC", "")

MAX_BODY = 2_000_000  # bytes of JSON one intake request may carry
MAX_PAGE = 10_000_000  # bytes of HTML one fetch may read
# Longest article synthesized: about 3 hours of audio, ~600 MB of WAV in
# tmp/ while it runs. A 2 MB paste could otherwise mean a day of audio.
MAX_WORDS = 30_000
SAMPLE_RATE = 24_000  # Kokoro's output; silence is written to match
# Prose reads at 0.38-0.52 s a word (the four other episodes in the journal on
# 2026-12-24). X's app data, read as an article on 2026-12-18, ran 2.0 s a
# word: Kokoro spelled out identifiers and long numbers for 8 minutes.
MAX_SECONDS_PER_WORD = 1.0
USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
    "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"
)
ITUNES = "http://www.itunes.com/dtds/podcast-1.0.dtd"
ATOM = "http://www.w3.org/2005/Atom"
# Characters XML 1.0 forbids; ElementTree writes them anyway, and one in a
# pasted title would make Overcast reject the whole feed.
XML_INVALID = re.compile("[^\t\n\r\x20-\ud7ff\ue000-\ufffd\U00010000-\U0010ffff]")

WAKE = threading.Event()


def log(msg: str) -> None:
    print(msg, flush=True)


def feed_base() -> str:
    """Public URL prefix of feed.xml and the MP3s (the token is the only lock)."""
    return f"{PUBLIC_BASE}/p/{FEED_TOKEN}"


# ── State ───────────────────────────────────────────────────────────────


@contextmanager
def db() -> Iterator[sqlite3.Connection]:
    conn = sqlite3.connect(DB, timeout=30, isolation_level=None)  # autocommit
    conn.row_factory = sqlite3.Row
    try:
        yield conn
    finally:
        conn.close()


def init_db() -> None:
    with db() as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS jobs (
                id TEXT PRIMARY KEY,       -- also the episode guid and MP3 name
                created REAL NOT NULL,
                url TEXT,                  -- set for URL jobs
                text TEXT,                 -- set for pasted-text jobs
                title TEXT,                -- as sent; extraction may supply one
                status TEXT NOT NULL,      -- queued | working | done | failed
                reason TEXT,               -- why it failed
                ep_title TEXT,
                ep_summary TEXT,           -- the spoken intro line
                published REAL,
                bytes INTEGER,
                duration REAL
            )"""
        )
        # A job cut off by a restart is simply run again.
        conn.execute("UPDATE jobs SET status = 'queued' WHERE status = 'working'")


def enqueue(url: str, text: str, title: str) -> str:
    job_id = uuid.uuid4().hex
    with db() as conn:
        conn.execute(
            "INSERT INTO jobs (id, created, url, text, title, status) "
            "VALUES (?, ?, ?, ?, ?, 'queued')",
            (job_id, time.time(), url or None, text or None, title or None),
        )
    WAKE.set()
    return job_id


def claim() -> sqlite3.Row | None:
    with db() as conn:
        row = conn.execute(
            "SELECT * FROM jobs WHERE status = 'queued' ORDER BY created LIMIT 1"
        ).fetchone()
        if row is not None:
            conn.execute("UPDATE jobs SET status = 'working' WHERE id = ?", (row["id"],))
        return row


# ── Intake ──────────────────────────────────────────────────────────────


def authorized(header: str) -> bool:
    # SECURITY: a request here becomes an outbound fetch and an episode in
    # an internet-reachable feed, so it needs a credential even though only
    # the tailnet can reach this port. Constant-time compare; the token is
    # never logged (log lines carry the job id and URL only).
    scheme, _, token = header.partition(" ")
    return scheme.lower() == "bearer" and hmac.compare_digest(
        token.strip().encode(), INTAKE_TOKEN.encode()
    )


class Intake(BaseHTTPRequestHandler):
    server_version = "read-later-podcast"

    def reply(self, code: int, body: dict[str, Any]) -> None:
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path != "/healthz":
            self.reply(404, {"error": "not found"})
            return
        with db() as conn:
            rows = conn.execute("SELECT status, count(*) FROM jobs GROUP BY status")
            counts = {status: n for status, n in rows}
        kokoro = kokoro_ready(timeout=3)
        self.reply(200, {"ok": kokoro, "kokoro": kokoro, "jobs": counts})

    def do_POST(self) -> None:
        if self.path != "/enqueue":
            self.reply(404, {"error": "not found"})
            return
        if not authorized(self.headers.get("Authorization", "")):
            self.reply(401, {"error": "missing or wrong bearer token"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        if not 0 < length <= MAX_BODY:
            self.reply(413 if length else 400, {"error": "body must be 1 byte to 2 MB of JSON"})
            return
        try:
            body = json.loads(self.rfile.read(length))
            url = str(body.get("url") or "").strip()
            text = str(body.get("text") or "").strip()
            title = str(body.get("title") or "").strip()
        except (ValueError, AttributeError):
            self.reply(400, {"error": "body must be a JSON object"})
            return
        # The Share Sheet Shortcut sends everything as untitled text; a link
        # (alone, or with a headline as news apps share it) is fetched as the
        # URL. Titled text (Hermes, the mini's watcher) is read as sent.
        if not url and not title and (link := speech.link_capture(text)):
            url, text = link, ""
        if url and urllib.parse.urlsplit(url).scheme not in ("http", "https"):
            self.reply(400, {"error": "url must be http or https"})
            return
        if not url and not text:
            self.reply(400, {"error": "send {url} or {text, title}"})
            return
        job_id = enqueue(url, text, title)
        if url:
            log(f"queued id={job_id} url={url}")
        else:
            log(f"queued id={job_id} text_chars={len(text)} title={title!r}")
        self.reply(202, {"id": job_id, "status": "queued"})

    def log_message(self, format: str, *args: Any) -> None:
        pass  # one line per job from log() is enough; requests carry tokens in headers only


# ── Fetch ───────────────────────────────────────────────────────────────


def check_public(url: str) -> None:
    # SECURITY: whatever is fetched is read aloud into a feed that is
    # reachable from the internet. A URL that points into the homelab (LAN,
    # tailnet, loopback, link-local) would publish a private page, so only
    # globally routable addresses are fetched, re-checked on every redirect.
    # Residual: DNS rebinding between this lookup and the connect.
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise speech.ExtractionError("only http and https URLs can be fetched")
    port = parts.port or (443 if parts.scheme == "https" else 80)
    try:
        infos = socket.getaddrinfo(parts.hostname, port, proto=socket.IPPROTO_TCP)
    except OSError as e:
        raise speech.ExtractionError(f"cannot resolve {parts.hostname}: {e}") from e
    for info in infos:
        addr = ipaddress.ip_address(str(info[4][0]).split("%")[0])
        if not addr.is_global:
            raise speech.ExtractionError(f"{parts.hostname} is not a public address")


class CheckedRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[no-untyped-def]
        check_public(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class HTTPStatus(speech.ExtractionError):
    """The site answered with an error status; `code` lets read_url tell a
    paywall (401/402/403) or a missing snapshot (404) from other failures."""

    def __init__(self, code: int, reason: str) -> None:
        super().__init__(f"the site answered {code} {reason}")
        self.code = code


# archive.today (every mirror) never answers a TLS 1.3 ClientHello from
# nixos-infra or the t3-code VM, so a request hangs until its timeout; TLS
# 1.2 gets an answer at once (probed 2026-11-13). Its newest snapshot of a
# URL is a redirect from /newest/<url>, and a URL it never saved is a 404.
# Its first byte can take over 30 s (33 s for a 3.7 MB NYT snapshot, 9 s
# on the retry), hence the longer timeout.
ARCHIVE = "https://archive.ph"
ARCHIVE_TIMEOUT = 90
TLS12 = ssl.create_default_context()
TLS12.maximum_version = ssl.TLSVersion.TLSv1_2
PAYWALL_STATUSES = {401, 402, 403}
ARCHIVE_CAPTCHA = "complete the security check to access"


HTML = ("text/html", "application/xhtml+xml")


def fetch(
    url: str,
    context: ssl.SSLContext | None = None,
    timeout: float = 30,
    types: tuple[str, ...] = HTML,
) -> str:
    check_public(url)
    opener = urllib.request.build_opener(
        CheckedRedirect, urllib.request.HTTPSHandler(context=context)
    )
    request = urllib.request.Request(
        url, headers={"User-Agent": USER_AGENT, "Accept": ",".join(types)}
    )
    try:
        with opener.open(request, timeout=timeout) as resp:
            ctype = resp.headers.get_content_type()
            if ctype not in types:
                raise speech.ExtractionError(f"not a web page ({ctype})")
            data = resp.read(MAX_PAGE + 1)
            charset = resp.headers.get_content_charset() or "utf-8"
    except urllib.error.HTTPError as e:
        raise HTTPStatus(e.code, e.reason) from e
    if len(data) > MAX_PAGE:
        raise speech.ExtractionError("page is larger than 10 MB")
    return data.decode(charset, errors="replace")


# Apple News's share link (https://apple.news/<id>) is a stub page whose
# script sends a browser on to the publisher's own URL; without a
# browser, read the URL out of that script. A News+ story has no
# publisher URL to send it to.
_APPLE_NEWS_RE = re.compile(r'redirectToUrlAfterTimeout\(\s*"(https?://[^"]+)"')


# An X post is a pointer; the article it links to is what was meant (the
# Unofficial Daring Fireball feed posts a title and the article's link).
# x.com sends a fetcher a "JavaScript is not available" page or, as on
# 2026-12-18, its app data, which passed as a 243-word article. X's own
# oEmbed endpoint (no account, no key) gives the post's text with its
# t.co links, and t.co answers a browser with a page naming the target.
X_HOSTS = {f"{sub}{name}.com" for sub in ("", "www.", "mobile.") for name in ("x", "twitter")}
OEMBED = "https://publish.x.com/oembed"
_X_POST_RE = re.compile(r"^/(\w{1,15})/status/(\d+)")
_TCO_RE = re.compile(r'href="(https://t\.co/\w+)"')
_TCO_TARGET_RE = re.compile(r'http-equiv="refresh" content="0;\s*URL=([^"]+)"', re.I)


def x_post_link(url: str) -> str | None:
    """For an X post, the first page it links to that isn't X (a photo or a
    quoted post is); None for any other URL."""
    parts = urllib.parse.urlsplit(url)
    match = _X_POST_RE.match(parts.path)
    if parts.hostname not in X_HOSTS or not match:
        return None
    post = f"https://twitter.com/{match[1]}/status/{match[2]}"
    query = urllib.parse.urlencode({"url": post, "omit_script": "1"})
    embed = json.loads(fetch(f"{OEMBED}?{query}", types=("application/json",)))
    text = str(embed.get("html", "")).split("</p>")[0]  # the post; its date link follows
    for link in _TCO_RE.findall(text):
        if target := _TCO_TARGET_RE.search(fetch(link)):
            target_url = unescape(target[1])
            if urllib.parse.urlsplit(target_url).hostname not in X_HOSTS:
                return target_url
    raise speech.ExtractionError("X post links to no article")


def publisher_url(url: str) -> str:
    """`url`, or the article an X post or an apple.news link points to."""
    if (link := x_post_link(url)) is not None:
        return link
    if urllib.parse.urlsplit(url).hostname != "apple.news":
        return url
    if match := _APPLE_NEWS_RE.search(fetch(url)):
        return match.group(1)
    raise speech.ExtractionError("Apple News link has no publisher URL (an Apple News+ story?)")


def read_url(url: str) -> speech.Article:
    """The article at `url`. A paywalled page is read from archive.today's
    newest snapshot instead, and with no usable snapshot the job fails:
    reading the teaser aloud would publish an episode that stops mid-story.
    Paywalled means under MIN_WORDS, a 401/402/403, or speech.teaser().
    """
    url = publisher_url(url)
    direct: speech.Article | None = None
    try:
        html = fetch(url)
        direct = speech.extract_html(html, url)
        why = speech.teaser(html, direct)
        if why is None:
            return direct
    except speech.TooShort as e:
        direct, why = e.article, str(e)
    except HTTPStatus as e:
        if e.code not in PAYWALL_STATUSES:
            raise
        why = str(e)
    try:
        snapshot = fetch(f"{ARCHIVE}/newest/{url}", TLS12, ARCHIVE_TIMEOUT)
        # As of 2026-12-03 archive.today answers nixos-infra with a 200
        # reCAPTCHA page instead of the snapshot; say so rather than
        # "only N words of article text found", which blames the article.
        if ARCHIVE_CAPTCHA in snapshot:
            raise speech.ExtractionError("asked for a CAPTCHA")  # handler adds `why`
        # Not re-checked with speech.teaser: archive.today strips the JSON-LD
        # that carries wordCount, and NYT's count can run 2x high anyway.
        article = speech.extract_html(snapshot, url)
    except HTTPStatus as e:
        found = "has no snapshot" if e.code == 404 else f"answered {e.code}"
        raise speech.ExtractionError(f"{why}; archive.today {found}") from e
    except (speech.ExtractionError, OSError) as e:
        raise speech.ExtractionError(f"{why}; archive.today: {e}") from e
    # archive.ph's own page names itself as the site and drops the byline.
    if direct is not None:
        article.title, article.author, article.site = direct.title, direct.author, direct.site
    else:
        article.site = (urllib.parse.urlsplit(url).hostname or "").removeprefix("www.")
    log(f"archive.today snapshot for {url} ({why})")
    return article


# ── Synthesis ───────────────────────────────────────────────────────────


def kokoro_ready(timeout: float) -> bool:
    try:
        with urllib.request.urlopen(f"{KOKORO}/health", timeout=timeout) as resp:
            return resp.status == 200
    except OSError:
        return False


def tts(text: str) -> bytes:
    body = json.dumps(
        {
            "model": "kokoro",
            "input": text,
            "voice": VOICE,
            "response_format": "wav",
            "stream": False,  # a complete WAV with a correct header, for ffmpeg
        }
    ).encode()
    request = urllib.request.Request(
        f"{KOKORO}/v1/audio/speech", data=body, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=900) as resp:
        return resp.read()


def write_silence(path: Path, seconds: float) -> None:
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(b"\0\0" * int(SAMPLE_RATE * seconds))


def check_prose(seconds: float, words: int) -> None:
    """Refuse audio far longer than its words: that is code or page data
    spelled out, not an article read aloud. Called before publishing."""
    if seconds > MAX_SECONDS_PER_WORD * words:
        raise speech.ExtractionError(
            f"{seconds:.0f} s of audio for {words} words is not prose"
            " (page data or code read aloud?); not published"
        )


def synthesize(job_id: str, article: speech.Article) -> tuple[int, float]:
    """Write public/<job_id>.mp3; return (bytes, seconds)."""
    pieces = speech.to_pieces(article)
    with tempfile.TemporaryDirectory(dir=STATE / "tmp") as tmp_name:
        tmp = Path(tmp_name)
        silences: dict[float, Path] = {}
        listing: list[str] = []
        for i, (text, pause) in enumerate(pieces):
            wav = tmp / f"{i:05d}.wav"
            wav.write_bytes(tts(text))
            listing.append(f"file '{wav}'")
            if pause:
                if pause not in silences:
                    silences[pause] = tmp / f"silence-{pause}.wav"
                    write_silence(silences[pause], pause)
                listing.append(f"file '{silences[pause]}'")
        (tmp / "list.txt").write_text("\n".join(listing) + "\n")
        mp3 = tmp / "episode.mp3"
        tags = {
            "title": article.title,
            "artist": article.author or article.site or FEED_TITLE,
            "album": FEED_TITLE,
            "genre": "Podcast",
            "comment": article.url,
            "date": str(datetime.now(UTC).year),
        }
        subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"]
            + ["-f", "concat", "-safe", "0", "-i", str(tmp / "list.txt")]
            + ["-ac", "1", "-c:a", "libmp3lame", "-b:a", "64k", "-id3v2_version", "3"]
            + [arg for k, v in tags.items() if v for arg in ("-metadata", f"{k}={v}")]
            + [str(mp3)],
            check=True,
            capture_output=True,
            timeout=1800,
        )
        probe = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(mp3),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        duration = float(probe.stdout.strip())
        check_prose(duration, article.words)
        size = mp3.stat().st_size
        os.replace(mp3, PUBLIC / f"{job_id}.mp3")  # same filesystem: atomic
    return size, duration


# ── Feed ────────────────────────────────────────────────────────────────


def write_feed() -> None:
    """Rewrite public/feed.xml from the done jobs (RSS 2.0 + iTunes tags)."""
    ET.register_namespace("itunes", ITUNES)
    ET.register_namespace("atom", ATOM)
    base = feed_base()

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")

    def add(parent: ET.Element, tag: str, body: str = "", **attrs: str) -> ET.Element:
        el = ET.SubElement(parent, tag, {k: XML_INVALID.sub("", v) for k, v in attrs.items()})
        if body:
            el.text = XML_INVALID.sub("", body)
        return el

    add(channel, "title", FEED_TITLE)
    add(channel, "link", f"{base}/feed.xml")
    add(channel, "description", "Articles queued for listening, read aloud by Kokoro.")
    add(channel, "language", "en-us")
    add(channel, "lastBuildDate", format_datetime(datetime.now(UTC)))
    add(channel, f"{{{ATOM}}}link", href=f"{base}/feed.xml", rel="self", type="application/rss+xml")
    add(channel, f"{{{ITUNES}}}author", FEED_TITLE)
    add(channel, f"{{{ITUNES}}}explicit", "false")
    add(channel, f"{{{ITUNES}}}category", text="Technology")
    # Keeps the feed out of Apple's public directory; it is private by URL.
    add(channel, f"{{{ITUNES}}}block", "Yes")
    if (PUBLIC / "cover.png").exists():
        image = add(channel, "image")
        add(image, "url", f"{base}/cover.png")
        add(image, "title", FEED_TITLE)
        add(image, "link", f"{base}/feed.xml")
        add(channel, f"{{{ITUNES}}}image", href=f"{base}/cover.png")

    with db() as conn:
        rows = conn.execute(
            "SELECT * FROM jobs WHERE status = 'done' ORDER BY published DESC"
        ).fetchall()
    for row in rows:
        item = add(channel, "item")
        add(item, "title", row["ep_title"])
        add(item, "guid", row["id"], isPermaLink="false")
        add(item, "pubDate", format_datetime(datetime.fromtimestamp(row["published"], UTC)))
        source = row["url"] or "pasted text"
        add(item, "description", f"{row['ep_summary']}\n\nSource: {source}")
        if row["url"]:
            add(item, "link", row["url"])
        add(
            item,
            "enclosure",
            url=f"{base}/{row['id']}.mp3",
            length=str(row["bytes"]),
            type="audio/mpeg",
        )
        add(item, f"{{{ITUNES}}}duration", str(round(row["duration"])))
        add(item, f"{{{ITUNES}}}explicit", "false")

    ET.indent(rss)
    tmp = PUBLIC / ".feed.xml.tmp"
    ET.ElementTree(rss).write(tmp, encoding="utf-8", xml_declaration=True)
    os.replace(tmp, PUBLIC / "feed.xml")


def prune() -> None:
    """Delete episodes (and their MP3s) and failed jobs older than the retention."""
    cutoff = time.time() - RETENTION_DAYS * 86400
    with db() as conn:
        old = conn.execute(
            "SELECT id FROM jobs WHERE (status = 'done' AND published < ?) "
            "OR (status = 'failed' AND created < ?)",
            (cutoff, cutoff),
        ).fetchall()
        for row in old:
            (PUBLIC / f"{row['id']}.mp3").unlink(missing_ok=True)
            conn.execute("DELETE FROM jobs WHERE id = ?", (row["id"],))
    if old:
        log(f"pruned {len(old)} jobs older than {RETENTION_DAYS} days")


# ── Worker ──────────────────────────────────────────────────────────────


def process(job: sqlite3.Row) -> bool:
    started = time.monotonic()
    try:
        if job["url"]:
            article = read_url(job["url"])
            if job["title"] and article.title == "Untitled article":
                article.title = job["title"]
        else:
            article = speech.from_text(job["text"], job["title"] or "")
        if article.words > MAX_WORDS:
            raise speech.ExtractionError(
                f"{article.words} words is over the {MAX_WORDS}-word limit (about 3 hours of audio)"
            )
        deadline = time.monotonic() + 600  # Kokoro may still be starting after a boot
        while not kokoro_ready(timeout=5):
            if time.monotonic() > deadline:
                raise RuntimeError(f"Kokoro at {KOKORO} is not answering")
            time.sleep(10)
        size, duration = synthesize(job["id"], article)
    except Exception as e:
        reason = str(e) if isinstance(e, speech.ExtractionError) else f"{type(e).__name__}: {e}"
        if isinstance(e, subprocess.CalledProcessError):
            err = e.stderr or ""
            if isinstance(err, bytes):  # ffmpeg's is bytes, ffprobe's (text=True) str
                err = err.decode(errors="replace")
            reason += f" — {err[-300:]}"
        with db() as conn:
            conn.execute(
                "UPDATE jobs SET status = 'failed', reason = ? WHERE id = ?",
                (reason[:1000], job["id"]),
            )
        log(f"failed id={job['id']} reason={reason[:300]!r}")
        alert_failure(job, reason)
        return False
    with db() as conn:
        conn.execute(
            "UPDATE jobs SET status = 'done', ep_title = ?, ep_summary = ?, published = ?, "
            "bytes = ?, duration = ? WHERE id = ?",
            (article.title, speech.intro(article), time.time(), size, duration, job["id"]),
        )
    took = time.monotonic() - started
    log(
        f"done id={job['id']} words={article.words} audio={duration:.0f}s "
        f"took={took:.0f}s ({duration / took:.1f}x real time) title={article.title!r}"
    )
    return True


def ping_overcast() -> None:
    """Ask Overcast to refresh the feed now, so its own new-episode alert fires.

    overcast.fm/ping needs no account; it already holds this feed URL
    (token included) from the subscription, so nothing new is disclosed.
    """
    ping = urllib.request.Request(
        "https://overcast.fm/ping",
        data=urllib.parse.urlencode({"urlprefix": f"{feed_base()}/feed.xml"}).encode(),
    )
    try:
        with urllib.request.urlopen(ping, timeout=5):
            pass
    except OSError as e:
        log(f"Overcast ping failed: {e}")  # Overcast still finds it on its next poll


def alert_failure(job: sqlite3.Row, reason: str) -> None:
    """Push a failed job to ntfy: a send that never becomes an episode would
    otherwise fail silently. Tapping the alert opens the article. JSON
    publish because ntfy's header form can't carry a non-Latin-1 title."""
    if not (NTFY_URL and NTFY_TOPIC):
        return
    url = job["url"] or ""
    label = job["title"] or (urllib.parse.urlsplit(url).hostname or "pasted text")
    alert: dict[str, Any] = {
        "topic": NTFY_TOPIC,
        "title": f"Not read aloud: {label.removeprefix('www.')}",
        "message": reason[:1000],
        "tags": ["warning"],
    }
    if url:
        alert["click"] = url
    request = urllib.request.Request(
        NTFY_URL, data=json.dumps(alert).encode(), headers={"Content-Type": "application/json"}
    )
    try:
        with urllib.request.urlopen(request, timeout=10):
            pass
    except OSError as e:
        log(f"ntfy alert failed: {e}")  # the reason is still in the jobs table


def worker() -> None:
    try:
        while True:
            job = claim()
            published = process(job) if job is not None else False
            write_feed()
            if published:
                ping_overcast()
            prune()
            if job is None:
                # Woken by enqueue(); the hourly timeout is the prune clock.
                WAKE.wait(3600)
                WAKE.clear()
    except BaseException:
        traceback.print_exc()
        os._exit(1)  # let systemd restart the whole service, intake included


def main() -> None:
    shutil.rmtree(STATE / "tmp", ignore_errors=True)  # WAVs of a job cut off mid-run
    (STATE / "tmp").mkdir(parents=True, exist_ok=True)
    PUBLIC.mkdir(parents=True, exist_ok=True)
    if COVER:
        shutil.copyfile(COVER, PUBLIC / "cover.png")
    init_db()
    write_feed()  # picks up a changed cover without waiting for an episode
    threading.Thread(target=worker, name="worker", daemon=True).start()
    server = ThreadingHTTPServer((BIND, PORT), Intake)
    log(f"listening on {BIND}:{PORT}, kokoro={KOKORO} voice={VOICE}")
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
