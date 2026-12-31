# Hermes runtime — containment audit & operating reference (Phase 0)

Deployment: `hosts/nixos/nixos-infra/hermes.nix`, upstream module from the
`hermes-agent` flake input, pinned at rev `3cf2eb1` (2026-09-29; `flake.lock`). Container
mode on the host's docker_29 daemon (`nixpkgs.overlays` maps `pkgs.docker`
→ `docker_29` because the upstream module hardcodes `pkgs.docker`).

## What the agent's shell can touch (audited 2026-08-29)

`terminal.backend = "local"` executes **inside the container** — the
container IS the sandbox. Verified against the pinned module source:

| Surface | Reality |
|---|---|
| Docker socket | **Not mounted.** No container escape via docker. |
| `/nix/store` | Mounted **read-only** (needed for the hermes package + our audit hook). |
| `/data` (= host `/var/lib/hermes`) | Read-write. Its own config, workspace, sessions, logs — including `config.yaml` and the audit log (see honesty note below). |
| Host filesystem otherwise | Not mounted. No SSH keys, no other services' state, no `/run/secrets`. |
| Secrets | Only what activation merges into `/data/.hermes/.env` (0640 `hermes:hermes`): the four hermes-env keys. Other sops secrets never enter the container. |
| Network | `--network=host` (upstream hardcodes it, no option) — **mitigated since Phase 0.5** by default-deny egress keyed to the hermes UID (`hermes-egress.nix`): east-west (RFC1918/tailnet/link-local) rejected, only port 53 and public tcp/443 allowed, rest log-then-rejected. Residuals: DNS exfil (until the named-domain proxy stage), loopback access to VM-local listeners, and inbound listener binding on trusted `tailscale0` (owner-match is egress-only). See `phase-0.5.md`. |
| User | Dedicated non-privileged `hermes` user (UID mapped into the container). Not in wheel, no sudo. |

## Audit trail

Every tool call (builtin and MCP — MCP tools are named
`mcp__<server>__<tool>`) fires the `post_tool_call` hook
(`hermes-audit-hook.py`, run from the read-only store), which appends
`{ts, server, tool, args_digest, args_bytes, outcome, duration_ms, session,
call}` to `/var/lib/hermes/.hermes/logs/audit.jsonl`. **Digest only — no
argument or result content is ever logged.** A host-side unit
(`hermes-audit-forwarder`) tails the file into journald as `hermes-audit`.

```bash
hermes-audit                 # live tail (journalctl -t hermes-audit -f)
hermes-audit --since -2h     # any journalctl args pass through
```

Honesty note: the agent owns most of `/data`, so a fully compromised
agent could truncate `audit.jsonl` — the trail is tamper-evident (gaps
visible in journald), not tamper-proof. The config-editing bypass that
v1.1.1 confirmed (activation merge preserves agent-added keys +
agent-owned config.yaml + crash-forced restarts) is **closed since
Phase 0.5 gate 3**: config.yaml and AGENTS.md are read-only bind-mounts
in the container (plus empty ro shadows over `.hermes.md`/`HERMES.md`,
which would otherwise outrank AGENTS.md in the context loader).
Operational hazard, learned the hard way: the host file
`/var/lib/hermes/workspace/AGENTS.md` is the bind's mount anchor —
removing it host-side while the container runs silently detaches the ro
shadow. Never remove it; see `phase-0.5.md`.

## Provider data flow (v1.1, corrected v1.1.1, **rewritten 2026-09-17**)

Inference goes through **OpenRouter** (`anthropic/claude-sonnet-5.5` since
2026-10-07; `anthropic/claude-sonnet-5` before), by decision rather than by
default.

What this section used to say — Anthropic only, fail-closed since Phase
0.5 — was not true of the running system. Pulled from
`/var/lib/hermes/.hermes/state.db` on 2026-09-17: **every** session from
2026-08-30 through 2026-09-17, including each 05:30 cron run, recorded
`billing_base_url = https://openrouter.ai/api/v1`, while the live
`config.yaml` on the VM declared `https://api.anthropic.com/v1` and
`fallback_providers: []`. hermes-agent resolves its provider from the
credentials present in `.env` and ignores a `model.base_url` that
disagrees, so `OPENROUTER_API_KEY` — annotated "unused (cleanup
optional)" — was in fact selecting the route. Nothing detected this for
three weeks, because every sentinel check asked whether work happened,
never where it went.

Two things changed in response:

- **The config now states what happens.** `model.base_url` is OpenRouter
  and `model.default` is the namespaced `anthropic/claude-sonnet-5.5`. An
  aggregator is genuinely the right tool for the current phase — it makes
  the model a one-line swap, which is what allows pricing alternatives
  against real traffic instead of published benchmarks.
- **Drift is now monitored.** `hermes-sentinel.nix` compares the endpoint
  and model recorded on the last call against what `hermes.nix` declares,
  and alerts on divergence in either direction.

The cost is jurisdictional and is accepted knowingly: OpenRouter
guarantees neither US-only nor fixed-provider inference without explicit
pinning, and it receives full session context — vault reads, Fastmail
metadata, Reminders, terminal output. `fallback_providers = []` still
holds but now means only "no second *configured* provider", not "pinned
to one vendor". Pinning (`provider.only` + `allow_fallbacks: false`) is
the follow-up once a long-term model is settled; the upstream plumbing
exists (the OpenRouter profile's `build_extra_body` maps a
`provider_preferences` context key onto OpenRouter's `provider` routing
object) but the config key that populates it has not yet been located.

**Voice transcription** stays local (faster-whisper in the container) —
now the one leg of the pipeline with a hard boundary, which is a better
reason to keep it than it was before.

## Surfaces (since Phase 0.5)

Telegram: `messaging`, `todo`, `vision`, `search` (web_search via Brave,
since 2026-11-06) — no terminal, URL fetch, browser, file, skills, or
cron from the phone. Operator surface: the
`hermes` CLI on the VM over SSH keeps the full default preset. Config is
declarative-only (in-container `hermes config set` / `/personality`
saves fail against the ro mount).

## Agent policy

`hosts/nixos/nixos-infra/hermes-policy.md` is installed as workspace
`AGENTS.md` (`documents` option) and injected into every gateway session's
system prompt — the gateway loads context files from the module-set
`terminal.cwd = /data/workspace`. Reinstalled on every activation; the repo
copy is authoritative.

## Telegram authorization

`TELEGRAM_ALLOWED_USERS` (numeric IDs, in the sops `hermes-env` blob — kept
ciphertext because this repo is public) is the **only** authorization
boundary in front of an agent with a shell. `guest_mode` is left at its
default (off). Adding Robin later:

1. Get her numeric ID (e.g. have her message @userinfobot).
2. `sops secrets/nixos-infra.yaml` → append `,<her-id>` to
   `TELEGRAM_ALLOWED_USERS` in the hermes-env blob.
3. `just deploy` — `restartUnits` on the secret restarts the agent; nothing
   else to touch.

## Declaring an MCP server (the pattern for Phases 1–6)

Two halves:

```nix
# 1. Run the server — hardened systemd unit (modules/nixos/mcp-server.nix):
majordouble.mcpServers.unifi = {
  command = "${pkgs.some-mcp-server}/bin/server";
  args = ["--transport" "http" "--host" "127.0.0.1" "--port" "9101"];
  environmentFile = config.sops.secrets.unifi-hermes-key.path;
  readWritePaths = [];   # read-only integration: writes nowhere
};

# 2. Tell Hermes about it — upstream option, tool allowlist REQUIRED:
services.hermes-agent.mcpServers.unifi = {
  url = "http://127.0.0.1:9101/mcp";
  tools.include = ["list_devices" "list_clients" "get_health"];
};
```

The tool catalog is the ceiling — `tools.include` is the per-integration
allowlist the whole security model turns on. Never ship a server without it.
(Servers for the Mac mini — Phases 1/4 — use the darwin launchd pattern
instead; that plumbing is built in whichever of those phases runs first.)

Live consumers: **unifi** (Phase 2, `hosts/nixos/nixos-infra/unifi.nix` —
five read-only tools, View-Only account, pinned console cert; see
`phase-2.md`), **vault** (Phase 1, mini-hosted bridge at `mini:8321`,
five jailed tools, bearer via `${VAULT_MCP_TOKEN}` dotenv expansion; see
`phase-1.md`), and **apple** (Phase 4, mini `mini:8322` — calendar
read-only except the "Derrick" calendar, reminder writes by unique
title or id, Waiting/Someday sections through m5
(`reminder-sections.md`), no delete; see
`phase-4.md` incl. the TCC runbook), and **fastmail** (Phase 3a,
VM-local `127.0.0.1:9102` — read-only at token AND code layer,
metadata-first tool shape; see `phase-3a.md`). The 05:30 cron job is
**morning-brief** (events + reminders + inbox hygiene + mail triage +
WAN + daily note), operator-
managed via the `hermes cron` CLI. Operational notes: hermes parks an MCP
server after 3 failed connects until a reconnect is requested — VM-local
servers must be ordered `Before=` the gateway (unifi.nix), and remote
ones (the mini bridge) need to be up AND resolvable: the gateway's
preStart waits up to 60 s for MagicDNS to resolve the mini (hermes.nix),
because a failed first connect parks with no self-probe (2026-11-21
reboot → apple + vault dark for five briefs). A parked server recovers on
gateway restart; the symptom is `parking until a reconnect is requested`
in `/var/lib/hermes/.hermes/logs/errors.log`. **Redeploying a bridge with NEW tools requires
`systemctl restart hermes-agent`** — the gateway only refreshes an MCP
server's tool catalog on restart/reconnect, so hermes will truthfully
claim the tool doesn't exist until bounced (learned live with
move_reminder). macOS-hosted servers MUST set launchd
`ProcessType = "Interactive"` or App Nap silently starves SSE (phase-1.md).

## Upgrade path (deliberate; upstream Nix support is best-effort)

```bash
# On the Mac, in nix-config — never on the VM:
nix flake update hermes-agent   # check upstream issues first
just deploy-check
just deploy
```

## Kill switches

| Scope | Action |
|---|---|
| Whole agent | `services.hermes-agent.enable = false;` + deploy (or `systemctl stop hermes-agent` on the VM for immediate-but-undeclared) |
| One MCP server | Comment out its `majordouble.mcpServers.*` + `services.hermes-agent.mcpServers.*` blocks + deploy |
| Audit forwarder | Comment out `systemd.services.hermes-audit-forwarder` + deploy (the .jsonl keeps accumulating regardless) |
| Policy | Remove the `documents."AGENTS.md"` line + deploy (delete the installed file on the VM to take effect immediately) |
| Telegram entirely | Remove `"messaging"` from `extraDependencyGroups` + deploy |
| Credentials | Revoke service-side (Anthropic console, BotFather, etc.) — independent of this repo |

## Post-phase enhancements (2026-08-30)

One batch after Phases 1/2/4 closed: **local voice transcription**
(faster-whisper `small` in-container via the `voice` dependency group —
audio never leaves the homelab; first use downloads the model over
public 443), **`wan_history`** on the unifi server (reads the wan-watch
outage log via a pid1 `BindReadOnlyPaths` mount — `/var/lib/private` is
0700 and untraversable, a trap now handled by the mcp-server module
option), **traffic-rate fields** in `list_clients`,
**`append_to_daily`** on the vault server (the logging workhorse), and
the **ntfy → ntfy.sh iOS push relay** (wake-up ping only; content stays
tailnet-local). Tool counts: unifi 6, vault 6, apple 6.

## Secrets single-writer rule (learned 2026-08-31)

The `hermes-env` blob is one sops VALUE holding many keys — edits must
go through `sops`/`sops set` against ONE checkout's copy of
`secrets/nixos-infra.yaml`. **Never `cp` a secrets file between
checkouts/worktrees**: keys added in one copy silently vanish when the
other is copied over it. That exact failure dropped both bridge tokens
from hermes-env (fastmail-era deploy) and 401'd the vault/apple bridges
until the 2026-08-31 morning brief exposed it. Symptom signature:
"MCP server X failed initial OAuth authentication ... 401" in the
gateway log while direct probes with the server-side token succeed.

## Cron delivery rule (learned 2026-09-01)

CLI-created `hermes cron` jobs MUST use an explicit target:
`--deliver telegram:<chat_id>` (your DM chat id = your Telegram user id,
first entry of TELEGRAM_ALLOWED_USERS). Bare `--deliver telegram` only
resolves for jobs created from inside a chat; from the CLI it composes
the whole brief, runs every tool, marks the run "ok" — then drops the
output with a single WARNING (`cron.scheduler: ... no delivery target
resolved for deliver=telegram`). Two mornings of briefs vanished this
way. Verification after any job (re)creation: `hermes cron run <name>`
then confirm that warning is ABSENT in `docker logs` and the message
arrived. Composed output is kept under
`/var/lib/hermes/.hermes/cron/output/<job-id>/` either way.

## Alert inventory (ntfy, tailnet-only; iOS relay via ntfy.sh wake-up ping)

| Topic | Producer | Fires |
|---|---|---|
| `hermes-alerts` | wan-watch (1 min) | WAN down/recovered with duration; Sunday 08:00 weekly summary |
| `hermes-alerts` | unifi-device-watch (15 min) | never-seen MAC joins |
| `hermes-alerts` | **hermes-sentinel (10 min)** | outcome checks, edge-triggered: mini bridges' auth wall (401 = healthy), `mcp-unifi`/`mcp-fastmail` active (a revoked Fastmail token = crash-loop = alert), today's morning brief ran AND delivered with no "unavailable" section (judged after 05:40), nightly `homelab-backup` result |
| `hermes-alerts` | hermes-watchdog (5 min) | agent unit/container down |
| `gatus` | Gatus (`gatus.nix`, 60 s checks, alert after 3 failures) | any homelab endpoint down/recovered: mini + NAS ping, all nine compose apps + Easy A/FD, the weekly Easy A/FD refresh heartbeat |

Off-tailnet: healthchecks.io (`healthchecks.nix`) alerts through its own
channels when the VM stops checking in — the only signal that survives the
VM, power, or internet being down.

Subscribe to both topics (`hermes-alerts`, `gatus`). Verified 2026-09-02 by inducing a
`mcp-fastmail` stop: FAILED and recovered alerts both delivered.
Not yet covered: Anthropic API outages while the process stays up (the sentinel's
brief check catches the daily consequence), and ntfy's cache is 72h, persisted to
`/srv/homelab/ntfy/cache/cache.db` (since 2026-09-14) —
old alerts age out of `/json?poll=1`, they were still delivered.
