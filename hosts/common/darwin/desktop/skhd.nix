{
  config,
  lib,
  pkgs,
  ...
}: {
  # This configuration uses jackielii/tap/my-skhd (jackielii's C skhd fork).
  # The brew is installed via homebrew.nix; the LaunchAgent is registered via
  # skhd's own `--start-service` mechanism in `startSkhd` below. (my-skhd
  # doesn't implement brew's #service DSL, so `start_service = true` is
  # incompatible with `brew bundle`.)

  # Disable the default skhd service to avoid conflict with the brew-managed one.
  services.skhd.enable = false;

  home-manager.users.${config.majordouble.user} = {
    # First-time bootstrap: register skhd's LaunchAgent via its own command.
    # Idempotent across rebuilds: skips if a skhd launchd job is already loaded.
    home.activation.startSkhd = ''
      if ! /bin/launchctl list 2>/dev/null | grep -q skhd; then
        run /opt/homebrew/bin/skhd --start-service \
          || echo "skhd --start-service failed (run it manually if needed)"
      fi
    '';

    # Reload skhd after configuration changes. `skhd -r` signals the pid in
    # /tmp/skhd_$USER.pid, which macOS's periodic /tmp cleanup deletes after a
    # few days of uptime — the reload then fails and skhd silently keeps the
    # old bindings. Fall back to a full service restart in that case.
    home.activation.reloadSkhd = ''
      run /opt/homebrew/bin/skhd -r 2>/dev/null \
        || run /opt/homebrew/bin/skhd --restart-service \
        || echo "skhd reload/restart failed (this is normal if skhd isn't running yet)"
    '';

    # skhd reads ~/.config/skhd/skhdrc before ~/.skhdrc
    home.file.".config/skhd/skhdrc".text = ''
      # Meh key (shift + ctrl + alt) shortcuts
      # Bundle ID, not app name: the cask renamed "T3 Code (Alpha)" to "(Beta)".
      shift + ctrl + alt - a : open -b com.t3tools.t3code
      shift + ctrl + alt - s : open -a "Safari"
      shift + ctrl + alt - d : open -a "Drafts"
      shift + ctrl + alt - t : open -a "Ghostty"
      shift + ctrl + alt - o : open -a "Obsidian"
      shift + ctrl + alt - c : open -a "Claude"
      shift + ctrl + alt - f : open -a "Finder"
      shift + ctrl + alt - h : open -a "Telegram"
      shift + ctrl + alt - m : open -b com.apple.MobileSMS
      shift + ctrl + alt - i : open -b com.apple.systempreferences
      shift + ctrl + alt - g : open "https://status.jaguar-duckbill.ts.net"
      shift + ctrl + alt - n : open -a "Notes"
      shift + ctrl + alt - e : open -a "Mail"
      # Play/pause media key (F8). skhd swallows the matched event, so this
      # opens Music without also toggling playback.
      shift + ctrl + alt - play : open -b com.apple.Music

      # Open Vivaldi in a private window
      shift + ctrl + alt - x : open -a "Vivaldi" --args --incognito

      # Hyper key (shift + ctrl + alt + cmd) shortcuts
      shift + ctrl + alt + cmd - a : open -a "Cursor"
    '';
  };
}
