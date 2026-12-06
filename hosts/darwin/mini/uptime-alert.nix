# Nag to reboot the mini before it has been up 49.7 days.
#
# WHY: on this macOS (26.3.1, Darwin 25.3) closed TCP connections stop
# being cleaned up once uptime passes 2^32 ms (49 days 17 h). They pile up
# until every local port is taken; `tailscale serve` then cannot reach the
# loopback services and t3-server and both Hermes bridges answer 502. That
# happened on 2026-09-30 and 2026-12-05, each a few days after the mark.
# Only a reboot clears it, and FileVault means a reboot has to be a person
# running `sudo fdesetup authrestart` (see default.nix), so this only
# reminds: once a day from day 40, on the same ntfy topic as the sentinel.
#
# Check by hand: `launchctl kickstart gui/$(id -u)/org.nixos.uptime-alert`
# (silent below 40 days; ~/Library/Logs/uptime-alert.log shows the count).
# Disable: remove ./uptime-alert.nix from default.nix imports and switch.
{username, ...}: let
  # ntfy is tailnet-only with no auth, so the topic name is not a secret.
  ntfy = "https://ntfy.jaguar-duckbill.ts.net/hermes-alerts";
  warnDays = 40;
in {
  launchd.user.agents.uptime-alert = {
    serviceConfig = {
      StartCalendarInterval = [
        {
          Hour = 9;
          Minute = 0;
        }
      ];
      StandardOutPath = "/Users/${username}/Library/Logs/uptime-alert.log";
      StandardErrorPath = "/Users/${username}/Library/Logs/uptime-alert.log";
    };
    # System binaries only, so no `path`.
    script = ''
      set -eu
      boot=$(/usr/sbin/sysctl -n kern.boottime | /usr/bin/sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
      days=$(( ($(/bin/date +%s) - boot) / 86400 ))
      echo "$(/bin/date '+%F %T') up $days days"
      if [ "$days" -ge ${toString warnDays} ]; then
        /usr/bin/curl -fsS -m 20 -H "Title: mini: up $days days, reboot it" \
          -H "Priority: high" -H "Tags: warning" \
          -d "Networking on the mini breaks after 49.7 days of uptime. Reboot it: ssh -t derrickhodges@mini sudo fdesetup authrestart; then restart hermes-agent on nixos-infra." \
          ${ntfy} >/dev/null
      fi
    '';
  };
}
