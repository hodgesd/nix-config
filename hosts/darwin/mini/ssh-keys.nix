# Who can log in to the mini's admin account with an SSH key. The iPhone
# Shortcuts key is separate (bball-shortcut.nix), and so is t3agent's
# (t3-server.nix).
#
# These are public keys, so they are safe in this public repo. sshd accepts
# them as well as anything in ~/.ssh/authorized_keys, so a key removed here
# must not still be in that file.
#
# WHY from= on the VM's key: agents run there, and this account holds the
# vault, sops-decrypted tokens and ~/.ssh. The key only works from the VM's
# tailnet addresses, so a copy of it used anywhere else is refused. Same
# limit as on the mbp (../mbp/agent-ssh.nix): if the VM is re-registered on
# the tailnet, update both from `tailscale ip` on the VM.
#
# Disable: remove ./ssh-keys.nix from default.nix imports and switch.
{username, ...}: let
  vmAddrs = "100.116.99.114,fd7a:115c:a1e0::7139:6373";
in {
  users.users.${username}.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID3x58CGULnbDBsoQW7nOPVWMAND98rDi7IYCty5bDGX hodgesd@mbp"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHEPfH1Qah8mQT3xL3cWYN/DRIHbX1W51MJt8KbrJZ9p hodgesd@m5"
    ''from="${vmAddrs}" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICqtGYhL9lNLBifxD6zjgV89isCQacI54IKFIgj8dxTA agent@t3-code''
  ];
}
