# Lets Hermes put a reminder in Waiting or Someday, and files the rest under
# Next by itself every 10 minutes: a small service
# (reminder-sections/server.py) that the mini's Apple bridge calls. Setup,
# checks and removal: docs/hermes/reminder-sections.md.
#
# Here and not on the mini because RemCTL needs Full Disk Access. If m5 is
# off, reminders still reach the right list and Hermes says the section is
# missing, so nothing REQUIRES this box.
#
# RemCTL itself is installed by hand: its installer is what gets the macOS
# permissions, and they belong to that signed app.
#
# Disable: drop ./reminder-sections.nix from default.nix imports and switch.
{
  username,
  pkgs,
  ...
}: let
  log = "/Users/${username}/Library/Logs/reminder-sections.log";
in {
  # A user agent: RemCTL answers only the logged-in user's own processes.
  launchd.user.agents.reminder-sections.serviceConfig = {
    ProgramArguments = [
      pkgs.python3.interpreter
      "${./reminder-sections/server.py}"
      "9105"
      "/Users/${username}/.local/bin/remctl"
    ];
    EnvironmentVariables = {
      # SECURITY: only the SHA-256 of the mini's token
      # (secrets/mini-reminder-sections.yaml). The token is 256 random bits,
      # so the hash gives nothing away here, and m5 needs no secret at all.
      TOKEN_SHA256 = "34d6ae8952ead1f3d76df8463fd397bd200f092d557c5037adb5c6e849281d30";
      # RemCTL needs Python 3.10+; Apple's /usr/bin/python3 is 3.9.
      PATH = "${pkgs.python3}/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    };
    RunAtLoad = true;
    KeepAlive = true;
    ThrottleInterval = 15;
    ProcessType = "Interactive"; # no background throttling
    StandardOutPath = log;
    StandardErrorPath = log;
  };
}
