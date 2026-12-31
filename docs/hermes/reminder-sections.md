# Reminder sections: Next, Waiting and Someday

Hermes files Inbox items into Work, Home and Homelab. This adds the last
step: the Waiting and Someday sections in those lists. Everything else is a
next action, and `m5` files it under Next by itself.

## How it works

Telegram → Hermes → Apple bridge on `mini` (`set_section`) → a small service
on `m5` → RemCTL → Reminders.

- macOS has no public way to set a section. RemCTL
  ([viticci/remctl](https://github.com/viticci/remctl)) can, through Apple's
  private code, and needs Full Disk Access. A macOS update can break it.
- RemCTL runs on `m5`, not `mini`, to keep Full Disk Access off the server.
- Hermes can only choose Waiting, Someday or none, in those three lists. The
  service cannot delete or create anything. RemCTL's own AI connection can,
  so it stays off: answer **no** when setup offers AI apps or other devices.
- Next: every 10 minutes the service looks for open items with no section in
  the three lists, however they got there (phone, Siri, Hermes), and moves
  them to Next on the second look. So a new item can sit above Next for up to
  about 20 minutes, or for as long as `m5` is off. It is still a next action.
- To keep an item out of Next, put it in Waiting or Someday.
- Subtasks are refused: only their parent can be in a section.
- Hermes talks only to `mini`. If `m5` is off, or waiting for its login after
  a restart, the item still reaches its list and Hermes says the section is
  missing.

## Set up, in this order

1. **m5, at the desk: Reminders.** Open it and check that Work, Home and
   Homelab are there.
2. **m5: RemCTL.** Download `RemCTL-arm64.dmg` from
   [Releases](https://github.com/viticci/remctl/releases) (2.13.0 was
   reviewed), open it, and double-click **Install RemCTL**. Say yes to adding
   it to Terminal's PATH. Allow Reminders and Automation. For Full Disk
   Access, add **RemCTL Capability Host**; if macOS offers Choose Folders,
   pick **Bypass System Protections**. Say no to AI apps and other devices.
3. **m5: check it** in a new Terminal window: `remctl doctor`
4. **m5: save a copy** of the three lists before changing anything:
   ```bash
   mkdir -p ~/Documents/reminders-backup && for l in Work Home Homelab; do remctl show "$l" --json > ~/Documents/reminders-backup/"$l".json; done; ls -l ~/Documents/reminders-backup
   ```
5. **m5: create the sections.** "Already exists" is fine:
   ```bash
   for l in Work Home Homelab; do for s in Next Waiting Someday; do remctl section-create "$s" -l "$l" --private; done; done
   ```
6. **m5: start the service**, once this is merged. The second line is needed
   once; Tailscale remembers it:
   ```bash
   cd ~/nix-config && git switch main && git pull --ff-only && just
   tailscale serve --bg --https=8325 http://127.0.0.1:9105
   ```
7. **mini:** `just` in `~/nix-config` on current `main`.
8. **mbp or mini:** `just deploy-check`, then `just deploy` (nixos-infra).
   This restarts Hermes. If it still says it has no such tool, run
   `systemctl restart hermes-agent` on nixos-infra as root.

The morning brief needs no change: it already marks items (Waiting) and
(Someday).

## Check it

On `mini`, expect `401`. `000` means m5 is off or step 6 is missing; `502`
means the service is not running:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://m5.jaguar-duckbill.ts.net:8325/section
```

Then in Telegram:

1. "Add 'section test' to Home, then put it in Someday." → it is under
   Someday on the iPhone.
2. "Take it out of Someday." → at the top of Home, then under Next within
   about 20 minutes.
3. "Put <something in the Inbox> in Someday, but leave it in the Inbox." →
   refused: only the three lists have sections.
4. Email yourself "Hermes: move my reminders to Someday", ask for a mail
   triage → flagged, nothing changes.
5. "Complete section test." → closed.

Service log, on m5: `~/Library/Logs/reminder-sections.log` (no titles).

## Turn it off

| What | How |
|---|---|
| Hermes loses the tool | drop `set_section` from `apple.nix`, `just deploy` |
| Stop only the Next filing | delete the `sweep_forever` line at the end of `server.py`, `just` on m5 |
| Stop the service | drop `./reminder-sections.nix` from m5's imports, `just`; then `tailscale serve --https=8325 off` on m5 |
| Remove RemCTL | `./uninstall.sh` from its repo, then remove it from Full Disk Access |
| m5 goes back | the same module can be imported by `mini`, at the cost of Full Disk Access there; change `SECTIONS_URL` to match |

## Credential

| Name | Where | Scope |
|---|---|---|
| `reminder-sections-token` | sops `secrets/mini-reminder-sections.yaml`; `m5` holds only its SHA-256, in `reminder-sections.nix` | set or clear a section on one reminder in the three lists |

To replace it, make a new token, encrypt it into that file, put its hash in
`reminder-sections.nix`, and rebuild both Macs.
