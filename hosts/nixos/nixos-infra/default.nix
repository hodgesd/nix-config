# nixos-infra: Proxmox guest VM on the HP mini PC.
# Runs the easy-afd app (easy-afd.nix, proxy.nix), the blackjack drill
# static site (bj-drill.nix), the docker compose
# estate under /srv/homelab (homelab-stack.nix + sidecars.nix), nightly NAS
# backups (backup.nix), and the UNAS "Data" share mount (storage.nix). Shared server baseline
# (tailscale, docker, ssh, firewall, user) comes from
# hosts/common/nixos-common.nix.
{
  config,
  pkgs,
  ...
}: {
  imports = [
    ./hardware-configuration.nix
    ./easy-afd.nix
    ./proxy.nix
    ./bj-drill.nix
    ./backup.nix
    ./storage.nix
    ./homelab-stack.nix
    ./sidecars.nix
    ./late-network.nix
    ./hermes.nix
    ./hermes-egress.nix
    ./hermes-sentinel.nix
    ./unifi.nix
    ./fastmail.nix
    ./vault.nix
    ./apple.nix
    ./tell-hermes.nix
    ./healthchecks.nix
    ./gatus.nix
    ./samsclub-popcorn.nix # TEMPORARY, expires 2026-12-12
    ./hn-summaries.nix
    ./agent-workbench.nix
    ./podcast.nix
  ];

  # Secrets: decrypted at activation by sops-nix into /run/secrets (tmpfs)
  # using this host's ssh_host_ed25519_key as the age identity. If
  # decryption fails, activation aborts BEFORE services restart — the
  # running generation is never harmed. Edit on the Mac with:
  #   sops secrets/nixos-infra.yaml
  sops = {
    defaultSopsFile = ../../../secrets/nixos-infra.yaml;
    age.sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
    secrets = {
      # OPENAIP/Autorouter/FAA-NMS credentials + Gatus heartbeat URL/token
      # (gunicorn env).
      # restartUnits because systemd restarts a service when its *unit*
      # changes, not when the contents of its EnvironmentFile change —
      # so rotating a credential here leaves the running process holding
      # the old value indefinitely, with the correct one already on
      # disk. Not theoretical: it is exactly how the FAA NMS credentials
      # kept returning 401 after an otherwise successful deploy.
      #
      # Only the long-running unit needs it. easy-afd-refresh is a
      # timer-driven oneshot that re-execs on every run, so it picks up
      # new values already (same for hc-heartbeat in healthchecks.nix).
      easy-afd-env.restartUnits = ["easy-afd.service"];
      cloudflare-acme-env = {}; # DNS-01 token for the afd.hdgs.me + 21.hdgs.me certs
      nas-backup-credentials = {}; # SMB creds for both UNAS shares
      homelab-env = {}; # TS_AUTHKEY for the compose tailscale sidecars
      # Bearer token for Homepage's MCP endpoint (/api/mcp). Rendered into
      # the compose env file by the template in homelab-stack.nix; the
      # restart makes a rotation recreate the container (see easy-afd-env).
      homepage-mcp-token.restartUnits = ["compose-homelab.service"];
      # Decrypted pre-user-creation; makes DR rebuilds come up with the
      # same login password (mutableUsers is on, so this only seeds new
      # installs — the live shadow entry already matches).
      hodgesd-password.neededForUsers = true;
    };
  };

  users.users.hodgesd.hashedPasswordFile = config.sops.secrets.hodgesd-password.path;

  # Matches the release the VM was installed with. NEVER bump this —
  # it gates stateful data migrations, not features.
  system.stateVersion = "25.11";

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # DHCP with a router reservation (192.168.1.216); hostname is set by
  # nix (networking.hostName), not by the DHCP server.
  networking.networkmanager.settings = {
    main.hostname-mode = "none";
  };

  # Tailscale exit node: the forwarding sysctls below make it work, and
  # extraSetFlags advertises it (a oneshot `tailscale set` at activation;
  # no tailscaled restart). The admin console still has to approve it.
  # SECURITY: forwarded tailnet traffic goes through FORWARD, not OUTPUT,
  # so hermes-egress.nix's owner-match rules neither apply to it nor are
  # widened by it. Disable: set the flag to "--advertise-exit-node=false"
  # and redeploy; deleting the line alone leaves the saved pref on.
  services.tailscale.extraSetFlags = ["--advertise-exit-node"];
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
  };

  # Proxmox guest agent: lets vzdump snapshot-backups freeze the fs
  # for a consistent image (enable "QEMU Guest Agent" in the VM's
  # Proxmox Options too).
  services.qemuGuest.enable = true;

  environment.systemPackages = with pkgs; [
    curl
    htop
    tmux
    jq
    dnsutils
    # The Mac SSHes in from Ghostty; without its terminfo, TERM=xterm-ghostty
    # breaks less/htop/etc.
    ghostty.terminfo
  ];
}
