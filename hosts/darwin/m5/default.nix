# Host-specific configuration for m5 (Mac mini M5 Pro, 18-core CPU / 20-core
# GPU, 64 GB / 1 TB): the office desktop, and the tailnet's local model server.
#
# The desktop half is the shared workstation config, plus the desk mic
# (fluidvoice.nix).
# The rest is the "always on" half. Plan and setup steps: docs/M5.md.
#
# Rule for this box: it is a desktop someone uses, so it gets rebooted and
# loaded up. Nothing the household depends on may REQUIRE it. Hermes' bridges,
# Whisper and the bill mover stay on the mini.
{username, ...}: {
  imports = [./ollama.nix ./fluidvoice.nix ./reminder-sections.nix];

  # FileVault is ON, unlike the retired studio: this Mac has an iCloud session
  # and personal files. So there is no autoLoginUser either (macOS ignores it
  # with FileVault on). After any reboot the box waits at the unlock screen
  # and the models are down until someone logs in at the desk (docs/M5.md).

  # Always on: the display may sleep, the machine may not.
  power = {
    restartAfterPowerFailure = true;
    restartAfterFreeze = true;
    sleep = {
      computer = "never";
      display = 15;
      harddisk = "never";
    };
  };

  # Download macOS updates but never install them unattended: the reboot would
  # stop at the FileVault screen and take the model server down with it.
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

  # Models are large and re-downloadable: keep them out of Time Machine. The
  # directory must exist first or the exclusion does not stick, and is created
  # as the user because the daemon runs as the user.
  system.activationScripts.extraActivation.text = ''
    /usr/bin/sudo -u ${username} /bin/mkdir -p "/Users/${username}/.ollama/models"
    /usr/bin/tmutil addexclusion "/Users/${username}/.ollama/models" >/dev/null 2>&1 || true
  '';
}
