# hosts/common/nixos-common.nix
# Shared baseline for all NixOS hosts (servers/VMs). Darwin equivalent:
# darwin-common.nix. Home-manager is wired by mkNixos (opt-in per host),
# not imported here.
{
  config,
  lib,
  pkgs,
  unstablePkgs,
  inputs,
  username,
  ...
}: {
  # Inert until a host declares majordouble.composeStacks.* / .mcpServers.*
  imports = [
    ../../modules/nixos/compose-stack.nix
    ../../modules/nixos/mcp-server.nix
  ];

  time.timeZone = "America/Chicago";
  i18n.defaultLocale = "en_US.UTF-8";

  users.users.${username} = {
    isNormalUser = true;
    description = username;
    extraGroups = ["wheel" "docker" "networkmanager"];
    shell = pkgs.zsh;
    # Key-based LAN/console access that does NOT depend on tailscaled being
    # up — tailscale --ssh is the day-to-day path, this is the DR path.
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID3x58CGULnbDBsoQW7nOPVWMAND98rDi7IYCty5bDGX hodgesd@mbp"
    ];
  };

  programs.zsh.enable = true;

  # No Home Manager on servers, so nothing ships a ~/.zshrc; without one,
  # zsh runs its first-login zsh-newuser-install wizard. An empty file
  # suppresses it ("f" never clobbers an existing file).
  systemd.tmpfiles.rules = [
    "f /home/${username}/.zshrc 0644 ${username} users -"
  ];

  nix = {
    settings = {
      experimental-features = ["nix-command" "flakes"];
      warn-dirty = false;
      trusted-users = ["root" username];
      # CI (build.yaml) pushes nixos closures here; rebuilds on the host
      # become mostly downloads.
      substituters = ["https://hodgesd-nix-config.cachix.org"];
      trusted-public-keys = ["hodgesd-nix-config.cachix.org-1:VRtYFrJXm6UAQOXZ1xLbMfGohWyLeXKFrNb8mCc2VmM="];
      # Safety net between weekly GCs: when a build finds less than min-free
      # left, the daemon collects garbage, aiming for max-free available. It
      # only deletes unreferenced paths, never profile generations.
      min-free = 5 * 1024 * 1024 * 1024; # 5 GiB
      max-free = 15 * 1024 * 1024 * 1024; # 15 GiB
    };
    channel.enable = false;

    # Runs as root, so it misses profiles kept in a user's home directory
    # (~/.local/state/nix/profiles). Those need their own job (see t3-code).
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 7d";
    };

    # Hard-link identical store files (matching Darwin)
    optimise.automatic = true;
  };

  nixpkgs.config.allowUnfree = true;

  # Nix registry (matching Darwin)
  nix.registry = {
    n.to = {
      type = "path";
      path = inputs.nixpkgs;
    };
    u.to = {
      type = "path";
      path = inputs.nixpkgs-unstable;
    };
  };

  programs.nix-index.enable = true;

  virtualisation.docker = {
    enable = true;
    # 25.11's default docker (28.5.2) is marked insecure in nixpkgs;
    # move forward rather than whitelist it. Switching restarts dockerd,
    # which briefly bounces the containers.
    package = pkgs.docker_29;
    autoPrune = {
      enable = true;
      dates = "weekly";
    };
  };

  # Journald ships with no size cap and drifts to its default ceiling of 10%
  # of the filesystem — 3.9 GB here, holding ~10 weeks. 1G is roughly a month
  # at the current rate, and more once sockpuppetbrowser's per-3-second stats
  # spam stops landing here (see its `logging:` block in the homelab compose
  # file). This only bounds future growth: reclaiming the existing overage
  # needs a one-time `journalctl --vacuum-size=1G` on the host.
  services.journald.extraConfig = "SystemMaxUse=1G";

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
    };
  };

  networking.networkmanager.enable = true;

  # Tailscale from unstable, locked via flake.lock (unlike the old
  # unpinned fetchTarball). Locked rev ships 1.98.8 — the exact version
  # the VM was running at cutover, so no up/downgrade surprises. When
  # bumping nixpkgs-unstable, check the tailscale release notes; 1.98.0
  # and 1.98.1 had a Linux MagicDNS regression (NixOS/nixpkgs#520715).
  services.tailscale = {
    enable = true;
    package = unstablePkgs.tailscale;
    extraUpFlags = ["--ssh"];
  };

  # Tailnet-only by design: nothing listens on the LAN except SSH.
  networking.firewall = {
    enable = true;
    trustedInterfaces = ["tailscale0"];
  };

  # The rules above are defaults a host module can quietly widen, e.g. a
  # new service adding `allowedTCPPorts = [8080]` puts it on the LAN.
  # Assertions turn that into an eval error, so the Eval CI job (which
  # forces every host's drvPath) fails the PR instead of the deploy
  # shipping it. SECURITY: if one of these fires, move the service behind
  # the tailnet; don't relax the assertion. Docker-range iptables rules in
  # extraCommands (gatus.nix, proxy.nix) are not covered: they open ports
  # to containers on the box, not to the LAN.
  assertions = let
    fw = config.networking.firewall;
  in [
    {
      assertion = fw.enable;
      message = "${config.networking.hostName}: the firewall must stay enabled (tailnet-only baseline, nixos-common.nix).";
    }
    {
      # NixOS adds lo itself.
      assertion = lib.subtractLists ["lo"] fw.trustedInterfaces == ["tailscale0"];
      message = "${config.networking.hostName}: the firewall may trust only tailscale0, not ${toString fw.trustedInterfaces}.";
    }
    {
      # 22 is the LAN SSH fallback for when tailscaled is down.
      assertion =
        lib.subtractLists [22] fw.allowedTCPPorts
        == []
        && fw.allowedUDPPorts == []
        && fw.allowedTCPPortRanges == []
        && fw.allowedUDPPortRanges == []
        && lib.all (i: i == "tailscale0") (lib.attrNames fw.interfaces);
      message = "${config.networking.hostName}: a firewall port is open beyond LAN SSH (22). Serve it on the tailnet instead.";
    }
    {
      assertion = config.services.openssh.settings.PasswordAuthentication == false;
      message = "${config.networking.hostName}: SSH password auth must stay off.";
    }
    {
      assertion = config.services.tailscale.enable;
      message = "${config.networking.hostName}: Tailscale must stay enabled; it is the only remote path.";
    }
  ];
}
