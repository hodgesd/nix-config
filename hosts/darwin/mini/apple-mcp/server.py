# Apple bridge MCP server (Phase 4): Reminders + Calendar on the mini.
#
# Same philosophy as the vault server: the file is short, and the
# dangerous tools do not exist. Reminders (2026-12-30): create in any
# EXISTING list (Inbox by default), with priority and repeat; every
# created item carries a #hermes marker in its notes. Move, snooze and
# complete work on any open reminder (all reversible in Reminders.app).
# Writes target exactly one reminder: a title that matches several is
# refused with their ids, never guessed. Calendar writes (2026-11-07)
# touch ONE calendar (WRITE_CALENDAR): create, and edit without
# attendees or recurrence. No delete anywhere.
#
# Reminders go through EventKit (reminders.js). Calendar reads go through
# icalBuddy (EventKit, structurally read-only) and calendar writes through
# AppleScript into Calendar.app. macOS permissions (TCC): see
# hosts/darwin/mini/default.nix; a missing grant shows up as a tool error
# or timeout, and the brief says "unavailable".
#
# Sections (Waiting, Someday) have no EventKit API, so set_section asks a
# small service on m5 (hosts/darwin/m5/reminder-sections.nix) to do it.
#
# argv: [port]   env: APPLE_MCP_TOKEN (bearer, from sops),
# REMINDERS_JS (path to reminders.js), SECTIONS_TOKEN (bearer for m5)
import asyncio
import hmac
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import date, datetime, timedelta
from itertools import groupby
from typing import Any

import uvicorn
from fastmcp import FastMCP

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 9103
TOKEN = os.environ["APPLE_MCP_TOKEN"]
if len(TOKEN) < 32:
    raise SystemExit("refusing to start with a short/empty APPLE_MCP_TOKEN")

ICALBUDDY = "/opt/homebrew/bin/icalBuddy"
OSASCRIPT = "/usr/bin/osascript"
# Passed in by the start script: Nix copies each file to its own store path.
REMINDERS_JS = os.environ["REMINDERS_JS"]
SECTIONS_URL = "https://m5.jaguar-duckbill.ts.net:8325/section"
SECTIONS_TOKEN = os.environ["SECTIONS_TOKEN"]
# GTD: ONE inbox, so creates default to Derrick's real Inbox list; other
# existing lists are allowed (2026-12-30). The #hermes provenance marker
# lives in the NOTES field (his call — titles stay clean; EventKit
# cannot set real tags). Safety is the tool shape: nothing deletes, and
# every write names exactly one reminder.
DEFAULT_LIST = "Inbox"
# The only calendar Hermes may write (Derrick's iCloud calendar, his
# call 2026-11-07). Every other calendar, [WORK] included, stays
# read-only because no tool names it.
WRITE_CALENDAR = "Derrick"
MARKER = "#hermes"
# WHY: `calendar "Derrick"` picks the first calendar with that name in ANY
# account (iCloud, Google, Exchange). Refuse to write unless the name is
# unique, so a same-named calendar elsewhere never receives Hermes's writes.
_ONE_CALENDAR = (
    f'  if (count of (every calendar whose name is "{WRITE_CALENDAR}")) is not 1 then '
    f'error "need exactly one calendar named {WRITE_CALENDAR}"\n'
)
MAX_OUT = 20_000
MAX_BATCH = 20
# EKReminder priority values: 1 high, 5 medium, 9 low.
PRIORITY = {"high": 1, "medium": 5, "low": 9}
# EKRecurrenceFrequency raw values.
REPEAT = {"daily": 0, "weekly": 1, "monthly": 2, "yearly": 3}


def _run(cmd: list[str], timeout: int = 45) -> str:
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise ValueError((r.stderr or r.stdout or "command failed").strip()[:300])
    return r.stdout[:MAX_OUT]


def _as_str(s: str) -> str:
    """Escape untrusted text into an AppleScript string literal body."""
    if any(ord(c) < 32 for c in s):
        raise ValueError("control characters are not allowed")
    return s.replace("\\", "\\\\").replace('"', '\\"')


mcp = FastMCP("apple")


@mcp.tool
def list_events(days_ahead: int = 1, days_back: int = 0) -> str:
    """Calendar events from days_back before today through days_ahead
    after, across all visible calendars (each entry names its calendar).
    Read-only by construction."""
    start = date.today() - timedelta(days=max(0, min(days_back, 30)))
    end = date.today() + timedelta(days=max(0, min(days_ahead, 60)))
    out = _run([
        ICALBUDDY, "-nc", "-npn", "-b", "* ", "-ps", "| — |",
        "-iep", "title,datetime,location",
        f"eventsFrom:{start:%Y-%m-%d}", f"to:{end:%Y-%m-%d}",
    ])
    return out.strip() or "no events in range"


def _reminders(op: str, **request: object) -> Any:
    """Run one reminders.js operation; its error text becomes the tool error."""
    out = subprocess.run(
        [OSASCRIPT, "-l", "JavaScript", REMINDERS_JS, json.dumps({"op": op, **request})],
        capture_output=True, text=True, timeout=30,
    )
    if out.returncode != 0:
        raise ValueError((out.stderr or "reminders.js failed").strip()[:300])
    reply = json.loads(out.stdout)
    if "error" in reply:
        raise ValueError(reply["error"])
    return reply["ok"]


def _line(r: dict[str, str]) -> str:
    parts = [r["title"], f"due {r['due']}" if r["due"] else "", " ".join(r["notes"].split())]
    return "* " + " | ".join(p for p in parts if p) + f" [id {r['id']}]"


@mcp.tool
def list_reminders(due_within_days: int = 7, list_name: str = "") -> str:
    """Uncompleted reminders, each with the id the other tools accept.
    Default view: due/overdue within the window across all lists. With
    list_name (e.g. "Inbox"): EVERY uncompleted item in that one list,
    undated included — the GTD processing view."""
    items = _reminders("list")
    if list_name:
        items = [r for r in items if r["list"] == list_name]
        return "\n".join(map(_line, items))[:MAX_OUT] or f"no open reminders in {list_name}"
    horizon = date.today() + timedelta(days=max(0, min(due_within_days, 60)))
    items = [r for r in items if r["due"] and r["due"][:10] <= horizon.isoformat()]
    items.sort(key=lambda r: (r["list"], r["due"]))
    out = [
        f"{name}:\n" + "\n".join(map(_line, group))
        for name, group in groupby(items, key=lambda r: r["list"])
    ]
    return "\n".join(out)[:MAX_OUT] or "no reminders due in window"


@mcp.tool
def create_reminder(
    title: str,
    due: str = "",
    notes: str = "",
    list_name: str = DEFAULT_LIST,
    priority: str = "",
    repeat: str = "",
    repeat_every: int = 1,
) -> str:
    """Create a reminder; its notes carry a #hermes provenance marker.
    due: 'YYYY-MM-DD' or 'YYYY-MM-DD HH:MM' (local). list_name: an
    existing list (default Inbox). priority: high | medium | low.
    repeat: daily | weekly | monthly | yearly (needs due), every
    repeat_every units (e.g. weekly + 2 = every other week)."""
    if not title.strip():
        raise ValueError("title is required")
    if priority and priority not in PRIORITY:
        raise ValueError(f"priority must be one of {list(PRIORITY)}")
    if repeat and repeat not in REPEAT:
        raise ValueError(f"repeat must be one of {list(REPEAT)}")
    if repeat and not due:
        raise ValueError("a repeating reminder needs a due date")
    if not 1 <= repeat_every <= 365:
        raise ValueError("repeat_every must be 1..365")
    r = _reminders(
        "create",
        title=title,
        list=list_name,
        # Marker always rides in the notes, after any user notes.
        notes=f"{notes}\n{MARKER}" if notes else MARKER,
        priority=PRIORITY.get(priority, 0),
        due=_due_parts(due) if due else None,
        repeat=[REPEAT[repeat], repeat_every] if repeat else None,
    )
    extra = f", repeats {repeat} (every {repeat_every})" if repeat else ""
    return f"created in {r['list']}{extra}: {_line(r)}"


@mcp.tool
def snooze_reminder(reminder: str, new_due: str) -> str:
    """Change one reminder's due date, in any list. reminder: an id from
    list_reminders, or text in the title (refused if several match).
    new_due: 'YYYY-MM-DD' or 'YYYY-MM-DD HH:MM' (local)."""
    r = _reminders("snooze", ref=reminder, due=_due_parts(new_due))
    return f"snoozed: {_line(r)} (was: {r['was']})"


@mcp.tool
def move_reminder(reminder: str, to_list: str) -> str:
    """Move one reminder to another EXISTING list. reminder: an id from
    list_reminders, or text in the title (refused if several match).
    Reversible; the reply names the list it came from."""
    # Any list, any reminder is Derrick's Tier-1 call (low-stakes,
    # reversible); the hermes-policy mail rule guards email-driven moves.
    r = _reminders("move", ref=reminder, list=to_list)
    return f"moved to {r['list']}: {r['title']} (from {r['was']})"


@mcp.tool
def set_section(reminder: str, section: str) -> str:
    """Put one reminder in a section of the list it is in now, which must
    be Work, Home or Homelab. section: Waiting | Someday | none (none =
    a next action). Move it to its list first. reminder: an id from
    list_reminders, or text in the title (refused if several match). Can
    take up to a minute after a move. Reversible."""
    r = _reminders("get", ref=reminder)
    request = urllib.request.Request(
        SECTIONS_URL,
        data=json.dumps({"id": r["id"], "list": r["list"], "section": section}).encode(),
        headers={"Authorization": f"Bearer {SECTIONS_TOKEN}", "Content-Type": "application/json"},
    )
    try:
        # Longer than m5's own wait for iCloud plus its RemCTL calls.
        with urllib.request.urlopen(request, timeout=100) as response:
            was = json.load(response)["ok"]["was"]
    except urllib.error.HTTPError as e:
        # m5's own message; a 502 is `tailscale serve` with no service behind it.
        text = e.read(500).decode(errors="replace")
        raise ValueError(f"section not set, still in {r['list']}: {text}") from None
    except OSError as e:
        raise ValueError(
            f"section not set, still in {r['list']}: m5 did not answer (off, waiting for its login, or slow): {e}"
        ) from None
    return f"{r['title']} [{r['list']}]: section {section} (was: {was})"


@mcp.tool
def complete_reminders(reminders: list[str]) -> str:
    """Mark up to 20 open reminders complete, in any list. Each entry is
    an id from list_reminders or text in a title. All or nothing: if any
    entry matches no reminder or several, nothing is completed.
    Reversible: uncheck it in Reminders.app."""
    if not 1 <= len(reminders) <= MAX_BATCH:
        raise ValueError(f"give 1 to {MAX_BATCH} reminders")
    done = _reminders("complete", refs=reminders)
    return f"completed {len(done)}:\n" + "\n".join(f"* {r['title']} [{r['list']}]" for r in done)


def _as_date_lines(d: datetime, var: str = "d") -> str:
    """AppleScript that leaves a date in variable `var` — integer
    components only (locale-proof; no user strings reach this)."""
    return (
        f"set {var} to current date\n"
        f"set day of {var} to 1\n"
        f"set year of {var} to {d.year}\nset month of {var} to {d.month}\n"
        f"set day of {var} to {d.day}\n"
        f"set time of {var} to {d.hour * 3600 + d.minute * 60}\n"
    )


def _parse_due(due: str) -> datetime:
    try:
        if " " in due:
            return datetime.strptime(due, "%Y-%m-%d %H:%M")
        return datetime.combine(
            date.fromisoformat(due), datetime.min.time().replace(hour=9)
        )
    except ValueError as e:
        raise ValueError(
            f"due must be YYYY-MM-DD or 'YYYY-MM-DD HH:MM': {e}"
        ) from None


def _due_parts(due: str) -> list[int]:
    d = _parse_due(due)
    return [d.year, d.month, d.day, d.hour, d.minute]


def _parse_when(when: str) -> tuple[datetime, bool]:
    """'YYYY-MM-DD HH:MM' -> (that time, False); 'YYYY-MM-DD' -> (midnight,
    True = all-day)."""
    try:
        if " " in when:
            return datetime.strptime(when, "%Y-%m-%d %H:%M"), False
        return datetime.combine(date.fromisoformat(when), datetime.min.time()), True
    except ValueError as e:
        raise ValueError(
            f"use 'YYYY-MM-DD HH:MM' (timed) or 'YYYY-MM-DD' (all-day): {e}"
        ) from None


@mcp.tool
def create_event(
    title: str, start: str, end: str = "", location: str = "", notes: str = ""
) -> str:
    """Create an event in Derrick's calendar (the only writable one).
    start/end: 'YYYY-MM-DD HH:MM' local, or 'YYYY-MM-DD' for all-day
    (end = last day, inclusive). No end: timed events last 1 hour, all-day
    events 1 day. No attendees, by design: inviting people sends email."""
    s, allday = _parse_when(start)
    if end:
        e, end_allday = _parse_when(end)
        if end_allday != allday:
            raise ValueError("start and end must both be timed or both all-day")
        if allday:
            e += timedelta(days=1)
    else:
        e = s + (timedelta(days=1) if allday else timedelta(hours=1))
    if e <= s:
        raise ValueError("end must be after start")
    body = f"{_as_str(notes)}\\n{MARKER}" if notes else MARKER
    props = [
        f'summary:"{_as_str(title)}"', "start date:s", "end date:e",
        f'description:"{body}"', f"allday event:{'true' if allday else 'false'}",
    ]
    if location:
        props.append(f'location:"{_as_str(location)}"')
    script = (
        f"{_as_date_lines(s, 's')}{_as_date_lines(e, 'e')}"
        'tell application "Calendar"\n'
        f"{_ONE_CALENDAR}"
        f'  tell calendar "{WRITE_CALENDAR}"\n'
        f"    make new event with properties {{{', '.join(props)}}}\n"
        "  end tell\n"
        "end tell\n"
    )
    _run([OSASCRIPT, "-e", script])
    shown_end = (e - timedelta(days=1)).date() if allday else f"{e:%Y-%m-%d %H:%M}"
    return f"created in {WRITE_CALENDAR}: {title} ({start} to {shown_end})"


@mcp.tool
def update_event(
    title: str,
    on_date: str,
    new_title: str = "",
    new_start: str = "",
    new_end: str = "",
    new_location: str | None = None,
) -> str:
    """Edit ONE event in Derrick's calendar: the event whose title contains
    `title` and that starts on on_date ('YYYY-MM-DD'). Only the new_*
    fields given change; new_start alone keeps the duration. Times:
    'YYYY-MM-DD HH:MM' local (timed events only). Refuses events with
    attendees (an edit emails every invitee) and repeating events.
    new_location="" clears the location. Notes
    are not editable (they carry the #hermes marker; change them in
    Calendar). Returns the OLD values so the edit can be undone."""
    if not title.strip():
        raise ValueError("title is required (an empty one matches every event)")
    try:
        day = date.fromisoformat(on_date)
    except ValueError as e:
        raise ValueError(f"on_date must be YYYY-MM-DD: {e}") from None
    if not any([new_title, new_start, new_end]) and new_location is None:
        raise ValueError("nothing to change")
    d0 = datetime.combine(day, datetime.min.time())
    lines = [_as_date_lines(d0, "d0"), _as_date_lines(d0 + timedelta(days=1), "d1")]
    # Every check runs before the first `set`, so a rejected edit changes
    # nothing (and the error is the whole story).
    checks, sets = [], []
    if new_start or new_end:
        if new_start:
            ns, a = _parse_when(new_start)
            if a:
                raise ValueError("new_start needs a time: 'YYYY-MM-DD HH:MM'")
            lines.append(_as_date_lines(ns, "ns"))
        if new_end:
            ne, a = _parse_when(new_end)
            if a:
                raise ValueError("new_end needs a time: 'YYYY-MM-DD HH:MM'")
            lines.append(_as_date_lines(ne, "ne"))
        if new_start and new_end and ne <= ns:
            raise ValueError("new_end must be after new_start")
        checks += [
            "if allday event of ev then error \"all-day event: change its times yourself\"",
            "set dur to (end date of ev) - (start date of ev)",
            "set ns to " + ("ns" if new_start else "start date of ev"),
            "set ne to " + ("ne" if new_end else "ns + dur"),
            'if ne is less than or equal to ns then error "end must be after start"',
        ]
        sets += [
            # Move end first when going later, so start never passes end.
            "if ns > (end date of ev) then",
            "  set end date of ev to ne",
            "  set start date of ev to ns",
            "else",
            "  set start date of ev to ns",
            "  set end date of ev to ne",
            "end if",
        ]
    if new_title:
        sets.append(f'set summary of ev to "{_as_str(new_title)}"')
    if new_location is not None:  # "" clears it
        sets.append(f'set location of ev to "{_as_str(new_location)}"')
    script = (
        "".join(lines)
        + 'tell application "Calendar"\n'
        + _ONE_CALENDAR
        + f'  tell calendar "{WRITE_CALENDAR}"\n'
        + f'    set hits to (every event whose summary contains "{_as_str(title)}" and start date \u2265 d0 and start date < d1)\n'
        + '    if (count of hits) is 0 then error "no matching event that day"\n'
        + '    if (count of hits) > 1 then error "more than one match that day; use a longer title"\n'
        + "    set ev to item 1 of hits\n"
        # WHY: changing an event with invitees makes Calendar email them
        # (Tier 2 outbound); a repeating event can't be safely edited as
        # one occurrence from AppleScript.
        + '    if (count of attendees of ev) > 0 then error "has invitees; edit it yourself"\n'
        + "    set rec to recurrence of ev\n"
        + '    if rec is not missing value and rec is not "" then error "repeating event; edit it yourself"\n'
        + "    set loc to location of ev\n"
        + '    if loc is missing value then set loc to ""\n'
        + '    set old to "was: " & summary of ev & " | " & ((start date of ev) as string) & " to " & ((end date of ev) as string) & " | " & loc\n'
        + "".join(f"    {x}\n" for x in checks + sets)
        + "    return old\n"
        + "  end tell\n"
        + "end tell\n"
    )
    out = _run([OSASCRIPT, "-e", script])
    return f"updated in {WRITE_CALENDAR}: {title} on {on_date} ({out.strip()})"


def _calendar_readable() -> bool:
    """Probe the calendar read used by list_events and log failures locally."""
    try:
        _run([ICALBUDDY, "-nc", "-li", "1", "eventsToday"], timeout=15)
        return True
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print(f"calendar health probe failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return False


_inner = mcp.http_app()


async def app(scope, receive, send):
    """Serve the public calendar status; require a token for other HTTP paths."""
    # SECURITY: /healthz is the one path before the token check, so the
    # sentinel (hermes-sentinel.nix) needs no credential. It returns only
    # "ok" or "calendar unreadable", never calendar data, and like the rest
    # of this server it is reachable only on the tailnet (tailscale serve).
    if scope["type"] == "http" and scope["path"] == "/healthz":
        ok = await asyncio.to_thread(_calendar_readable)
        await send({
            "type": "http.response.start",
            "status": 200 if ok else 503,
            "headers": [(b"content-type", b"text/plain")],
        })
        await send({
            "type": "http.response.body",
            "body": b"ok" if ok else b"calendar unreadable",
        })
        return
    if scope["type"] == "http":
        auth = dict(scope.get("headers") or []).get(b"authorization", b"")
        if not hmac.compare_digest(auth, b"Bearer " + TOKEN.encode()):
            await send({"type": "http.response.start", "status": 401, "headers": []})
            await send({"type": "http.response.body", "body": b"unauthorized"})
            return
    await _inner(scope, receive, send)


if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=PORT, lifespan="on")
