"""Put one reminder in Waiting or Someday, for the mini's Apple bridge.

macOS has no public way to set a reminder's section, so this runs RemCTL
(github.com/viticci/remctl), which holds the macOS permissions itself.

    POST /section  {"id": "<reminder UUID>", "list": "Work", "section": "Someday"}
    -> {"ok": {"was": "Next Up"}}  or  {"error": "..."}

section "none" takes the reminder out of its section. The UUID is the same on
every device signed in to the iCloud account; RemCTL's own numbers are not.

WHY not RemCTL's own MCP server: that one can delete reminders and lists. This
can only name the LISTS and SECTIONS below, and never creates or deletes.

argv: <port> <path to remctl>   env: TOKEN_SHA256
"""

import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTS = ("Work", "Home", "Homelab")
SECTIONS = ("Waiting", "Someday", "none")
UUID = re.compile(r"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")
# The mini may have moved the reminder a second ago; iCloud needs time to
# bring that here. The mini waits longer than this plus one edit.
SYNC_WAIT = 30
MAX_BODY = 2000

lock = threading.Lock()  # one RemCTL write at a time


def remctl(*args: str) -> str:
    # No free text gets here: every argument is a constant or a number.
    r = subprocess.run([sys.argv[2], *args], capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        raise ValueError((r.stderr or r.stdout or "remctl failed").strip()[:300])
    return r.stdout


def find(uuid: str, list_name: str, *command: str) -> dict[str, object] | None:
    for item in json.loads(remctl(*command)):
        # SECURITY: RemCTL also matches names loosely, and opens list groups,
        # so check the list each reminder is really in.
        # The link is the only place this output carries the UUID.
        link = str(item.get("deepLink", "")).lower()
        if item.get("list") == list_name and link.endswith("/" + uuid.lower()):
            return item
    return None


def set_section(uuid: object, list_name: object, section: object) -> dict[str, str]:
    if not isinstance(uuid, str) or not UUID.fullmatch(uuid):
        raise ValueError("id must be a reminder UUID")
    if list_name not in LISTS:
        raise ValueError(f"sections are only for {', '.join(LISTS)}")
    if section not in SECTIONS:
        raise ValueError(f"section must be one of {', '.join(SECTIONS)}")
    show = ("show", list_name, "--json")
    end = time.monotonic() + SYNC_WAIT
    while (item := find(uuid, list_name, *show)) is None:
        # `show` leaves subtasks out; `export` has them, but no sections.
        hidden = find(uuid, list_name, "export", "--list", list_name, "--format", "json")
        if hidden and hidden.get("isSubtask"):
            raise ValueError("it is a subtask; only its parent can be in a section")
        if time.monotonic() > end:
            raise ValueError(f"the m5 does not see it in {list_name} yet; try again in a minute")
        time.sleep(2)
    where = ["--no-section"] if section == "none" else ["--section", section]
    remctl("edit", str(int(item["id"])), "--private", *where, "--json")
    now = find(uuid, list_name, *show)
    if now is None or str(now.get("section") or "none").lower() != section.lower():
        raise ValueError("RemCTL reported success but the change could not be confirmed")
    return {"was": str(item.get("section") or "none")}


class Handler(BaseHTTPRequestHandler):
    timeout = 10

    def reply(self, status: int, body: dict[str, object]) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self) -> None:
        token = self.headers.get("Authorization", "").removeprefix("Bearer ")
        digest = hashlib.sha256(token.encode()).hexdigest()
        # The length check keeps an empty token out even if its hash were set.
        if len(token) < 32 or not hmac.compare_digest(digest, os.environ["TOKEN_SHA256"]):
            return self.reply(401, {"error": "unauthorized"})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if self.path != "/section" or not 0 < size <= MAX_BODY:
                return self.reply(400, {"error": "bad request"})
            q = json.loads(self.rfile.read(size))
            with lock:
                done = set_section(q["id"], q["list"], q["section"])
            self.reply(200, {"ok": done})
        except (ValueError, KeyError, TypeError, OSError, subprocess.TimeoutExpired) as e:
            self.reply(422, {"error": f"{type(e).__name__}: {e}"[:300]})


if __name__ == "__main__":
    if not re.fullmatch(r"[0-9a-f]{64}", os.environ["TOKEN_SHA256"]):
        raise SystemExit("TOKEN_SHA256 must be a sha256 in hex")
    # Loopback only; `tailscale serve` is the way in (reminder-sections.nix).
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
