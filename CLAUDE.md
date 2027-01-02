# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is a modular Nix flake managing macOS systems via nix-darwin **and** NixOS
homelab hosts from one lockfile. A machine metadata system
(`lib/machines.nix`) drives conditional configuration. The NixOS side currently
has one host: `nixos-infra`, a Proxmox VM (see `docs/NIXOS-INFRA.md` for its
architecture and disaster-recovery runbook).

## Build and Development Commands

### Using Just (preferred)

```bash
# Macs: build and switch current host (default recipe)
just

# Macs: build only, no activation
just build            # or: just build mbp

# Macs: build with --show-trace
just trace

# Evaluate every host without building (after changing a common module)
just eval-all

# NixOS: dry-run / deploy nixos-infra from the Mac
just deploy-check
just deploy

# Update flake inputs
just update

# Garbage collect system generations older than N days (default 14)
just gc
```

### Raw commands

```bash
# Build and activate current host's darwin configuration
darwin-rebuild switch --flake .

# Build without activating
darwin-rebuild build --flake .

# Evaluate any host without building (what CI does)
nix eval --raw ".#darwinConfigurations.mbp.system.drvPath"
nix eval --raw ".#nixosConfigurations.nixos-infra.config.system.build.toplevel.drvPath"

# Rollback (macOS / NixOS)
darwin-rebuild switch --rollback
sudo nixos-rebuild switch --rollback   # on the NixOS host
```

Do NOT deploy NixOS hosts with `nix run nixpkgs#nixos-rebuild` — the registry
nixpkgs is unpinned and its `nixos-rebuild-ng` has a broken macOS wrapper. The
`just deploy` recipe does the pipeline explicitly (eval → copy drvs → remote
realise → activate in a systemd-run unit).

## Architecture

### Configuration Flow

**Darwin:** `flake.nix` → `libx.mkDarwin {hostname}` (`lib/helpers.nix`) →
machine metadata from `lib/machines.nix` + `hosts/common/common-packages.nix` +
`hosts/common/darwin-common.nix` (which imports the modular
`hosts/common/darwin/*` set, plus `modules/wallpaper.nix`) + optional
`hosts/darwin/<hostname>/default.nix` +
Home Manager (`home/default.nix`).

**NixOS:** `flake.nix` → `libx.mkNixos {hostname}` → same metadata/specialArgs +
`common-packages.nix` + `hosts/common/nixos-common.nix` (server baseline:
tailscale from locked unstable, docker_29, openssh, tailnet-only firewall,
Cachix substituter, compose-stack module) + **required**
`hosts/nixos/<hostname>/` (carries hardware-configuration.nix) + sops-nix.
Home Manager only with `withHomeManager = true` (off for servers).

Both builders pass `specialArgs = {system inputs username unstablePkgs machine}`
and identical `home-manager.extraSpecialArgs` — keep them in sync if you add an
argument.

### Machine Metadata System

Machines are defined in `lib/machines.nix`. The hostname comes from the
attribute name (injected by the helpers — do not add a `hostname` field).
Fields (by convention — there is no option schema; add a field only when a
module reads it):

- `type`: "darwin" | "nixos"
- `formFactor`: "laptop" | "desktop" | "server" | "vm"
- `primaryUse`: free-form string ("development", "server", "homelab", …)
- `chip`: string or omitted (null for VMs)
- `username`: optional, defaults to "hodgesd"

Available as the `machine` arg in all modules (including home-manager):

```nix
{ machine, pkgs, lib, ... }:
{
  environment.systemPackages = with pkgs;
    []
    ++ lib.optionals (machine.formFactor == "laptop") [ powertop ]
    ++ lib.optionals (machine.type == "darwin") [ heavy-dev-tool ];
}
```

### Secrets (sops-nix)

Encrypted in `secrets/nixos-infra.yaml`; recipients in `.sops.yaml` (Mac age
key at `~/.config/sops/age/keys.txt` + the VM's SSH host key). Edit with
`sops secrets/nixos-infra.yaml`, deploy with `just deploy`. Secrets decrypt to
`/run/secrets/` at activation; a decryption failure aborts activation before
services restart. IMPORTANT: new files (including secrets) must be `git add`ed
before `nix eval`/`build` can see them — flakes only see tracked files.

### Docker compose stacks

`majordouble.composeStacks.<name>` (`modules/nixos/compose-stack.nix`, a
systemd oneshot) installs the repo's compose file into the stack dir and
runs `docker compose up -d --remove-orphans` on change. The repo copy is
authoritative and images are pinned as `repo:tag@sha256:…` (Renovate
opens one grouped update PR weekly — see NIXOS-INFRA.md; it also opens a
separate weekly PR for `flake.lock`). Changing an image string recreates
that container (config-hash change) even if it resolves to the same image.

The stacks are `stacks/homelab/docker-compose.yml` → `/srv/homelab` and
`stacks/podcast/docker-compose.yml` → `/srv/podcast` (Kokoro TTS and the
Funnel sidecar for the read-later podcast, `docs/PODCAST.md`), both on
nixos-infra. A darwin (launchd/OrbStack) variant of the module ran the
mini's Uptime Kuma stack until Gatus replaced it on 2026-09-06; it was
removed in 2026-09 and lives in git history if a Mac ever needs compose
again.

Monitoring is Gatus (`hosts/nixos/nixos-infra/gatus.nix`, native
`services.gatus`, https://status.jaguar-duckbill.ts.net via the `ts-status`
sidecar, alerts to ntfy topic `gatus`) plus an off-site dead-man for the VM
itself (`healthchecks.nix` → healthchecks.io). Monitors are Nix, not UI
state; see `docs/GATUS-EVAL.md`.

On workstation Macs the container runtime is OrbStack (a cask), not driven by
nix. The mini has none.

## Common Modifications

### Adding Packages

**Cross-platform core:** `hosts/common/common-packages.nix` (top list).
Heavyweight dev/media tools belong in the darwin-only block at the bottom
(`lib.optionals (machine.type == "darwin" && machine.primaryUse != "server")`) —
NixOS servers and the mini keep a lean closure.

**Darwin-only:** `hosts/common/darwin/packages.nix`

**Workstation Macs only (not the mini):** gate a darwin module with
`lib.mkIf (machine.primaryUse != "server")` — see
`hosts/common/darwin/agent-workbench-client.nix`.

**Unstable:** use `unstablePkgs.package-name` (available in all modules)

**Machine-specific:** `hosts/darwin/<hostname>/default.nix` or
`hosts/nixos/<hostname>/default.nix`

### Homebrew Apps

Edit `hosts/common/darwin/homebrew.nix`:
```nix
casks = [ "app-name" ];           # GUI apps
brews = [ "formula-name" ];       # CLI tools
masApps = { "App Name" = 123; };  # Mac App Store (ID from mas search)
```

These are **allowlists per machine role**. Servers (`machine.primaryUse ==
"server"`, i.e. the mini) get a short deliberate subset; workstations get
everything. In `homebrew.nix` the first cask list goes to every Mac and the
`!isServer` one to workstations: put desktop apps in the second. `brew bundle`
is all-or-nothing, so every cask listed for a host is a third-party download
URL that can fail its `darwin-rebuild` — keep the first list minimal.

### System Preferences

All in `hosts/common/darwin/defaults/`: `general.nix`, `keyboard.nix`,
`finder.nix`, `dock.nix`, `security.nix`.

### Keyboard Shortcuts

Edit `hosts/common/darwin/desktop/skhd.nix`:
```nix
hyper - o : open -a "Obsidian"
```

### Homelab services

Edit `hosts/nixos/nixos-infra/*.nix` (easy-afd, proxy, backup, storage,
homelab-stack, sidecars, late-network, hermes, tell-hermes, gatus, healthchecks,
agent-workbench, podcast).
A compose app behind a tailscale sidecar is compose services plus one
`homelab.sidecars.<name>` entry (renders serve.json and the Gatus check;
see `sidecars.nix`). Then
`just deploy-check` before
`just deploy`.

## Adding a New Machine

See `docs/ADDING_MACHINE.md` — covers both Macs and NixOS hosts (registry
entry → host dir → flake output → CI matrix → secrets recipient → deploy).

## Formatting

Alejandra, via the flake's formatter output:
```bash
nix fmt
```
EXCEPTION: `hosts/nixos/nixos-infra/hardware-configuration.nix` is kept
byte-for-byte as generated on the VM — don't format it.

## Important Patterns

- `system.stateVersion` (NixOS) and HM `home.stateVersion` are pinned
  deliberately — never bump them on existing machines.
- Fleet rules are eval-time assertions in `modules/invariants.nix`
  (imported by both builders): stateVersion pins per host, secrets only
  under sops, and on NixOS the tailnet-only rules (firewall, no
  `openFirewall`, no wildcard binds, Docker ports on loopback). A failing
  one breaks `just build` and the Eval CI job; fix the config, or add a
  commented allowlist entry if the exception is deliberate.
- Changes in `darwin/defaults/` require rebuild + activation; some settings
  need logout/restart. Use `defaults read com.apple.domain` to discover keys.
- Homebrew: nix manages the installation; `autoMigrate = true`,
  `mutableTaps = true`, cleanup is `"uninstall"` — anything installed but
  not declared in `homebrew.nix` is removed on that host's next activation
  (prefs are kept; that would be `"zap"`).
- **Never `mkForce` `system.activationScripts.homebrew.text` without
  re-including `${config.system.activationScripts.setup-homebrew.text}`.**
  nix-homebrew installs brew itself by prepending to that attribute with
  `mkBefore`; a bare `mkForce` silently drops it, and `/opt/homebrew` then
  keeps whatever brew was linked on first activation forever. That went
  unnoticed from 2026-02 to 2026-08, when Homebrew's cask API outgrew the
  stale brew and every activation began failing in `api/cask.rb`.
- `brew bundle` runs with `upgrade = false` (since 2026-08-19): rebuilds
  only converge to the config and never upgrade installed packages, so an
  activation can't take OrbStack (and its containers) down
  mid-switch. Upgrades are a deliberate separate step:
  `brew upgrade && mas upgrade`.
- Home Manager configs live in `home/` and are Linux-portable — anything
  darwin-only must be guarded (`pkgs.stdenv.isDarwin`) or live under
  `hosts/common/darwin/desktop/`. Changes require darwin-rebuild (not
  home-manager switch).
- CI (`.github/workflows/`): eval matrix covers every host; the build jobs push
  the **nixos** closures to Cachix (`hodgesd-nix-config`) and the darwin ones
  deliberately not -- that cache is public and every Mac closure contains the
  private billfiler source. Do not "restore" the darwin push. Add new hosts to
  the matrices.
- **One-off tools come from `nix shell`.** Need `jq`, `ffmpeg` or a
  converter for one task? Use `nix shell nixpkgs#jq -c jq …`. Never
  `brew install`, `pip install`, `nix profile install` or `nix-env -i` on a
  host to get a tool. If it's needed again, add it to the config.
- **A fix only counts once it's in the repo.** Nix doesn't stop anyone from
  hand-editing a host: `/etc`, a compose file under `/srv/*`, `defaults
  write`, a container's config. A hand edit drifts from the config or is
  overwritten silently (the compose module reinstalls the repo's copy on
  change; Homebrew uninstalls anything undeclared). If a hand fix stops a
  fire, say so and land the same change in the repo in the same task.

## Flake Inputs

Tracked in `flake.lock`, update with `just update`:
- `nixpkgs` — nixos-26.05 (shared by darwin and NixOS). Release branches
  stop getting fixes ~7 months after release (26.05: 2026-12-31); `just
  update` never crosses to the next release, so bump the branch refs here,
  in `nix-darwin` and in `home-manager` together.
- `nixpkgs-unstable` — rolling; provides `unstablePkgs` (incl. tailscale on
  the VM — check for MagicDNS regressions before bumping, see NIXOS-INFRA.md)
- `nix-darwin` — nix-darwin-26.05
- `home-manager` — release-26.05
- `nix-homebrew` — declarative Homebrew. No `package` override: it pins its
  own brew (6.x). Third-party taps need `brew trust`, which the activation
  script emits for each entry in `homebrew.taps`.
- `sops-nix` — secrets
- `llm-agents` — numtide's daily-updated packages for herdr, OpenCode and
  pi (`hosts/nixos/nixos-infra/agent-workbench.nix`; the Mac side is
  `hosts/common/darwin/agent-workbench-client.nix`, herdr only — pi is
  deliberately not installed on Macs). Tier-2 like
  `hermes-agent`: its own nixpkgs pin and binary cache, deliberately NOT
  following ours. Update alone with `nix flake update llm-agents`.
- `swiftbar_plugins` — custom SwiftBar plugins (non-flake)

## Directory Reference

```
flake.nix                       # darwin + nixos configurations, formatter
.sops.yaml                      # sops recipient policy
secrets/                        # encrypted secrets (ciphertext)
lib/
  helpers.nix                   # mkDarwin + mkNixos
  options.nix                   # majordouble.* schema
  machines.nix                  # Machine metadata registry
hosts/
  common/
    common-packages.nix         # Shared package set (+ darwin-only block)
    darwin-common.nix           # Darwin entry point
    nixos-common.nix            # NixOS server baseline
    darwin/                     # Darwin-specific modules (modular)
  darwin/{hostname}/            # Per-host Darwin configs (optional)
  nixos/{hostname}/             # Per-host NixOS configs (required)
home/
  default.nix                   # User config entry point (portable)
  modules/                      # Tool-specific configs (core, cli, services)
modules/                        # Custom modules (invariants, swiftbar, wallpaper [darwin, on by default], nixos/{compose-stack,mcp-server})
stacks/                         # Docker compose files (homelab, podcast)
scripts/                        # bootstrap.sh + audit helpers
docs/                           # STRUCTURE, ADDING_MACHINE, CUSTOMIZATION,
                                # HOMEBREW, NIXOS-INFRA (homelab runbook)
```

## Hermes Agent Infrastructure (Telegraph-Hermes)

This repo carries a phased build-out of personal AI-agent infrastructure
around the hermes-agent deployment. The full plan and per-phase execution
prompts live in `docs/hermes/` (`hermes-integration-plan.md`,
`claude-code-prompt.md`). Work on it one phase at a time; the context below
applies to every Hermes session.

**Repo reality** (answers to the context block's open questions — don't
re-ask these):

- Hermes is already deployed: `hosts/nixos/nixos-infra/hermes.nix`,
  container mode, via the `hermes-agent` flake input. Its secrets
  (ANTHROPIC_API_KEY, TELEGRAM_BOT_TOKEN, TELEGRAM_ALLOWED_USERS,
  OPENROUTER_API_KEY) live in the sops `hermes-env` entry in
  `secrets/nixos-infra.yaml` — the module merges `environmentFiles` into
  the container's dotenv, not systemd env (see hermes.nix comments).
- The nix-darwin Mac configs are **in this repo** (`hosts/darwin/`,
  `hosts/common/darwin/`). The always-on Mac mini is the `mini` host
  (`machine.primaryUse == "server"`).
- The secrets mechanism is sops-nix (already wired; see `.sops.yaml`).

### ENVIRONMENT

- Agent host: "hermes" — a NixOS VM on Proxmox, managed declaratively in my nixos-infra flake repo (you are in this repo).
- My Macs run nix-darwin (config may be in this repo or a sibling — ask me for the path if needed). The Apple bridge (Phase 4) will live on an ALWAYS-ON MAC MINI managed by nix-darwin.
- All hosts are on a Tailscale tailnet. I already use a Tailscale-serve sidecar pattern for HTTPS on internal services (Gatus, Actual Budget) — find and reuse that pattern, do not invent a new one.
- My Obsidian vault uses PARA structure with a GTD inbox. NAS is a UNAS Pro 8.
- My agent runtime is NousResearch's hermes-agent (open-source, Python core; github.com/NousResearch/hermes-agent), with its Telegram gateway ("Telegraph" is my name for that surface). Relevant native capabilities you should USE rather than reinvent: built-in MCP integration (declare our servers through its MCP config), built-in cron scheduler with delivery to Telegram (use it for briefs/digests instead of custom timers where sensible), and native Telegram user-ID allowlisting (TELEGRAM_ALLOWED_USERS / dmPolicy). Locate my Hermes install + config (likely a NixOS service; config dir ~/.hermes or service-equivalent), read its current version's docs for exact MCP config syntax, and conform. If you cannot determine how it's deployed, STOP and ask me.
- CRITICAL: hermes-agent has terminal-execution backends — the agent can run shell commands. Its shell containment (Phase 0, task 6) is as important as MCP tool allowlists.

### NON-NEGOTIABLE SECURITY RULES

1. Least privilege: every integration gets its own credential with the minimum scope. Never request or configure broader scopes than the phase specifies.
2. No secrets in the repo or in generated files. Use the repo's existing secrets mechanism (agenix or sops-nix — detect which; if neither exists, Phase 0 creates one). Reference secrets by path, never by value. When a credential must be created by a human (API tokens, keys), output a numbered checklist for me instead of attempting it.
3. No new ports on LAN/WAN. Anything listening binds to localhost or the Tailscale interface only. Tailnet ACL work is proposed as a diff for me to apply in the admin console — you do not have access.
4. Tool surface = risk surface. Configure MCP servers with the exact tool allowlist the phase specifies. If a server can't restrict tools via config, wrap or fork minimally, or flag it and propose an alternative server. Never ship a broader surface "because it was easier."
5. Read-only first. No phase in this prompt grants send, delete, or config-mutation capability anywhere. If you believe a write tool is needed to meet the spec, stop and ask.
6. Everything you add must be: declarative (Nix), commented (explain WHY at security-relevant lines), and reversible (document the one-line disable for each service you add).

### WORKING STYLE

- Plan first: open each phase by writing a short PLAN.md of intended changes; wait for my "go" before touching config.
- Small commits, imperative messages, one logical change each.
- Finish each phase by writing docs/hermes/phase-N.md: what was built, how to verify, how to disable, credential inventory (names/scopes only), and a 5-item manual test script for me.
- If anything is ambiguous, ask. Do not guess about my infra.
