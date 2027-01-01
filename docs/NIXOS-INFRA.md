# nixos-infra — architecture & disaster-recovery runbook

The `nixos-infra` VM (Proxmox guest on the HP mini PC; tailnet
`nixos-infra-1`, 100.98.163.36, LAN 192.168.1.216) is managed by this
repo: `hosts/nixos/nixos-infra/`. `/etc/nixos` on the VM is just a
pointer README — **this repo is authoritative**. Deploy from the Mac
with `just deploy` (see [Deploying](#deploying)). The Proxmox host itself
is documented in [HP-MINI.md](HP-MINI.md).

> Migrated 2026-07-26 from the channel-based `hodgesd/homelab` repo
> (now archived). Pre-flake config preserved on the VM at
> `/etc/nixos.pre-flake.bak` until cleanup.

## Architecture

**Host services (NixOS modules in `hosts/nixos/nixos-infra/`):**

| Unit | Module | What | When |
|---|---|---|---|
| `easy-afd` | `easy-afd.nix` | Easy A/FD (gunicorn :8000, tailnet-only via firewall) | always |
| `nginx` | `proxy.nix`, `bj-drill.nix` | TLS front for **https://afd.hdgs.me** (proxy to :8000) and **https://21.hdgs.me** (blackjack drill, static files from the Nix store); LE certs, DNS-01 via Cloudflare | always |
| `easy-afd-telegram` | `easy-afd.nix` | Telegram bot: an airport ident in, the text brief and PNG card back (`scripts/telegram_brief.py`); outbound only. Secret in `secrets/easy-afd-telegram.yaml` | always (when enabled) |
| `easy-afd-refresh` | `easy-afd.nix` | Rebuilds NASR, the d-TPP chart index, OurAirports and openAIP data; reloads the app; Gatus heartbeat on success; retries twice, then pages via `notify-failure@` | nightly (00:00–01:00) |
| `homelab-backup` | `backup.nix` | Mirror /srv/homelab + secrets → NAS `backups` share | nightly 03:30 |
| `mnt-data.automount` | `storage.nix` | `//192.168.1.142/Data` at /mnt/data (MeTube downloads) | on access |
| `compose-homelab` | `homelab-stack.nix` | Deploys `stacks/homelab/docker-compose.yml` → `docker compose up -d` | on change |
| `late-network-repair` | `late-network.nix` | Restarts apps cut off by a sidecar restart, retries the NAS mount, and moves MeTube back onto it | every minute |
| `acme-afd.hdgs.me`, `acme-21.hdgs.me` timers | `proxy.nix`, `bj-drill.nix` | Cert renewal | automatic |
| `hermes-agent` | `hermes.nix` | NousResearch Hermes agent (Claude via Anthropic API): Telegram bot + host `hermes` CLI, container mode on the host docker daemon | always |
| `hermes-watchdog` | `hermes.nix` | Checks hermes unit + container, alerts via ntfy (`hermes-alerts` topic) | every 5 min |
| `gatus` | `gatus.nix` | Monitoring + status page (:8080, tailnet-only): pings mini + NAS, polls all eight compose apps + Easy A/FD (liveness and data currency) + the blackjack drill, heartbeat for the nightly refresh; alerts via ntfy (`gatus` topic). HTTPS via the `ts-status` sidecar → **https://status.jaguar-duckbill.ts.net** | always |
| `hn-summaries` | `hn-summaries.nix` | Shared Hacker News discussion summaries for the Macs' daily_news plugin (:8090, tailnet-only): SQLite cache → HN Companion → one OpenRouter call per story, daily cap, cost ledger in the journal. See [docs/HN-SUMMARIES.md](HN-SUMMARIES.md) | always |
| `hn-summaries-warm` | `hn-summaries.nix` | Summarises the current HN front page into that cache so Mac refreshes are cache hits | every 30 min |
| `hn-summaries-lobsters` | `hn-summaries.nix` | Has m5's Qwen4 summarise new Lobste.rs and news-section articles into the same cache; skipped when m5 is off or busy | 4× a day |
| `bball` | `bball.nix` | Local basketball games as text for the iPhone Shortcuts "Local games" (`/today`) and "Ask Hoops" (`/week`) (:8092, tailnet-only): runs the pinned SwiftBar plugin, keeps each answer 10 min | always |
| `notify-failure@<unit>` | `gatus.nix` | `OnFailure=` target: pages ntfy (`gatus` topic) with the failed unit's last error lines. Used by `easy-afd-refresh` | when a unit that opts in fails |
| `hc-heartbeat` | `healthchecks.nix` | Checks in with healthchecks.io (off-site dead-man for this VM) | every 5 min |
| `hc-ntfy` | `healthchecks.nix` | Checks in with a second healthchecks.io check only while ntfy's `/v1/health` is healthy (alerts when the alerter is down) | every 5 min |
| (user `agent`) | `agent-workbench.nix` | Agent workbench: herdr multiplexer + OpenCode + pi for the unprivileged `agent` user. Tailscale SSH only, no listeners, one credit-limited OpenRouter key. See [Agent workbench](#agent-workbench-agent-workbenchnix) | on demand |

Shared server baseline (tailscale from locked unstable, docker_29,
openssh with LAN key, firewall trusting only `tailscale0`, Cachix
substituter) lives in `hosts/common/nixos-common.nix`.

**Docker estate (`stacks/homelab/docker-compose.yml` — authoritative;
deployed to /srv/homelab on every switch):** each app pairs with a
`ts-<name>` Tailscale sidecar (hostname = tailnet name, HTTPS via
`TS_SERVE_CONFIG` proxying 443 → app port). Apps: actual-budget
(`budget`), ntfy, adguardhome (`adguard`),
homepage, librespeed, metube, changedetection (`changes`; plus a
ports-less `sockpuppetbrowser` Chrome container it talks to over the
compose network), stirling-pdf (`pdf`). All reachable at
`https://<name>.jaguar-duckbill.ts.net`. Images are pinned as
`repo:tag@sha256:…` — the digest decides what runs, the tag is there so
Renovate can read the version.

Sidecars whose serve.json is nix-rendered (`changes`, `pdf`,
`status`) are declared in `homelab.sidecars` (`sidecars.nix`, entries in
`homelab-stack.nix` and `gatus.nix`); each declaration also yields the
Gatus check. Adding an app is: compose services + one `homelab.sidecars`
entry + deploy. Removing is the reverse plus deleting `/srv/homelab/<app>`
and `/srv/homelab/ts-<name>` and the node in the Tailscale admin console.
The six older sidecars still carry hand-made serve.json under
`/srv/homelab/ts-<name>/config`.

Homepage's own config (`/srv/homelab/homepage/config`) is runtime state,
not in this repo. Update it by hand when an app is added or retired.

Per-app notes:

- **changedetection** (added 2026-09-06): deliberately NOT the nixpkgs
  `services.changedetection-io` module — it shipped 0.51.3, predating the
  0.55.6 SSRF fix, and its playwright support pulled an unpinned,
  deprecated browserless/chrome image. Compose gets the current release
  and lands the datastore under /srv/homelab for the nightly backup.
  Chrome (`sockpuppetbrowser`) is reachable only over the compose network.
- **stirling-pdf** (added 2026-09-09): standard variant (OCR + office
  conversion). Login is switched OFF in compose because the tailnet is
  the boundary — the 2.x image ships with login ON and a default
  admin/stirling password. Files are processed in memory and not kept;
  /srv/homelab/stirling-pdf holds only tessdata/configs/logs, nothing
  precious, but it is under /srv/homelab so the backup mirrors it anyway.
- **drawio** (2026-09-09 → retired 2026-10-14): replaced by the
  draw.io Desktop cask on the workstation Macs. The editor runs entirely
  client-side, so the container was a JVM + sidecar serving static files,
  and it loaded slower than the local app. Lives in git history.

**Image updates (Renovate):** self-hosted in `.github/workflows/renovate.yaml`,
rules in `renovate.json` at the repo root. Every Monday it opens ONE grouped PR ("homelab images") with all
minor/patch/digest bumps and their release notes; major versions only get
a PR after you tick them on the Dependency Dashboard issue. Merging does
not deploy anything. Weekly routine: read the PR → merge → `git pull` →
`just deploy-check` → `just deploy` → watch Gatus. Rollback: `git revert`
the merge, `just deploy`. Snapshot the VM first for a major bump of a
stateful service (actual, adguard, changedetection, ntfy), and delete the
snapshot once verified (old ones fill the host's disk, see
[HP-MINI.md](HP-MINI.md#storage)). Disable: delete
`.github/workflows/renovate.yaml` (and the `RENOVATE_TOKEN` secret).

**Monitoring (Gatus, on this host):** `gatus.nix` — native `services.gatus`,
monitors declared in Nix, SQLite history under `/var/lib/gatus`, dashboard
at **https://status.jaguar-duckbill.ts.net** through the `ts-status`
sidecar. Pings the mini and the NAS and polls all eight compose apps and Easy A/FD by their
tailnet/public names. The afd/21 and librespeed checks also fail with under a
week left on the TLS cert, and `hdgs.me-domain` with under a week left on
the domain registration (WHOIS); a failed ACME renewal pages nothing itself.
Alerts go to ntfy topic `gatus` after 3 consecutive failures, resolved after
2 successes. Uptime Kuma (2026-08 → 2026-09-06, on the mini) was replaced
after a side-by-side trial; `docs/GATUS-EVAL.md` has the mapping and the
reasons.

**Easy A/FD data freshness** is watched three ways, because in September
2026 it was watched one way and that way failed: the FAA changed a file
layout, every weekly refresh failed from 09-07, and nothing said so until
someone looked at the site on 10-09. The liveness poll saw HTTP 200; the
192 h heartbeat needed three missed windows to page and restarted its
clock whenever Gatus restarted.

| Signal | Catches | Pages after |
|---|---|---|
| `notify-failure@easy-afd-refresh` (`OnFailure=`) | A refresh that ran and failed, with the error text | 3 attempts, ~45 min |
| `easy-afd-data` (Gatus, `/healthz` body: `nasr_cycle_current`, `dtpp_cycle_current`) | Data that is stale whatever the refresh claims | 3 h |
| `easy-afd-refresh` heartbeat (Gatus, 36 h) | A refresh that never ran at all | 36 h (a Gatus restart restarts the window) |

The refresh runs nightly rather than weekly so the middle row means
something: on changeover day the flags are false from local midnight until
the run lands, about an hour. When a failure pages: `journalctl -u
easy-afd-refresh`, fix, then `systemctl reset-failed easy-afd-refresh &&
systemctl start easy-afd-refresh` — the reset is needed because the retry
limit that delays the page also refuses a manual start. The app repo adds a
fourth signal off this box: a daily GitHub Actions canary that parses the
live FAA files, including the next cycle's, and opens an issue.

Things Gatus here cannot do, handled separately:

- **See this VM die.** Gatus and ntfy both live on the VM. `healthchecks.nix`
  checks in with healthchecks.io every 5 min; if the check-ins stop (VM,
  power, or internet down), healthchecks.io alerts through its own channels.
  Period 5 min, grace 5 min → ~10 min to alert.
- **See ntfy die.** Gatus alerts *through* ntfy, so a dead ntfy is silent.
  `hc-ntfy` pings a second healthchecks.io check only while ntfy's
  `/v1/health` (via its tailnet name) says healthy. Period 5 min, grace
  10 min, so a deploy's container recreate doesn't page.
- **See a backup fail.** `homelab-backup` ran and failed unnoticed every
  night 2026-09-15 → 09-25. It now pings a third healthchecks.io check
  (`HC_BACKUP_PING_URL`) at the end of a successful run and its `/fail`
  endpoint when a run dies. Period 1 day, grace 26 h: a crash alerts the
  same night, a run that never starts alerts once a night is missed.
  Disable: drop the `EnvironmentFile` line and the `hc` calls in
  `backup.nix`, then pause the check on healthchecks.io.
- **Route to the sidecar directly.** Gatus is native, so `ts-status` reaches
  it over the compose bridge, which the firewall does not trust; `gatus.nix`
  adds one iptables rule for TCP 8080 from Docker's range. The LAN stays
  blocked.

`hermes-watchdog` (in `hermes.nix`) checks the Hermes unit + container
every 5 min with an edge-triggered ntfy alert. It won't catch a Telegram
poller wedged inside a healthy container — that would need a heartbeat into
a Gatus external endpoint (future work).

**DNS:** `hdgs.me` on Cloudflare (moved from Hover 2026-07-25). `afd` and `21` A
→ 100.98.163.36 (DNS-only; public names, tailnet-only reachability).
Email = Fastmail (MX/SPF/DKIM/DMARC). API token (zone-scoped, DNS edit)
in the `cloudflare-acme-env` secret for ACME + automation.

### Agent workbench (`agent-workbench.nix`)

An always-on desk for terminal coding agents, owned by the unprivileged
`agent` user (no wheel / docker / hermes — the boundary that makes a
prompt-free agent acceptable on this shared box). Packages come from the
`llm-agents` flake input (numtide, daily-updated, own binary cache).

- **herdr** — tmux-style multiplexer built for agents: background server,
  agent-state sidebar, layout restore and agent resume after a restart.
  Unix socket only; nothing listens on the network.
- **OpenCode** — daily driver. Permission rails seeded on (`edit` and
  unknown commands ask; `rm`, `git push`, `sudo` denied; the plan agent is
  read-only), `share` disabled, autoupdate off. Model roles (same mapping
  as the mbp's user config): `plan` thinks on Sonnet 5, `build`/`general`
  edit on GLM-5.3, `explore`/`scout` and `small_model` read on DeepSeek
  V4.1 Flash — Tab flips plan/build, `/models` overrides one session.
- **pi** — minimal harness with no permission prompts by design: for
  cheap short tasks, scripted runs (`pi -p`), weak or local models, and
  read-only exploration (`pi --tools read,grep,find,ls`).

Use: `ssh -t agent@nixos-infra-1 herdr` (Tailscale SSH), type `opencode`
or `pi` in a pane, `ctrl+b q` to detach; the same command reattaches and
`herdr server stop` ends the desk. Both agents use one workbench-only
OpenRouter key (sops `workbench-env`, credit-limited at OpenRouter) that
wrapper scripts load into the agent's process only. The three config
files are seeded once and then belong to the user — a redeploy does not
touch an existing copy. Re-seed as `agent` with
`cp /etc/agent-workbench/opencode.json ~/.config/opencode/` (the /etc
copies are what nix would write). `/home/agent` is not backed up.
Update path: `nix flake update llm-agents` → `just deploy-check` →
`just deploy`.

From a Mac: the workstation Macs (mbp, air — not the mini) install herdr as
a client (`hosts/common/darwin/agent-workbench-client.nix`, same
`llm-agents` lock, so client and server versions match). `herdr --remote
workbench` shows this desk in a local terminal; `workbench` is an ssh alias
for user `agent` on nixos-infra-1 (`home/modules/services/ssh.nix`), and
Tailscale SSH does the authentication. The tailnet rule for `agent` is in
check mode, so if `--remote` stalls run `ssh workbench true` and finish the
browser check first. pi is VM-only on purpose: it has no permission prompts,
and on a Mac it would run as the admin user with the sops age key and SSH
keys in reach — use it through the remote desk.

## Deploying

From the Mac (repo on `main`):

```bash
just deploy-check   # dry-activate: show what would change
just deploy         # eval local → copy drvs → build on VM → activate
```

The recipe activates inside a transient systemd unit so a tailscaled
restart mid-switch can't kill the activation. Rollback:
`sudo nixos-rebuild switch --rollback` on the VM, or pick the previous
generation in the systemd-boot menu (Proxmox console).

DR fallback when the Mac is unavailable — on the VM:

```bash
git clone https://github.com/hodgesd/nix-config && cd nix-config
sudo nixos-rebuild switch --flake .#nixos-infra
```

`just switch-nixos` in the checkout does the same.

If the tailnet is down, LAN SSH (`hodgesd@192.168.1.216`) is the
break-glass path. It is key-only and independent of Tailscale. The
Proxmox console on hp-mini is the last resort.

## Secrets (sops-nix)

Encrypted in `secrets/nixos-infra.yaml` (safe to commit — ciphertext).
Recipients in `.sops.yaml`: the Mac editing key
(`~/.config/sops/age/keys.txt`, **backed up in Apple Passwords** as
"sops age key — nix-config") and the VM's SSH host key. At activation,
sops-nix decrypts into tmpfs at `/run/secrets/`; decryption failure
aborts activation *before* any service restarts.

| Secret | Consumers |
|---|---|
| `easy-afd-env` | easy-afd, refresh (OPENAIP_API_KEY, AUTOROUTER_*, FAA_NMS_*, GATUS_REFRESH_PUSH_URL/TOKEN) |
| `easy-afd-telegram-env` | easy-afd-telegram (TELEGRAM_BOT_TOKEN, TELEGRAM_ALLOWED_CHATS, optional ANTHROPIC_API_KEY). Lives in its own file, `secrets/easy-afd-telegram.yaml` (same recipients) |
| `healthchecks-env` | hc-heartbeat (HC_PING_URL), hc-ntfy (HC_NTFY_PING_URL), homelab-backup (HC_BACKUP_PING_URL) — each healthchecks.io ping URL is a credential |
| `cloudflare-acme-env` | ACME (CLOUDFLARE_DNS_API_TOKEN + propagation tuning) |
| `nas-backup-credentials` | /mnt/data mount + backup script (SMB user `nixos-backup`) |
| `homelab-env` | compose interpolation (TS_AUTHKEY for sidecars) |
| `hermes-env` | hermes-agent (ANTHROPIC_API_KEY, TELEGRAM_BOT_TOKEN, Telegram user-ID allowlist — kept in ciphertext because the repo is public) |
| `unifi-hermes-key` | mcp-unifi (read-only UniFi API key) |
| `fastmail-hermes-ro-token` | mcp-fastmail (read-only JMAP token) |
| `gatus-env` | gatus (GATUS_NTFY_TOPIC, GATUS_REFRESH_TOKEN — the same token sits in `easy-afd-env` so the refresh can push its heartbeat) |
| `workbench-env` | `pi` / `opencode` wrappers (OPENROUTER_API_KEY — workbench-only key with a credit limit; owner `agent`, 0400, re-read on every launch so no restartUnits) |
| `hodgesd-password` | `hashedPasswordFile` (seeds login on fresh installs) |

Edit: `sops secrets/nixos-infra.yaml` (opens your editor decrypted,
re-encrypts on save), then `just deploy`.

**Host-key rotation:** if the VM is reinstalled, its host key changes →
`ssh-keyscan -t ed25519 <vm> | ssh-to-age`, update `.sops.yaml`, run
`sops updatekeys secrets/nixos-infra.yaml`, deploy.

## Backups (3 layers)

1. **Nightly file mirror** (`homelab-backup`, 03:30): /srv/homelab
   (minus `metube/downloads` — lives on NAS directly), hermes state
   `/var/lib/hermes`, plus a break-glass plaintext copy of the sops
   secrets → `//192.168.1.142/backups/nixos-infra/`. Containers paused
   seconds for SQLite consistency. (`/etc/nixos` is no longer mirrored —
   config lives in this repo on GitHub.) Reports to healthchecks.io
   (`HC_BACKUP_PING_URL`, success + `/fail`); see Monitoring above.
2. **NAS snapshots**: `backups` share daily 05:00, keep 64 (~2 months).
   Restore a file = browse the snapshot in UniFi Drive.
3. **Proxmox vzdump** (Sundays 04:30, mode=snapshot → NAS share
   `VMBackups`, keep 4): whole-VM archive. Set up 2026-11-29; this page
   claimed it before then, but no job existed. Nothing alerts if it fails
   — see [HP-MINI.md](HP-MINI.md#backups). Guest agent enabled in NixOS
   (`services.qemuGuest.enable`); tick "QEMU Guest Agent" in VM Options.
   Restore = pick archive → Restore → boot.

**Deliberately NOT backed up:** `/var/lib/easy-afd` (refresh scripts
rebuild it; `alternates.pickle` is pandas-version-coupled — NEVER copy
between machines), `/mnt/data/Videos/MeTube` (regenerable media), and
`/home/agent` (agent workbench: repos live in git, sessions are
disposable).

## Restore drills

- **One file:** UniFi Drive → Backups share → snapshot browser.
- **Whole VM:** Proxmox → storage → Backups → newest archive → Restore
  (same or new VMID) → boot. Verify /healthz + docker ps. Note: a
  restored VM keeps its host key, so sops still decrypts.
- **From scratch (no vzdump):** install NixOS 26.05 (the flake's release;
  `system.stateVersion` stays "25.11" — never bump it) → clone this repo →
  **rotate the sops host key** (see above; needs the Mac age key, or
  restore secrets from the NAS `nixos-infra/secrets/` plaintext mirror)
  → copy `hardware-configuration.nix` from the new install into
  `hosts/nixos/nixos-infra/` if disk UUIDs changed →
  `sudo nixos-rebuild switch --flake .#nixos-infra` → restore
  /srv/homelab from NAS mirror (compose comes up via `compose-homelab`)
  → rsync app source from dev Mac (`deploy.sh` in the gvii_afd repo) →
  run refresh scripts. Tailscale: `tailscale up --ssh` and re-auth;
  sidecars re-auth via TS_AUTHKEY (mint a new one if expired, update the
  `homelab-env` secret).
- **changedetection.io:** `/srv/homelab/changedetection` (from the NAS
  mirror) is the whole state — watches, history, password, notification
  URLs. The sidecar identity is `/srv/homelab/ts-changes`. Notification
  priority is set per tag, not globally (since 2026-09-14): the `software`
  tag posts `ntfys://ntfy.jaguar-duckbill.ts.net/changes?priority=low`
  (silent on iPhone) and `price` posts `?priority=high`. The global URL
  (default priority) only applies to untagged watches.

## Gotchas (hard-won)

- **Nix `let`-block trap:** config attrs (e.g. `fileSystems.*`) pasted
  into the module's `let` section become unused local variables —
  silently, no error, identical rebuild closure. Config goes in the
  module body. Check the store path changed after rebuild.
- **Gatus is native, its sidecar is not.** A `ts-<name>` sidecar normally
  shares a network namespace with its app and proxies to 127.0.0.1. Gatus
  runs on the host, so `ts-status` proxies to `host.docker.internal` and
  the traffic arrives on the compose bridge, which the firewall does not
  trust — hence the iptables rule in `gatus.nix`. Also: `ntfy.priority`
  must be an integer (a string crashes Gatus at start, and `deploy-check`
  never runs the binary), and to fail an endpoint for an alert test use a
  closed port, not a 404 path — SPAs return 200 for anything.
- **UNAS SMB auth:** username is auto-generated (`nixos-backup`), and
  the password is set via "Reset Password" under File Services creds —
  not the account's display name/password. Auth failures = STATUS_LOGON_FAILURE.
- **Fresh Cloudflare zones can take ~30 min to publish new records**
  right after activation (ACME DNS-01 times out). Propagation timeout
  raised via `CLOUDFLARE_PROPAGATION_TIMEOUT` in the ACME env file.
- **tailscale serve vs nginx:** both want :443 on the tailnet IP —
  serve was disabled when nginx took over TLS for afd.hdgs.me.
- **MeTube:** downloads bind to /mnt/data (NAS); `STATE_DIR=/state`
  stays local — queue DB must not live on SMB. "Best" quality can yield
  AV1 (no hw decode before A17 Pro/M3); force H.264 via the UI Codec
  dropdown if older devices complain.

New since the flake migration (2026-07-26):

- **Flakes only see git-tracked files.** A brand-new file (e.g. a
  secrets yaml) is invisible to `nix eval`/`build` until `git add` —
  the error is a confusing "path does not exist".
- **Don't deploy with `nix run nixpkgs#nixos-rebuild`:** the registry
  `nixpkgs` is unpinned and drifted to `nixos-rebuild-ng`, whose macOS
  wrapper is broken. The `just deploy` recipe does the pipeline
  explicitly (eval → `nix copy --derivation` → remote realise →
  `switch-to-configuration` in a systemd-run unit).
- **Activation over tailscale SSH can die mid-switch** if the switch
  restarts tailscaled — always activate inside `systemd-run` (the deploy
  recipe does).
- **Changing a compose image string recreates the container** even when
  it resolves to the identical image (config-hash change). Bind mounts
  and sidecar state survive; expect a ~30 s blip.
- **Tailscale sidecar HTTPS needs both stanzas** in `serve.json`: the
  `Web` handler *and* `TCP: {"443": {"HTTPS": true}}`. Without the TCP
  section, 443 is refused (this is how adguard's HTTPS URL was silently
  broken pre-migration).
- **Four sidecars have nix-generated serve.json** (`homelab.sidecars` in
  `sidecars.nix`: status, changes, pdf), bind-mounted from `/etc`;
  the rest are hand-made under `/srv/homelab/ts-<name>/config`. After
  changing a generated one, `docker restart ts-<name>` — compose does not
  recreate a container for a bind mount's contents.
- **`mnt-data.automount` can't be "reloaded"** — switch-to-configuration
  exits 4 when it tries; `systemctl restart mnt-data.automount` is the
  fix and the mount itself is unaffected.
- **An app can be `Up` and unreachable (502) after its sidecar restarts.**
  A restarted `ts-<name>` gets a new network namespace and the app stays in
  the old one. `docker restart <app>` fixes it; `late-network-repair` does
  that within about 3 minutes (`journalctl -u late-network-repair`).
- **A release upgrade makes `just deploy` look like it failed, twice.**
  Seen on 25.11 → 26.05 (2026-09-15): the switch restarts sshd, so the ssh
  session dies mid-activation and the recipe prints "activation unit
  failed" — check `systemctl show -p Result nixos-deploy` (it was
  `success`) and `readlink /run/current-system` before believing it. And
  switch-to-configuration exits 4 on "Failed to reload dbus-broker.service"
  because 26.05 switches D-Bus implementations; the reboot the upgrade
  needs anyway clears it. `hc-ntfy` also fails once per deploy: ntfy is
  down while docker restarts. The next timer run recovers it.

## Related

- App repo: `github.com/hodgesd/gvii_afd-backup` (deploy via its
  `deploy.sh`; /healthz shows deployed SHA + data ages)
- Dashboards: homepage `https://homepage.jaguar-duckbill.ts.net`,
  Gatus `https://status.jaguar-duckbill.ts.net`
- Machine registry entry: `lib/machines.nix` (`nixos-infra`)
