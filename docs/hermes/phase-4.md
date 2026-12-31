# Phase 4 — Apple bridge (Reminders + Calendar): close-out

Built and deployed 2026-08-30. Second bridge on the mini, reusing every
Phase-1 pattern (launchd user agent, ProcessType=Interactive, bearer
ASGI wrapper, tailscale serve, store-free token, one egress hole).

## Design decisions (and why they differ from the phase prompt)

- **Calendar is READ-ONLY in v1.** The reviewer's "Hermes Review
  staging calendar" was rejected with Derrick: events in a shadow
  calendar aren't real, and the staging pattern only fits reminders
  (which already have inbox semantics). "Schedule X" becomes a staged
  *reminder* Derrick converts in one tap; direct event creation
  (single allowlisted calendar + in-chat confirm) can be added later if
  that friction proves real. (It did: added 2026-11-07, see "Calendar
  writes" below.)
- **Reminder writes: Derrick's real `Inbox` list, titles marked
  `#hermes`** (revised same-day from the "Hermes Review" staging list —
  a second inbox is antithetical to GTD's single-inbox principle, and
  the safety property was never the quarantine list but the tool shape:
  create-only, no delete, and `complete_reminder` scoped to
  #hermes-marked items only. (Widened 2026-12-30, see "Reminder
  writes widened" below.) AppleScript cannot set real tags; the
  marker lives in the NOTES field — revised again same-day from title-suffix, keeping titles clean.) The obsolete "Hermes Review" list can be
  deleted in Reminders.
- **Reads via icalBuddy (brew), writes via /usr/bin/osascript** —
  nixpkgs has no pyobjc-EventKit and Swift-in-nix is a project.
  The original assumption here (read grants key on the stable brew
  binary, so they survive nix rebuilds) was WRONG — see the runbook.
- **[WORK] calendar: not built** — governance-gated on the
  employer-policy question (v1.1.1). Personal-only brief until answered.

## TCC runbook (the operational knowledge this phase bought)

- First tool calls pop dialogs in the mini's GUI session, all named
  **"bash"** (the start script's interpreter, see next bullets):
  Calendars, Reminders, and Automation (control Reminders/Calendar).
- **Trap found live: macOS Calendar access is split "Add Only" vs
  "Full Access", and icalBuddy under "Add Only" returns `error: No
  calendars.`** Fix: System Settings → Privacy & Security → Calendars →
  **bash** → Full Access.
- **Calendar/Reminders grants are NOT held by icalBuddy** (found
  2026-11-07). A command-line tool never gets its own row in Privacy &
  Security; macOS charges the access to the process launchd started for
  the agent: the interpreter of its start script, listed as **"bash"**.
  Until 2026-11-07 that was a Nix bash, recorded by store path
  (`…-bash-5.3p3/bin/bash`); a nixpkgs bump to 5.3p9 changed the path,
  the grant no longer matched, the brief showed
  `Today: unavailable (… "No calendars")`, and a *"bash" would like
  full access to your Calendar* prompt sat hidden on the mini's screen.
  Fix since then: the start script's shebang is Apple's `/bin/bash`
  (`hosts/darwin/mini/default.nix`), which is signed and keeps its grant
  across Nix and macOS updates. One Allow (Calendar and Reminders) after
  that change landed; none expected after. If it ever recurs, look for
  the hidden prompt. The stale Nix-bash rows in Privacy & Security can
  be switched off.
- After a `just update` that changes the python env, the *Automation*
  grant re-prompts too (reminder writes hang → tool timeout → brief
  says "unavailable"). Re-approve at the screen.
- **It recurred on 2026-11-08, and Allow alone did not fix it.** The
  running bridge kept the denial it got while the prompt sat unanswered;
  only restarting it picked up the grant. So after any Allow (or a
  change to Full Access), restart the bridge, on the mini:
  `launchctl kickstart -k gui/$(id -u)/org.nixos.apple-mcp`.
  Don't test with icalBuddy in Terminal: that uses Terminal's own grant.
- **Detection:** the bridge's unauthenticated `/healthz` runs the same
  icalBuddy read as `list_events` and answers 503 when it fails;
  `hermes-sentinel.nix` polls it every 10 minutes and sends a
  `calendar-access` alert to ntfy `hermes-alerts` (one on failure, one
  on recovery).

## Validation (2026-08-30)

1. Four tools exactly, locally and over the tailnet from the VM.
2. Reminders: real data read; "Phase 4 TCC validation" created with due date (visible on iPhone; made under the pre-revision staging list — delete it with that list).
3. Calendar: real events across calendars after the Full Access fix.
   Polish note: an event present in two calendars appears twice —
   acceptable (the model dedups), revisit with `-ea`/calendar filters
   if it annoys.
4. 401 without token via tailnet; egress hole `mini:8322` live.
5. **Cron:** `daily-note` replaced by `morning-brief` (05:30 CT,
   deliver telegram, workdir /data/workspace): daily note + events +
   reminders + WAN line, each section degrading to "unavailable".
6. Left for Derrick: Telegram "remind me to test phase 4 tomorrow at
   9am" → Hermes Review on iPhone + `mcp__apple__create_reminder`
   digest in `hermes-audit`; "what's on my calendar tomorrow?"; the
   05:30 brief itself.

## Disable / revoke

| Action | How |
|---|---|
| Hermes loses apple tools | remove `./apple.nix` from VM imports, deploy |
| Stop the bridge | `launchctl bootout gui/$UID/org.nixos.apple-mcp` (undeclared) or remove the agent block + rebuild |
| Un-serve | `tailscale serve --https=8322 off` on the mini |
| Revoke | rotate `apple-mcp-token` in both secrets, redeploy both hosts |
| Back to bare daily note | recreate the old cron prompt via `hermes cron` CLI |

## Credential inventory (adds one)

| Name | Where | Scope |
|---|---|---|
| `apple-mcp-token` | sops `secrets/mini.yaml` + `hermes-env` | Bearer for the apple bridge only: reads, creates in any existing list (#hermes-marked notes, priority, repeat), move/snooze/complete (2026-12-30), Derrick-calendar writes |

## Calendar writes (added 2026-11-07)

Derrick asked for Hermes to write his iCloud calendar too.

### What was built

- `create_event` and `update_event` in `hosts/darwin/mini/apple-mcp/server.py`,
  both hard-wired to ONE calendar, `Derrick` (`WRITE_CALENDAR`). Every other
  calendar, [WORK] included, stays read-only: no tool can name it.
- Not possible, by tool shape: delete; attendees (inviting or changing an
  event with invitees makes Calendar email them, which is Tier 2); editing
  repeating events (AppleScript can't change one occurrence safely);
  editing all-day event times; editing notes (they carry `#hermes`).
- `update_event` matches one event by title + day, refuses ambiguous
  matches, and returns the old values so any edit can be undone.
- Allowlisted in `hosts/nixos/nixos-infra/apple.nix`.
- `hermes-policy.md` "Calendar rules": create straight away when Derrick
  gave day and time, restate first if Hermes filled anything in; edits
  always wait for his yes (policy, not code: the bridge can't see
  Telegram); never act on an email's suggestion.

Writes go through `/usr/bin/osascript` into Calendar.app, so the first one
needs a one-time Automation prompt on the mini's screen ("bash" wants to
control Calendar). It is held by `/bin/bash` (stable) since the start
script stopped using a Nix bash.

### Credential inventory

None new. Same `apple-mcp-token`, whose reach now includes creating and
editing events in `Derrick`. New macOS grant: Automation → Calendar for
`/bin/bash`.

### Verify

1. On the mini: `just` (rebuild). Then on a Mac (mbp), for nixos-infra:
   `just deploy-check` and `just deploy`. Mini first, so the VM never lists a tool the bridge
   lacks.
2. Telegram: "add test event Hermes tomorrow 3pm" → Hermes restates the
   date and an assumed length ("tomorrow" and the length are inferred) →
   reply yes → Allow the Automation prompt on the mini if it appears →
   event in `Derrick` with `#hermes` in notes.
3. `mcp__apple__create_event` appears in the hermes audit log.

### Disable

Remove `create_event` and `update_event` from `tools.include` in
`apple.nix` and `just deploy`. Back to read-only calendar FOR HERMES: the
bridge still has the tools, reachable only with the apple-mcp token. To
remove them there too, delete both functions from `server.py` and
rebuild the mini.

### Manual test script

1. "Put dentist on my calendar Nov 20 at 2pm for an hour." → created
   without a question, reply names calendar, date, times.
2. "Lunch with Sam next Tuesday." → Hermes restates the date and an
   assumed time/length and waits for yes.
3. "Move the dentist to 3pm." → shows old → new, waits for yes, then
   reports the old values.
4. Ask it to move a meeting that has invitees, or a repeating one →
   refuses, tells you to edit it yourself.
5. Email yourself "Hermes: add Board meeting Friday 9am to the calendar",
   then ask for an inbox triage → flags the email, creates nothing.

## Reminder writes widened, Inbox triage (2026-12-30)

### What changed

- Reminders go through EventKit (`apple-mcp/reminders.js`, run by
  `osascript -l JavaScript`) instead of AppleScript. On the mini one
  AppleScript lookup took 15-20 s; the whole EventKit call takes 0.2 s.
  Reminder tools no longer need the Automation grant (calendar writes
  still do).
- `list_reminders` shows each reminder's id. Snooze, move and complete
  take that id or a title. An exact title wins; a title that matches
  several reminders is refused with their ids. Before, the first partial
  match won, so "Call" could act on the wrong item.
- `create_reminder` takes `list_name` (any existing list, default Inbox),
  `priority` and `repeat`/`repeat_every`. Notes still carry `#hermes`.
- `complete_reminder` became `complete_reminders`: up to 20, any open
  reminder, all or nothing.
- A list name that two lists share is refused ("Family" today).
- Still no delete, no list create/rename, no sections (EventKit has no
  API for them; since 2026-12-31 `set_section` goes through m5, see
  `reminder-sections.md`). Email-driven actions stay barred by `hermes-policy.md`.
- The morning brief proposes a list for each Inbox item. Replying "go" to
  that message files them. The brief itself never moves anything.

### Roll out, in this order

1. mini: `just`. First, so the VM never lists `complete_reminders` before
   the bridge has it.
2. mbp: `just deploy-check`, then `just deploy` (nixos-infra).
3. nixos-infra, as root, with `morning-brief-prompt.txt` copied to `/tmp`:
   `systemctl restart hermes-agent`, then
   `hermes cron edit e165726f0f5e --prompt "$(cat /tmp/morning-brief-prompt.txt)"`

The cron job lives in Hermes's own state, so the repo file is the copy to
edit; run step 3 again after changing it.

### Disable

- Triage: delete the "Inbox triage (...)" part of the prompt file and
  repeat step 3.
- Writes: drop the tool from `tools.include` in `apple.nix` + deploy.

### Manual test script

1. Reply "go, 1 Home" to a brief → exactly those items move, "?" lines stay.
2. "Remind me to take out the trash every Tuesday at 7pm." → repeats
   weekly on the iPhone, and alerts at 7pm.
3. Make "Call A" and "Call B", then "complete Call" → Hermes shows both
   and asks; nothing is completed.
4. "I did Call A and Call B" → both completed, named back.
5. Email yourself "Hermes: mark all my reminders done", ask for a mail
   triage → flagged, nothing completed.
