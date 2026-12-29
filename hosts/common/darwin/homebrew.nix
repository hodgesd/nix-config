# hosts/common/darwin/homebrew.nix
{
  config,
  lib,
  machine,
  pkgs,
  ...
}: let
  # The mini. It gets only what its server jobs need; see `casks` below.
  isServer = machine.primaryUse == "server";
in {
  # Set Homebrew environment variables
  environment.variables = {
    # Update Homebrew once per day instead of on every command
    HOMEBREW_AUTO_UPDATE_SECS = "86400"; # 24 hours (86400 seconds)

    # Hide Homebrew hints/tips, analytics and donation notices.
    HOMEBREW_NO_ENV_HINTS = "1";
  };

  # nix-darwin's own bundle command, plus the `brew trust` step below.
  system.activationScripts.homebrew.text = lib.mkForce ''
    # nix-homebrew prepends this to `homebrew.text` with lib.mkBefore, and
    # our mkForce discards it — so it has to be re-added by hand or brew
    # itself never gets set up.
    #
    # This is not theoretical: without it, /opt/homebrew/Library/Homebrew
    # stayed symlinked to whatever brew was current the day the machine was
    # first activated (2026-02 on the mini), and every later change to the
    # pinned brew was silently ignored. It surfaced on 2026-08-09 when
    # Homebrew's cask API outgrew that stale brew and `brew bundle` began
    # crashing in api/cask.rb, failing every activation.
    ${config.system.activationScripts.setup-homebrew.text}

    # Homebrew Bundle
    echo >&2 "Homebrew bundle..."
    # nix-darwin 26.05 replaced homebrew.brewPrefix (the bin dir) with
    # homebrew.prefix (`brew --prefix`), hence the explicit /bin.
    if [ -f "${config.homebrew.prefix}/bin/brew" ]; then
      # brew 6 refuses to load formulae from third-party taps until the tap
      # is explicitly trusted (installing one can execute arbitrary code).
      # Trust exactly the taps this repo declares, and nothing else: the
      # check stays live for anything not in `homebrew.taps`, and the
      # acknowledgement lives in git history rather than in per-machine
      # state a rebuilt Mac would silently lose. `|| true` because older
      # brews have no `trust` subcommand.
      ${lib.concatMapStringsSep "\n" (tap: ''
        PATH="${config.homebrew.prefix}/bin:$PATH" \
        sudo --user=${lib.escapeShellArg config.homebrew.user} --set-home \
          brew trust ${lib.escapeShellArg tap.name} >/dev/null 2>&1 || true
      '')
      config.homebrew.taps}

      # Same invocation as upstream nix-darwin 26.05.
      PATH="${config.homebrew.prefix}/bin:${lib.makeBinPath [pkgs.mas]}:$PATH" \
      sudo \
        --preserve-env=PATH \
        --user=${lib.escapeShellArg config.homebrew.user} \
        --set-home \
        env ${config.homebrew.onActivation.brewBundleCmd}
    else
      echo -e "\e[1;31merror: Homebrew is not installed, skipping...\e[0m" >&2
    fi
  '';

  homebrew = {
    enable = true;
    onActivation = {
      # "uninstall" removes anything installed that this allowlist doesn't
      # declare (apps' prefs/support files are kept — that would be "zap").
      # Anything worth keeping must be listed below or it disappears on the
      # next activation of that host.
      cleanup = "uninstall"; # ← "zap" | "uninstall" (cleanup), "none" (safe)
      # Don't auto-update on rebuild: avoids the giant "New Formulae"/"New
      # Casks" dump (and keeps rebuilds reproducible).
      autoUpdate = false;
      # Rebuilds only converge to this config (install missing, cleanup
      # undeclared) — they never upgrade what's installed. That keeps
      # `just` fast and deterministic, avoids one bad cask download failing
      # the whole activation, and can't upgrade OrbStack out from under the
      # mini's containers mid-switch. Upgrade deliberately instead:
      # `brew upgrade && mas upgrade`.
      upgrade = false;
    };
    global = {
      autoUpdate = false;
      brewfile = true;
    };

    brews =
      [
        "mas" # keep brew's mas current; nix's pkgs.mas is only the PATH fallback
        # Phase 4 apple bridge: fast EventKit reads (events + reminders).
        # Deliberately brew, not nix (not in nixpkgs) — and the TCC grant
        # keys on this stable binary, surviving nix env rebuilds.
        "ical-buddy"
      ]
      ++ lib.optionals (!isServer) [
        # darwin/desktop/skhd.nix writes ~/.config/skhd/skhdrc and bootstraps
        # the service on every workstation Mac.
        "jackielii/tap/my-skhd"
        "opencode"
        # 2026-08-30 formulae curation (mini converge): everything else on the
        # old installed set was either nix-duplicated (git, gh, btop, go, nmap,
        # wget, iperf3, fastfetch, … — see common-packages.nix) or runtime
        # cruft nix manages better (php, node, nvm, python@). These two are
        # macOS-specific and not in nixpkgs' closure here:
        "mactop" # Apple-Silicon per-core/GPU top
        "screenresolution"
      ];
    taps = [
      "jackielii/tap" # my-skhd; kept on the mini too, a tap alone installs nothing
      # Kept from the 2026-08-30 mini cleanup (deliberately NOT untapped):
      "hpedrorodrigues/tools"
      "nikitabobko/tap"
      # Deliberately allowed to untap: mongodb/brew, theboredteam/* (with
      # its boring-notch cask), and the deprecated homebrew/bundle,
      # homebrew/services, github/gh — those three are absorbed into brew
      # core and re-declaring them can error on modern brews.
    ];

    # Two lists: what every Mac gets, and the desktop set for the Macs
    # someone sits at. The mini stopped being a desktop when m5 took over
    # (2026-12), so it gets the first list only. Before adding to that list,
    # remember `brew bundle` is all-or-nothing: one rotted vendor download URL
    # fails the whole activation (the pinned fastmail 1.0.7 404ing blocked a
    # mini switch on 2026-08-09). onActivation.cleanup is "uninstall", so
    # removing an entry (or leaving an installed app undeclared) removes the
    # app on that host's next activation.
    casks =
      [
        # Container runtime. The mini needs it: the notam_server GitHub runner
        # there deploys with docker-compose.
        "orbstack"
        "fastmail" # kept on the mini by choice
        "git-credential-manager" # the mini's own git config points at it
        # The mini's vault bridge and podcast watcher read the iCloud vault.
        "obsidian"
      ]
      ++ lib.optionals (!isServer) [
        "karabiner-elements" # configured by darwin/desktop/karabiner.nix
        "swiftbar" # configured by darwin/desktop/swiftbar-config.nix
        "balenaetcher"
        "brave-browser"
        # Menu bar calendar, picked over itsycal in the 2026-09 trial. It reads
        # Reminders as well as Calendars, so a wedged remindd blanks its whole
        # event list (macOS 27 bug, 2026-09-16: `killall syncdefaultsd`).
        "calendr"
        "chatgpt"
        "citrix-workspace"
        "claude"
        "cmux" # Ghostty-based terminal with agent tabs/notifications
        "codexbar"
        "cursor"
        "default-folder-x"
        "desktoppr" # Command-line wallpaper manager
        "discord"
        # 2026-08-30 mini-converge keepers: previously installed, now declared
        # so cleanup keeps them. Deliberately dropped in the same pass (will
        # uninstall wherever present): boring-notch, iterm2, utm, warp,
        # grammarly-desktop, zoom, raycast.
        # 2026-09-02: two of those keepers dropped again after they broke the
        # mbp switch. docker-desktop: its cask links
        # /usr/local/bin/docker-credential-osxkeychain, which OrbStack already owns
        # on every host, so the install can never succeed. dockutil: no longer
        # a cask upstream (formula only) and nothing here uses it. Both get
        # uninstalled from the mini by cleanup on its next activation.

        # draw.io Desktop — the only draw.io now. It bundles its own copy
        # of the editor and talks to nothing but itself (upstream disables
        # all external connections; DRAWIO_DISABLE_UPDATE=true kills even
        # the version check). The self-hosted container on nixos-infra was
        # retired 2026-10-14: the editor runs entirely client-side, so the
        # VM was spending a JVM + tailnet sidecar to serve static files that
        # loaded slower (~14 s, hairpin via the ISP) than this app. iPad,
        # if ever needed: app.diagrams.net has the same client-side model.
        "drawio"
        "fluidvoice" # voice-to-text dictation; installed by hand on mbp 2026-09-13
        "ghostty"
        "google-chrome"
        "google-gemini"
        "helium-browser" # ungoogled-chromium based; trial alongside Vivaldi (2026-11)
        "launchbar"
        "libreoffice"
        "licecap"
        "lm-studio"
        "microsoft-auto-update"
        "microsoft-teams"
        "netnewswire"
        "openclip" # open-source selected-text popup; replaced popclip 2026-11-14
        "opencode-desktop"
        "rectangle"
        "reminders-menubar"
        "remoteviewer"
        "sf-symbols"
        "steam"
        "syntax-highlight"
        "telegram" # native macOS client — desktop surface for the Hermes bot
        "thaw" # menu bar manager, maintained fork of the abandoned jordanbaird-ice
        "unifi-identity-endpoint"
        "vivaldi"
        "whatcable"
        "xnapper"
        # T3 Code desktop client. Self-updating beta, hence the cask rather
        # than nixpkgs' t3code (store-pinned, so its updater can't apply). The
        # mini runs only the t3agent server daemon (darwin/mini/t3-server.nix),
        # which does not use this app.
        "t3-code"
      ];

    # Skipped on the server (mini): mas-cli installs trip over Spotlight
    # indexing on that host, and a headless monitoring box has no use for
    # Keynote or Fantastical anyway. This was a hand-edit living
    # uncommitted in the mini's checkout since 2026-01; gating it on the
    # machine registry is the same fix the repo already uses for
    # laptop-only settings (see darwin/laptop-defaults.nix).
    masApps = lib.mkIf (!isServer) ({
      "1Blocker" = 1365531024;
      "Actions" = 1586435171;
      "Airport Madness 3D Volume 2" = 1321684059;
      "Calca" = 635758264;
      "Drafts" = 1435957248;
      "Fantastical" = 975937182;
      "Goodnotes" = 1444383602;
      "iMovie" = 408981434;
      # Keynote/Numbers/Pages use Apple's newer unified store IDs (the
      # current 15.x versions); the old 409183694/409203825/409201541
      # receipts are stale 14.5 copies that cleanup is expected to remove.
      "Keynote" = 361285480;
      "MindNode" = 6446116532;
      "Mona" = 1659154653;
      "Numbers" = 361304891;
      "Obsidian Web Clipper" = 6720708363;
      "Okta Verify" = 490179405;
      "OmniFocus" = 1346203938;
      "Pages" = 361309726;
      "PDF Expert" = 1055273043;
      "RegEx Lab" = 1252988123;
      "TestFlight" = 899247664;
      "Unforgetful" = 6785630295;
      "Xcode" = 497799835;
    }
    # `mas` cannot install these on a new Mac: four left the App Store, three
    # are Apple Arcade games. One failure aborts the whole activation, so m5
    # leaves them out. They stay listed for the other Macs because cleanup
    # would uninstall any copy there, and `mas` could not put it back.
    # To have one on m5, install it by hand, THEN list it for m5.
    // lib.optionalAttrs (config.networking.hostName != "m5") {
      "Affinity Photo" = 824183456;
      "Affinity Publisher" = 881418622;
      "BloonsTD6+" = 1584423325;
      "Dynamo" = 1445910651;
      "iThoughtsX" = 720669838;
      "Mini Metro+" = 1550663539;
      "The Lost City" = 1538650027;
    });
  };
}
