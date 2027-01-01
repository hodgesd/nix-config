"""GET /today and /week: the bball plugin's --today / --week text, for the iPhone Shortcuts.

Runs the plugin itself (BBALL_SCRIPT), so the wording lives in one place, and keeps each
answer for BBALL_TTL seconds so a repeat question does not ask a dozen sports sites again.
/healthz never runs the plugin: Gatus polls it every minute. It reports the last failure for an
hour, so one bad answer nobody asks about again does not stay red for days.
"""
import json
import os
import subprocess
import sys
import threading
import time
from datetime import date
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCRIPT = os.environ["BBALL_SCRIPT"]
PORT = int(os.environ.get("BBALL_PORT", "8092"))
TTL = int(os.environ.get("BBALL_TTL", "600"))
TIMEOUT = int(os.environ.get("BBALL_TIMEOUT", "90"))
SORRY = "Sorry, I could not get the basketball schedule right now."

answers: dict[str, tuple[float, date, str]] = {}   # word -> (monotonic time, day, text)
lock = threading.Lock()   # one plugin run at a time; its cache files are shared
last_error, failed_at = "", 0.0
ERROR_SHOWN_FOR = 3600


def answer(word: str) -> str | None:
    """The plugin's text for "today" or "week", or None when it failed."""
    global last_error, failed_at
    with lock:
        kept = answers.get(word)
        # "Today" is another day after midnight, however fresh the text is.
        if kept and time.monotonic() - kept[0] < TTL and kept[1] == date.today():
            return kept[2]
        day, started = date.today(), time.monotonic()
        try:
            run = subprocess.run([sys.executable, SCRIPT, f"--{word}"], capture_output=True,
                                 text=True, timeout=TIMEOUT)
            text = run.stdout.strip()
            last_error = "" if run.returncode == 0 and text else f"exit {run.returncode}: {run.stderr.strip()[-500:]}"
        except subprocess.TimeoutExpired:
            last_error = f"no answer in {TIMEOUT}s"
        print(f"{word}: {last_error or 'ok'} in {time.monotonic() - started:.1f}s", flush=True)
        if last_error:
            failed_at = time.monotonic()
            return None
        answers[word] = (time.monotonic(), day, text)
        return text


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        word = self.path.partition("?")[0].strip("/")
        if word == "healthz":
            error = last_error if time.monotonic() - failed_at < ERROR_SHOWN_FOR else ""
            self.reply(200, json.dumps({"ok": not error, "error": error}), "application/json")
        elif word in ("today", "week"):
            text = answer(word)
            self.reply(200 if text else 503, (text or SORRY) + "\n")
        else:
            self.reply(404, "Ask for /today or /week.\n")

    def reply(self, status: int, body: str, kind: str = "text/plain") -> None:
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", f"{kind}; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args) -> None:
        pass   # answer() logs the runs; Gatus polls would drown them


if __name__ == "__main__":
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
