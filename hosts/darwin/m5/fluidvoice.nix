# Dictate through the BOYA desk mic: makes it FluidVoice's first-choice input.
# The app itself is a cask (hosts/common/darwin/homebrew.nix).
#
# Reapplied on every switch, so dragging another mic to the top in the app only
# lasts until the next one. FluidVoice adds other connected mics back below it.
# Quit FluidVoice before switching and reopen it after.
#
# Not set here on purpose: the voice model. FluidVoice takes a preset model as
# "already set up" and would skip its first-run steps (permissions, model
# download) on a rebuilt m5. Pick Fluid Speech Pro there by hand.
#
# Disable: drop ./fluidvoice.nix from default.nix imports and switch.
{username, ...}: let
  # The ID macOS gives the mic. To read it for a replacement, put the new mic
  # first in FluidVoice (Settings > Audio), then:
  #   defaults read com.FluidApp.app PreferredInputDeviceUID
  uid = "AppleUSBAudioEngine:JIAYZ:BY-GM18CU:20210513:1";
  priority = builtins.toJSON [
    {
      inherit uid;
      name = "BY-GM18CU";
    }
  ];
in {
  # Seeds a new install, which has no priority list yet.
  system.defaults.CustomUserPreferences."com.FluidApp.app".PreferredInputDeviceUID = uid;

  # The list is JSON stored as plist <data>, which system.defaults cannot
  # express, so write it as hex. Run as the user: activation is root, and root
  # has its own preferences.
  system.activationScripts.postActivation.text = ''
    echo "setting FluidVoice microphone..." >&2
    launchctl asuser "$(id -u -- ${username})" sudo --user=${username} -- \
      /usr/bin/defaults write com.FluidApp.app MicrophonePriority \
      -data "$(printf %s '${priority}' | /usr/bin/xxd -p | /usr/bin/tr -d '\n')"
  '';
}
