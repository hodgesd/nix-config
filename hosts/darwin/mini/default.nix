# Host-specific configuration for mini (M2 Pro desktop, primaryUse = "server").
#
# The mini is an unattended box: it hosts the Hermes bridges (vault-mcp,
# apple-mcp), so everything below exists so it comes back on its own after
# a reboot or a power cut, with nobody at the keyboard. (It hosted Uptime
# Kuma from 2026-08-08 until Gatus replaced it on 2026-09-06 — see
# hosts/nixos/nixos-infra/gatus.nix and docs/GATUS-EVAL.md.)
{
  username,
  pkgs,
  config,
  lib,
  ...
}: let
  # Phase 1 (Hermes): path-jailed vault MCP server. Loopback only; the
  # tailnet reaches it via `tailscale serve --bg --https=8321
  # http://127.0.0.1:9102` (one-time, persisted in tailscaled state).
  vaultMcpEnv = pkgs.python3.withPackages (ps: [ps.fastmcp ps.httpx]);
  # "Pro Pilot 2" is the live vault (376 notes; confirmed 2026-08-30 —
  # there is no vault named "Derrick", and "Pro Pilot" is a stale husk).
  vaultPath = "/Users/${username}/Library/Mobile Documents/iCloud~md~obsidian/Documents/Pro Pilot 2";
in {
  # Whisper STT for Hermes' voice path — large-v3 on Metal, loopback
  # only, reached over the tailnet like the two bridges below. Moved off
  # the 8GB CPU-only VM for transcription ACCURACY, not speed. Read that
  # file's header before rebooting this box: it adds a voice-path
  # dependency on the mini being unlocked.
  imports = [./whisper-stt.nix ./podcast-listen.nix ./t3-server.nix ./uptime-alert.nix ./bball-shortcut.nix ./ssh-keys.nix];

  # NO auto-login here, deliberately. The bridges are *user* LaunchAgents
  # (they live in the user's iCloud session), so they only start once a GUI
  # session exists — and FileVault is on, which means macOS gates boot at
  # the pre-boot unlock screen and ignores
  # system.defaults.loginwindow.autoLoginUser entirely. Setting it would
  # imply reboots are handled when they are not.
  #
  # Consequence, worth knowing before you reboot this box:
  #   - Planned reboots: `sudo fdesetup authrestart` skips the unlock screen
  #     once, but someone still has to log in (docs/MINI.md).
  #   - Unexpected power cut: it stops at the unlock screen and the bridges
  #     stay down until someone types the password. Gatus on nixos-infra
  #     pings this box and the Hermes sentinel checks the bridges, so ntfy
  #     is what tells you that has happened.

  # sops on this host: the bridges' bearer tokens. Decrypted at activation
  # using the mini's SSH host key (the .sops.yaml host_mini recipient);
  # owner = the login user because the servers run as launchd USER agents
  # (iCloud files belong to the session).
  sops = {
    defaultSopsFile = ../../../secrets/mini.yaml;
    age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
    secrets.vault-mcp-token = {
      owner = username;
      mode = "0400";
    };
    secrets.apple-mcp-token = {
      owner = username;
      mode = "0400";
    };
    # What the Apple bridge shows m5 to set a reminder's section
    # (hosts/darwin/m5/reminder-sections.nix holds only its hash).
    secrets.reminder-sections-token = {
      sopsFile = ../../../secrets/mini-reminder-sections.yaml;
      owner = username;
      mode = "0400";
    };
  };

  # Phase 4: the Apple bridge (apple-mcp/server.py) — Reminders and the
  # "Derrick" calendar; the tool scopes are in that file's header.
  # Reminders via EventKit (reminders.js); calendar reads via icalBuddy
  # (brew), calendar writes via AppleScript.
  # WHY the start script runs under Apple's /bin/bash: TCC charges this
  # agent's Calendar/Reminders access to the start script's interpreter,
  # not to icalBuddy. Under Nix bash the grant was tied to a store path,
  # so bash 5.3p3 -> 5.3p9 dropped it and the brief said "No calendars"
  # (2026-11-07). /bin/bash is Apple-signed and keeps its grant across
  # updates. Trade-off: the grant covers any launchd job whose script runs
  # under /bin/bash (all ours). See the TCC runbook in docs/hermes/phase-4.md.
  launchd.user.agents.apple-mcp = {
    path = [vaultMcpEnv pkgs.coreutils];
    serviceConfig = {
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 15;
      # Same App Nap lesson as vault-mcp: without this, SSE never flushes.
      ProcessType = "Interactive";
      StandardOutPath = "/Users/${username}/Library/Logs/apple-mcp.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/apple-mcp.log";
    };
    # Not `script =`: nix-darwin would give it a Nix bash shebang.
    command = toString (pkgs.writeScript "apple-mcp-start" ''
      #!/bin/bash
      set -eu
      # Wait for sops (see podcast-listen.nix); all secrets appear at once.
      for _ in {1..60}; do [ -r ${lib.escapeShellArg config.sops.secrets.apple-mcp-token.path} ] && break; /bin/sleep 1; done
      APPLE_MCP_TOKEN=$(cat ${lib.escapeShellArg config.sops.secrets.apple-mcp-token.path})
      export APPLE_MCP_TOKEN
      SECTIONS_TOKEN=$(cat ${lib.escapeShellArg config.sops.secrets.reminder-sections-token.path})
      export SECTIONS_TOKEN
      export REMINDERS_JS=${./apple-mcp/reminders.js}
      exec python3 ${./apple-mcp/server.py} 9103
    '');
  };

  # The vault MCP server (vault-mcp/server.py — the whole tool surface,
  # reviewed as one file). User agent for the same reason as the compose
  # module: the vault is in the user's iCloud session. KeepAlive: a crash
  # relaunches; a reboot resumes at login (accepted mini trade-off above).
  launchd.user.agents.vault-mcp = {
    path = [vaultMcpEnv pkgs.coreutils];
    serviceConfig = {
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 15;
      # Without this, App Nap throttles the agent's asyncio loop: uvicorn
      # accepts and logs requests but SSE responses never flush — clients
      # hang while the server's log looks healthy. Diagnosed by running
      # the identical binary manually (worked) vs under launchd (hung).
      ProcessType = "Interactive";
      StandardOutPath = "/Users/${username}/Library/Logs/vault-mcp.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/vault-mcp.log";
    };
    script = ''
      set -eu
      # Wait for sops (see podcast-listen.nix); all secrets appear at once.
      for _ in {1..60}; do [ -r ${lib.escapeShellArg config.sops.secrets.vault-mcp-token.path} ] && break; /bin/sleep 1; done
      VAULT_MCP_TOKEN=$(cat ${lib.escapeShellArg config.sops.secrets.vault-mcp-token.path})
      export VAULT_MCP_TOKEN
      exec python3 ${./vault-mcp/server.py} ${lib.escapeShellArg vaultPath} 9102
    '';
  };

  # No desktop here since m5 took over (2026-12): `primaryUse = "server"` drops
  # the desktop apps, SwiftBar and the hotkeys. The wallpaper setter needs the
  # desktoppr cask, which went with them.
  majordouble.wallpaper.enable = false;

  # Come back by itself after a power cut or a panic (to the unlock screen,
  # per above), and never sleep out from under the monitors.
  power = {
    restartAfterPowerFailure = true;
    restartAfterFreeze = true;
    sleep = {
      computer = "never";
      display = 30;
      harddisk = "never";
    };
  };

  # The mbp SSHes in from Ghostty; without its terminfo, TERM=xterm-ghostty
  # garbles zsh's line redraws. Ghostty.app's own copy lives in the app
  # bundle, which SSH logins never search. Same fix as the NixOS hosts.
  environment.systemPackages = [pkgs.ghostty-bin.terminfo];

  # Download macOS updates but never install them unattended: the restart can
  # stop at the FileVault screen and take the bridges down. Nix sets this only
  # on activation, and a macOS update can turn it back on (27.3.1 did), so
  # check it after updating by hand: docs/MINI.md.
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;
}
