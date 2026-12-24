"""Turn an article into text that sounds like a person reading it aloud.

Deterministic, no LLM. Two entry points build the same Article:

- extract_html() for a fetched page: trafilatura finds the article, then
  its XML output (which keeps headings, links and inline code as
  structure) is walked block by block.
- from_text() for pasted text, plain or markdown.

to_pieces() then returns what to send to Kokoro, intro first, each piece
paired with the pause that follows it. Every spoken string passes through
speakable(), which is also where the Kokoro-specific fixes live.
"""

from __future__ import annotations

import re
import urllib.parse
import xml.etree.ElementTree as ET
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Literal

import trafilatura

CODE_NOTE = "Code sample omitted."
# Below this, even after a favor_recall retry, the page is a paywall stub,
# a login wall or not an article.
MIN_WORDS = 200
# Characters per Kokoro request. Kokoro-FastAPI re-chunks internally to
# its 510-token model window, so this only bounds one HTTP request. A
# paragraph per request keeps pauses ours and a failure local.
MAX_PIECE_CHARS = 1200
PARAGRAPH_PAUSE = 0.6  # seconds of silence after a paragraph
HEADING_PAUSE = 1.0  # after a heading (and before, via the paragraph pause)

# Replaces every <pre> before trafilatura sees the page. trafilatura drops
# most highlighted code blocks outright, which would leave "run this
# command:" followed by nothing; the marker survives as its own paragraph
# and becomes CODE_NOTE.
_CODE_MARKER = "PODCASTCODEBLOCKMARKER"
_PRE_RE = re.compile(r"<pre\b.*?</pre\s*>", re.S | re.I)
_FIGCAPTION_RE = re.compile(r"<figcaption\b.*?</figcaption\s*>", re.S | re.I)
# Inline <code> is read as plain words, and trafilatura reorders text when
# a link wraps one (go.dev: "<a><code>Context</code></a>, and that" came
# out as ", and that" with Context moved to the next block). Unwrap it.
_INLINE_CODE_RE = re.compile(r"</?code\b[^>]*>", re.I)
# trafilatura trims the whitespace after an inline element ("pitfalls</a>
# of" became "pitfallsof"). A rare printable character holds the space
# through extraction; _SPACE_HOLD goes back to " " afterwards.
_SPACE_HOLD = "\u2042"  # ⁂; trafilatura deletes unprintable placeholders
_INLINE_TAGS = r"(?:a|em|strong|b|i|span|abbr)"
_SPACE_AFTER_RE = re.compile(rf"(</{_INLINE_TAGS}\s*>)\s+", re.I)
_SPACE_BEFORE_RE = re.compile(rf"\s+(<{_INLINE_TAGS}\b)", re.I)


def _cls(name: str) -> str:
    """XPath test for one whole class token (not a substring of another)."""
    return f"contains(concat(' ', normalize-space(@class), ' '), ' {name} ')"


# Electrek furniture that trafilatura reads as article (solar story of
# 2026-12-23): a reader's "Top comment" set mid-story, the EnergySage ad
# that ends its solar stories, the FTC affiliate line and a Google News
# plug. Each is matched by its whole structure and only on electrek.co, so
# a page that merely shares a class name keeps its text. The ad has no
# class of its own: its two paragraphs go only when the banner, rule,
# badge and disclaimer around them are all there, in this order. One
# union, since prune_xpath deletes after each expression and removing one
# paragraph first would break the other's sibling test.
_ELECTREK_HOSTS = {"electrek.co", "www.electrek.co"}
_POST = f"//div[{_cls('post-content')}]"
# The ad's six siblings, in page order; each test applies to an element.
_AD = [
    "[self::figure][.//a[contains(@href, '://www.energysage.com/')]]",  # banner
    "[self::hr]",
    "[self::p][.//a[contains(., 'EnergySage')]]",
    "[self::p][.//a[contains(., 'Get started here')]]",
    f"[{_cls('google-preferred-source-badge')}]",
    f"[{_cls('ad-disclaimer-container')}]",
]


def _ad_paragraph(i: int) -> str:
    """The ad's paragraph at _AD[i], only with every other sibling in place."""
    tests = [
        f"[{'preceding' if j < i else 'following'}-sibling::*[{abs(j - i)}]{test}]"
        for j, test in enumerate(_AD)
        if j != i
    ]
    return f"{_POST}/*{_AD[i]}" + "".join(tests)


_ELECTREK_PRUNE = [
    f"{_ad_paragraph(2)} | {_ad_paragraph(3)}",
    f"{_POST}/div[{_cls('top-comment')}][h2[{_cls('top-comment__heading')}]]",
    f"{_POST}/div[{_cls('ad-disclaimer-container')}][p[{_cls('disclaimer-affiliate')}]]",
    f"//div[@id='after_disclaimer_placement']/div[{_cls('visitor-promo')}]",
]

# Sections dropped from their heading to the next heading.
_SKIP_SECTIONS = {
    "references",
    "footnotes",
    "notes",
    "sources",
    "citations",
    "further reading",
    "see also",
    "contents",
    "table of contents",
    "on this page",
    "in this article",
}
# Short paragraphs that are site furniture rather than article. The labels
# only count without a closing full stop: "Share this" is furniture,
# "Share prices fell sharply on Monday." is the article.
_BOILERPLATE_RE = re.compile(
    r"^(share( this)?|subscribe|sign up|follow us|related( articles| posts)?"
    r"|read more|advertisement|comments?|blog index|back to top)\b(?!.*[.?!]$)"
    r"|\b(next|previous) (article|post):",
    re.I,
)
# A newsletter plug that is a whole sentence, so the rule above keeps it
# (Slate: "Sign up for the Slatest to get … delivered to your inbox daily.").
# Only short paragraphs: a story about newsletters may say it in passing.
_NEWSLETTER_RE = re.compile(r"\bdelivered to your inbox\b", re.I)
NEWSLETTER_WORDS = 40
# Press-release end marks ("-end-" on NASA, "###" by US convention):
# what follows is the media contact block.
_END_MARKS = {"-end-", "- end -", "###"}

Kind = Literal["heading", "para"]


@dataclass(frozen=True)
class Block:
    kind: Kind
    text: str


@dataclass
class Article:
    title: str
    author: str = ""
    site: str = ""
    url: str = ""
    blocks: list[Block] = field(default_factory=list)

    @property
    def words(self) -> int:
        return sum(
            len(b.text.split()) for b in self.blocks if b.kind == "para" and b.text != CODE_NOTE
        )


class ExtractionError(ValueError):
    """The input did not yield an article worth reading; the message says why."""


class TooShort(ExtractionError):
    """A page that yielded under MIN_WORDS. server.read_url tries archive.today
    for it; `article` (None when nothing was found) lends that snapshot its
    title, author and site, which on archive.ph's copy belong to archive.ph."""

    def __init__(self, message: str, article: Article | None = None) -> None:
        super().__init__(message)
        self.article = article


# ── Extraction ──────────────────────────────────────────────────────────


def extract_html(html: str, url: str = "") -> Article:
    """Article from a fetched page. Raises ExtractionError on junk."""
    try:
        return _extract(html, url, recall=False)
    except TooShort:
        # Broken markup can bury the article where trafilatura's default
        # mode never looks: bjtonline.com leaves a <div> in its slide-out
        # menu unclosed, lxml nests the whole page inside that <aside>, and
        # the article (1,074 words) is pruned as page furniture, leaving 16
        # words of menu (2026-12-17). favor_recall finds it. Not on a page
        # marked not free: there recall finds the paywall's filler instead
        # (AIN repeats a "continues for AIN Members" line past MIN_WORDS).
        if _NOT_FREE_RE.search(html):
            raise
        return _extract(html, url, recall=True)


def _extract(html: str, url: str, recall: bool) -> Article:
    html = _FIGCAPTION_RE.sub("", html)
    html = _PRE_RE.sub(f"<p>{_CODE_MARKER}</p>", html)
    html = _INLINE_CODE_RE.sub("", html)
    html = _SPACE_AFTER_RE.sub(rf"\1{_SPACE_HOLD}", html)
    html = _SPACE_BEFORE_RE.sub(rf"{_SPACE_HOLD}\1", html)
    electrek = urllib.parse.urlsplit(url).hostname in _ELECTREK_HOSTS
    xml = trafilatura.extract(
        html,
        url=url or None,
        output_format="xml",
        with_metadata=True,
        include_links=True,  # kept so link-only nav can be recognised
        include_formatting=True,
        include_images=False,
        include_tables=False,
        include_comments=False,
        favor_recall=recall,
        prune_xpath=_ELECTREK_PRUNE if electrek else None,
    )
    if not xml:
        raise TooShort("no article text found on the page")
    doc = ET.fromstring(xml.replace(_SPACE_HOLD, " "))
    site = (doc.get("sitename") or doc.get("hostname") or "").strip()
    title = _clean_title(doc.get("title") or "", site)
    main = doc.find("main")
    blocks = _xml_blocks(main, title) if main is not None else []
    article = Article(
        title=title or "Untitled article",
        author=_clean_author(doc.get("author") or ""),
        site=site,
        url=url,
        blocks=blocks,
    )
    if article.words < MIN_WORDS:
        raise TooShort(
            # A guess, not a finding: name the paywall last so a reader who
            # saw the whole article does not take it as the cause.
            f"only {article.words} words of article text found"
            " (not an article, a login wall, markup it could not read, or a paywall)",
            article,
        )
    return article


# schema.org paywall markup, as JSON-LD ("isAccessibleForFree":false) or
# microdata (itemprop="isAccessibleForFree" content="false").
_NOT_FREE_RE = re.compile(r"""isAccessibleForFree["']?\s*(?::|content=)\s*["']?false""", re.I)
_WORD_COUNT_RE = re.compile(r'"wordCount"\s*:\s*"?(\d+)')
# Extraction drops captions and furniture, so a whole article can come out a
# little under its declared count. The NYT teaser seen was 32% of it.
TEASER_SHARE = 0.7


def teaser(html: str, article: Article) -> str | None:
    """Why `article` is only the free part of a paywalled page, else None.

    Needs both things a page can declare about itself: that it is not free,
    and a wordCount the extraction falls well short of. NYT sends a few
    paragraphs past MIN_WORDS (353 of 1,115 words, 2026-11-13). A page marked
    not free without a wordCount is read as fetched: STLToday's ship the
    whole story and hide it with JavaScript.
    """
    if not _NOT_FREE_RE.search(html):
        return None
    match = _WORD_COUNT_RE.search(html)
    if not match or article.words >= int(match.group(1)) * TEASER_SHARE:
        return None
    return f"paywalled: {article.words} of its {match.group(1)} words are free"


# A share with a URL and at most this many other words is a link, not text
# to read: news apps share "Headline https://…". Same rule and number as the
# mini's #listen watcher (hosts/darwin/mini/podcast-listen/watch.py).
_SHARED_URL_RE = re.compile(r"https?://[^\s)>\]]+")
LINK_CAPTURE_WORDS = 40
# A first paragraph this short, on its own, is the pasted text's headline.
TITLE_WORDS = 12


def link_capture(text: str) -> str | None:
    """The URL to fetch when shared text is really a link, else None."""
    urls = _SHARED_URL_RE.findall(text)
    if urls and len(_SHARED_URL_RE.sub("", text).split()) <= LINK_CAPTURE_WORDS:
        if urls[0] == text.strip():
            return urls[0]  # a bare URL is taken as is ("…/wiki/Oliver!")
        return urls[0].rstrip(".,;:!?")  # "…firsts https://n.pr/x." ends a sentence
    # The Shortcut sent a shared URL as the first line of a JSON Text field,
    # followed by page content. The first line is still the URL to fetch.
    first_line = text.strip().split("\n", 1)[0].strip()
    if _SHARED_URL_RE.fullmatch(first_line):
        return first_line
    return None


def from_text(text: str, title: str = "") -> Article:
    """Article from pasted text (plain or markdown)."""
    blocks: list[Block] = []
    in_fence = False
    para: list[str] = []

    def flush() -> None:
        if para:
            blocks.append(Block("para", " ".join(para)))
            para.clear()

    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith(("```", "~~~")):
            flush()
            if not in_fence:
                blocks.append(Block("para", CODE_NOTE))
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        if not line:
            flush()
            continue
        if m := re.match(r"#{1,6}\s+(.*)", line):
            flush()
            blocks.append(Block("heading", m.group(1)))
            continue
        if m := re.match(r"(?:[-*+]|\d+[.)])\s+(.*)", line):
            flush()  # each list item reads as its own sentence
            blocks.append(Block("para", m.group(1)))
            continue
        para.append(line)
    flush()

    if not title and blocks and blocks[0].kind == "heading":
        title = blocks.pop(0).text
    # No title given (the Share Sheet Shortcut never asks): a short first
    # paragraph is the headline; otherwise the opening words name it.
    readable_after = any(b.kind == "para" and b.text != CODE_NOTE for b in blocks[1:])
    if not title and readable_after and len(blocks[0].text.split()) <= TITLE_WORDS:
        title = blocks.pop(0).text
    elif not title and blocks:
        words = blocks[0].text.split()
        title = " ".join(words[:8]) + ("…" if len(words) > 8 else "")
    article = Article(title=title.strip() or "Untitled note", blocks=_tidy(blocks, title))
    if article.words == 0:
        raise ExtractionError("the pasted text is empty")
    return article


def _clean_title(title: str, site: str) -> str:
    title = " ".join(title.split())
    if site:
        # "NASA Announces X-70 … - NASA" → drop the site suffix.
        for sep in (" - ", " | ", " — ", " – "):
            if title.lower().endswith(f"{sep}{site}".lower()):
                return title[: -len(sep) - len(site)].strip()
    return title


def _clean_author(author: str) -> str:
    # trafilatura joins bylines with ";" ("Austin Clements; For The Go
    # Team"). The first name is the byline; the rest reads as noise.
    return author.split(";")[0].strip()


def _inline(el: ET.Element) -> str:
    """Spoken text of an element: link and code text kept, markup dropped."""
    parts = [el.text or ""]
    for child in el:
        if child.tag == "lb":
            parts.append(" ")
        elif child.tag == "graphic":
            pass
        elif (
            child.tag == "hi"
            and "sup" in (child.get("rend") or "")
            and re.fullmatch(r"\s*\[?\d+\]?\s*", _inline(child))
        ):
            pass  # footnote marker
        elif (
            child.tag == "ref"
            and "#" in (child.get("target") or "")  # made absolute when a URL is given
            and not re.search(r"\w", _inline(child))
        ):
            pass  # heading permalink ("What Nix is #"): Kokoro says "number"
        else:
            parts.append(_inline(child))
        parts.append(child.tail or "")
    return "".join(parts)


def _link_only(el: ET.Element) -> bool:
    """True when every word of the element sits inside a link (nav, related links)."""
    linked = " ".join(_inline(r) for r in el.iter("ref"))
    return bool(linked.split()) and linked.split() == _inline(el).split()


def _xml_blocks(main: ET.Element, title: str) -> list[Block]:
    blocks: list[Block] = []
    skipping = False
    if main.text and main.text.strip():
        blocks.append(Block("para", main.text))
    for el in main:
        tail = el.tail or ""
        if el.tag == "head":
            text = _inline(el)
            refs = list(el.iter("ref"))
            # A heading that is just a link to another page is a crumb
            # ("The Go Blog"); same-page anchors (#section) are real headings.
            crumb = _link_only(el) and all("#" not in (r.get("target") or "") for r in refs)
            skipping = _norm(text) in _SKIP_SECTIONS
            if not crumb and not skipping and _norm(text) != _norm(title):
                blocks.append(Block("heading", text))
            if tail.strip():
                blocks.append(Block("para", tail))
            continue
        if skipping:
            continue
        if el.tag == "list":
            items = list(el.iter("item"))
            if items and all(_link_only(i) for i in items):
                continue  # table of contents or a related-links list
            blocks.extend(Block("para", _inline(i)) for i in items)
        elif el.tag in ("code", "hi", "ref"):
            # Inline element loose in <main>: part of a broken-up paragraph.
            blocks.append(Block("para", _inline(el) + tail))
            continue
        elif el.tag in ("p", "quote"):
            text = _inline(el)
            if text.strip() in _END_MARKS:
                break
            if text.strip() == _CODE_MARKER:
                blocks.append(Block("para", CODE_NOTE))
            elif not (_link_only(el) and len(text.split()) <= 12):
                blocks.append(Block("para", text))
        if tail.strip():
            blocks.append(Block("para", tail))
    return _tidy(blocks, title)


def _tidy(blocks: list[Block], title: str) -> list[Block]:
    """Clean every block, drop furniture, rejoin split sentences."""
    out: list[Block] = []
    for b in blocks:
        text = speakable(b.text)
        if not text:
            continue
        if b.kind == "para":
            if _BOILERPLATE_RE.search(text) and (len(text.split()) <= 15 or ":" in text[:20]):
                continue
            if _NEWSLETTER_RE.search(text) and len(text.split()) <= NEWSLETTER_WORDS:
                continue
            if re.search(r"\bvisit:?$", text):
                continue  # "For more information, visit:" whose URL was dropped
            if text == CODE_NOTE and out and out[-1].text == CODE_NOTE:
                continue  # one note per run of code (line-number gutters, tabs)
            if out and out[-1].kind == "heading" and _norm(text) == _norm(out[-1].text):
                continue  # docs tab labels repeat the heading
            # trafilatura splits some paragraphs mid-sentence; a fragment
            # that starts lowercase belongs to the one before it. One-word
            # paragraphs are admonition labels ("Note"), not fragments.
            if (
                out
                and out[-1].kind == "para"
                and out[-1].text != CODE_NOTE
                and len(out[-1].text.split()) > 1
                and (text[0].islower() or text[0] in ",;:)")
                and not out[-1].text.endswith((".", "!", "?"))
            ):
                out[-1] = Block("para", f"{out[-1].text} {text}")
                continue
        out.append(Block(b.kind, text))
    # Every paragraph ends in punctuation so Kokoro lands it as a sentence.
    return [
        Block(b.kind, b.text + "." if b.kind == "para" and b.text[-1].isalnum() else b.text)
        for b in out
        if not (b.kind == "heading" and _norm(b.text) == _norm(title))
    ]


def _norm(text: str) -> str:
    return " ".join(re.sub(r"[^\w\s]", "", text.lower()).split())


# ── Speech cleanup ──────────────────────────────────────────────────────

_MD_IMAGE_RE = re.compile(r"!\[[^\]]*\]\([^)]*\)")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]*\)")
_FOOTNOTE_RE = re.compile(r"\[\^?\d+\]|\[citation needed\]", re.I)
_URL_RE = re.compile(r"(?:\bhttps?://|\bwww\.|\bmailto:)\S+", re.I)


def speakable(text: str) -> str:
    """One block of text, ready for Kokoro. Pure function, used by both paths."""
    text = text.replace(_CODE_MARKER, CODE_NOTE)
    text = _MD_IMAGE_RE.sub("", text)
    text = _MD_LINK_RE.sub(r"\1", text)  # [the docs](https://…) → the docs
    text = _FOOTNOTE_RE.sub("", text)
    text = _URL_RE.sub("", text)
    text = re.sub(r"[`*]+", "", text)  # inline code ticks, markdown emphasis
    text = re.sub(r"(?<!\w)_+|_+(?!\w)", "", text)  # __init__ → init
    text = re.sub(r"_+", " ", text)  # snake_case reads as words
    text = text.replace("[", "").replace("]", "")  # [tool.uv] → tool.uv
    text = _kokoro_fixes(text)
    text = " ".join(text.split())
    text = re.sub(r"\s+([,.;:!?])(?=\s|$)", r"\1", text)  # "visit :" left by a dropped URL
    text = re.sub(r"\(\s*\)", "", text).strip()
    return "" if re.fullmatch(r"[\W_]*", text) else text


# What Kokoro-FastAPI v0.9.2's own normalizer still gets wrong in the
# test articles, checked by running it on them (2026-11-06). Its number,
# unit, percent and acronym handling is good; these are the misses.
_FIXES: list[tuple[re.Pattern[str], str | Callable[[re.Match[str]], str]]] = [
    # "i.e." became "eye-ee"; a reader says what it means.
    (re.compile(r"\bi\.e\.,?", re.I), "that is,"),
    (re.compile(r"\be\.g\.,?", re.I), "for example,"),
    # "Mach .75" became "Mach zero point seven five"; pilots say "point
    # seven five". Digits are spaced so they are read one by one.
    (re.compile(r"(?<![\w.])\.(\d+)\b"), lambda m: "point " + " ".join(m.group(1))),
    # "v0.17.0" became "vzero point seventeen point zero".
    (re.compile(r"\bv(?=\d+\.\d)"), "version "),
    # "FIPS 140-3" became "one hundred and forty to three", a range.
    (re.compile(r"\b([A-Z]{2,}) (\d+)-(\d+)\b"), r"\1 \2 dash \3"),
    # "--upgrade-package" became an em-dash pause before the word.
    (re.compile(r"(?<!\w)--(?=\w)"), ""),
    # ".venv" kept a spoken-as-nothing dot; ".python-version" lost it.
    (re.compile(r"(?<![\w.])\.([A-Za-z][\w-]*)"), r"dot \1"),
    # "pyproject.toml", "uv.lock", "os.Root" mashed into one word. Two
    # letters minimum each side keeps "U.S." and "Ph.D." intact.
    (re.compile(r"\b(\w{2,})\.(?=[A-Za-z]{2,})"), r"\1 dot "),
    # What is left of "http" after URLs are gone is a name ("net/http").
    # Kokoro spells it either way; upper case says so to the next reader.
    (re.compile(r"\bhttps?\b"), lambda m: m.group(0).upper()),
    # "VS Code" became "vees code".
    (re.compile(r"\bVS Code\b"), "V S Code"),
]


def _kokoro_fixes(text: str) -> str:
    for pattern, replacement in _FIXES:
        text = pattern.sub(replacement, text)
    return text


# ── Synthesis plan ──────────────────────────────────────────────────────


def intro(article: Article) -> str:
    """'Title. By Author, from Site.' with whatever parts are known."""
    by = []
    if article.author:
        by.append(f"By {article.author}")
    if article.site and _norm(article.site) not in _norm(article.title):
        by.append(f"from {article.site}")
    line = speakable(article.title).rstrip(".") + "."
    if by:
        byline = ", ".join(by)
        line += f" {byline[0].upper()}{byline[1:]}."
    return line


def to_pieces(article: Article) -> list[tuple[str, float]]:
    """(text, pause after it in seconds) for each Kokoro request, in order."""
    pieces: list[tuple[str, float]] = [(intro(article), HEADING_PAUSE)]
    for b in article.blocks:
        if b.kind == "heading":
            pieces.append((b.text.rstrip(".:") + ".", HEADING_PAUSE))
        else:
            pieces.extend((chunk, 0.0) for chunk in _split(b.text))
            pieces[-1] = (pieces[-1][0], PARAGRAPH_PAUSE)
    return pieces


_SENTENCE_END_RE = re.compile(r"(?:(?<=[.!?])|(?<=[.!?][\"”’)]))\s+(?=[\"“(]?[A-Z0-9])")


def _split(text: str, limit: int = MAX_PIECE_CHARS) -> list[str]:
    """Split a paragraph at sentence boundaries into pieces of <= limit chars."""
    if len(text) <= limit:
        return [text]
    pieces: list[str] = []
    current = ""
    for sentence in _SENTENCE_END_RE.split(text):
        while len(sentence) > limit:  # one runaway sentence: break at a space
            cut = sentence.rfind(" ", 0, limit)
            cut = cut if cut > 0 else limit
            pieces.append(sentence[:cut])
            sentence = sentence[cut:].strip()
        if current and len(current) + 1 + len(sentence) > limit:
            pieces.append(current)
            current = sentence
        else:
            current = f"{current} {sentence}".strip()
    if current:
        pieces.append(current)
    return pieces
