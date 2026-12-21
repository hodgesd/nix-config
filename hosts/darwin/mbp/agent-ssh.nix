# Lets agents on the t3-code VM log in to the daily driver over the tailnet,
# so they can check `readlink /run/current-system` and run `just switch`
# here after a pin PR merges, the same way they already reach the mini.
#
# WHY a full login and not a forced command: switching needs a shell and
# sudo. sudo still asks for the user's password, which the agent only gets
# through a private prompt for that one command. A shell as this user can
# still read the home folder and the user-owned /run/secrets files, and could
# tamper with dotfiles to catch that password later, so the VM's
# ~/.ssh/id_ed25519 is effectively a secret of this host.
#
# WHY from=: the key only works from the VM's tailnet addresses (Tailscale
# node IPs, stable for the node), so a copy of it used from anywhere else is
# refused. If the VM is re-registered on the tailnet, update both addresses
# from `tailscale ip` on the VM.
#
# Disable: remove ./agent-ssh.nix from default.nix imports and switch.
{username, ...}: let
  vmAddrs = "100.116.99.114,fd7a:115c:a1e0::7139:6373";
  vmKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICqtGYhL9lNLBifxD6zjgV89isCQacI54IKFIgj8dxTA agent@t3-code";
in {
  users.users.${username}.openssh.authorizedKeys.keys = [
    ''from="${vmAddrs}" ${vmKey}''
  ];
}
