# Lets agents on the t3-code VM log in to the daily driver over the tailnet,
# so they can check `readlink /run/current-system` and run `just switch`
# here after a pin PR merges, the same way they already reach the mini.
#
# WHY a full login and not a forced command: switching needs a shell and
# sudo. sudo still asks for the user's password, which the agent only gets
# when Derrick hands it over for that one command, so this key alone cannot
# change the system. It can read the user's home, so treat the VM's
# ~/.ssh/id_ed25519 as a secret of this host.
#
# Disable: remove ./agent-ssh.nix from default.nix imports and switch.
{username, ...}: {
  users.users.${username}.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICqtGYhL9lNLBifxD6zjgV89isCQacI54IKFIgj8dxTA agent@t3-code"
  ];
}
