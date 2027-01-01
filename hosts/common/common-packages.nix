# hosts/common/common-packages.nix
{
  pkgs,
  unstablePkgs,
  machine,
  lib,
  ...
}: {
  # Globally installed packages on the system.
  # Core set goes everywhere; heavyweight interactive/dev/media tooling is
  # darwin-only so headless NixOS servers keep a lean closure (the full set
  # roughly triples a server's system size — qemu, ffmpeg, go, act, …).
  environment.systemPackages = with pkgs;
    [
      # From unstable channel
      unstablePkgs.beszel
      unstablePkgs.uv

      # Development tools
      gh # GitHub CLI
      git # Version control
      git-lfs # Git Large File Storage
      git-crypt # Encrypt secrets in Git repos
      just # Command runner

      # System monitoring & management
      btop # Modern resource monitor
      dust # Modern disk usage (du) tool with TUI (formerly du-dust)
      dua # Disk usage analyzer with interactive TUI
      duf # Disk usage/free space utility (modern df)
      fastfetch # Fast system info fetcher
      smartmontools # Monitor HDD/SSD health using SMART

      # Network tools
      drill # DNS lookup tool, like dig
      iperf3 # Network performance measurement
      mosh # Mobile shell that keeps sessions alive
      wget # Command-line downloader

      # File & text utilities
      coreutils # GNU core utilities
      diffr # Side-by-side diffs with syntax highlighting
      difftastic # Structural diff tool
      entr # Run commands when files change
      fd # Fast alternative to `find`
      micro # Terminal text editor
      ripgrep # Fast grep alternative
      tree # Visualize directory trees
      unzip # Extract ZIP archives
      watch # Re-run a command periodically

      # Misc
      figurine # Pretty print text banners (shell banner uses it)
    ]
    ++ lib.optionals (machine.primaryUse != "server") [
      # Containers; the mini runs none
      lazydocker # Docker TUI
    ]
    ++ lib.optionals (machine.type == "darwin") [
      act # Run GitHub Actions locally
      go # Go programming language
      # Secrets editing (Macs are the sops editors; the VM only decrypts
      # via sops-nix). ssh-to-age converts a host key to a recipient when
      # rotating .sops.yaml after a VM reinstall.
      sops
      ssh-to-age
    ]
    # Workstation Macs only. The mini's jobs carry their own copies of what
    # they need (whisper-stt: ffmpeg; billfiler: poppler-utils).
    ++ lib.optionals (machine.type == "darwin" && machine.primaryUse != "server") [
      unstablePkgs.yt-dlp

      ansible # Configuration management tool
      ipmitool # Manage IPMI-enabled devices
      nixpkgs-fmt # Nix code formatter
      nmap # Network scanner and mapper
      ffmpeg # Video/audio conversion
      # PDF tools for the gulfstream-pdf-splitter Claude skill: qpdf splits
      # without re-encoding, poppler-utils reads text and metadata.
      qpdf
      poppler-utils
      qemu # Hardware virtualization
      skopeo # Work with remote container images
    ];
}
