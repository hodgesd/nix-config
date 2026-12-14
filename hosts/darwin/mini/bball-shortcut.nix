# Lets the iPhone Shortcuts "Local games" / "Ask Hoops" ask the mini for
# tonight's local basketball games while away from the Mac.
#
# The Shortcut's "Run Script over SSH" action logs in here over the tailnet
# with its own key and sends one word: `today` (spoken summary) or `week`
# (7-day context for its Use Model action). Both run
# ~/swiftbar_plugins/bball.6h.py, a plain clone of hodgesd/swiftbar_plugins
# (state, not config: `git -C ~/swiftbar_plugins pull` to update it).
#
# WHY `restrict` and a forced command: this key logs in as the admin user,
# whose home holds the vault, sops-decrypted tokens and ~/.ssh, and it lives
# in Shortcuts on a phone. Forcing the command means a stolen key can run the
# schedule script and nothing else: no shell, no forwarding, no pty, and any
# word but `today` or `week` is refused before it reaches a command line.
#
# Disable: remove ./bball-shortcut.nix from default.nix imports and switch.
{username, ...}: let
  uv = "/run/current-system/sw/bin/uv";
  script = "/Users/${username}/swiftbar_plugins/bball.6h.py";
  # sshd runs this through the login shell (zsh) with the phone's word in
  # SSH_ORIGINAL_COMMAND. stderr is dropped so uv's install chatter never
  # reaches Siri.
  forced = "case $SSH_ORIGINAL_COMMAND in today|week) exec ${uv} run -q ${script} --$SSH_ORIGINAL_COMMAND 2>/dev/null;; *) echo 'Send today or week.'; exit 1;; esac";
  phoneKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICPoR8mdaPQoWEfivW6Q3qO2CLQPMIAud7NoBO8p9OEU Shortcuts on Gemini Mobile";
in {
  users.users.${username}.openssh.authorizedKeys.keys = [
    ''restrict,command="${forced}" ${phoneKey}''
  ];
}
