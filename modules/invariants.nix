# Fleet invariants: the rules every host must keep, as eval-time assertions.
# Imported by both mkDarwin and mkNixos (lib/helpers.nix), so a broken rule
# fails `just build` on a Mac and the Eval CI job (which forces every host's
# drvPath) before anything ships. SECURITY: if one of these fires, fix the
# config; don't relax the rule. A deliberate exception goes in the matching
# allowlist below, with the reason next to it.
{
  config,
  lib,
  options,
  inputs,
  machine,
  username,
  ...
}: let
  host = machine.hostname;
  isNixos = machine.type == "nixos";

  # ── stateVersion pins ────────────────────────────────────────────────────
  # Each host's system and Home Manager stateVersion as installed. They gate
  # stateful data migrations, not features, so bumping one on a running
  # machine can silently break the data it guards. NEVER change a value
  # here; a new host adds its own line with the release it was installed
  # with. `home` only for hosts that run Home Manager.
  pinnedStateVersions = {
    mbp = {
      system = 5;
      home = "24.05";
    };
    mini = {
      system = 5;
      home = "24.05";
    };
    air = {
      system = 5;
      home = "24.05";
    };
    nixos-infra.system = "25.11";
    t3-code.system = "26.05";
  };
  pin = pinnedStateVersions.${host} or null;
  homeStateVersion =
    if config ? home-manager
    then config.home-manager.users.${username}.home.stateVersion
    else null;

  # ── Network exposure (NixOS) ─────────────────────────────────────────────
  # Services bind to localhost or the tailnet, never the LAN or WAN. The
  # firewall (nixos-common.nix) is the backstop; these rules catch the ways
  # around it at the source.

  # `services.<name>.openFirewall`, when set by any module (default-only
  # values are skipped: reading every service's config aborts on renamed
  # options, the options tree does not). Allowlisted: openssh, whose
  # default (true) is the LAN SSH fallback the port rule below allows.
  openFirewallAllowlist = ["openssh"];
  openFirewallServices = lib.filter (
    n:
      (options.services.${n}.openFirewall.highestPrio or 1500)
      < 1500
      && config.services.${n}.openFirewall
      && !lib.elem n openFirewallAllowlist
  ) (lib.attrNames options.services);

  # Listen addresses: the options in this repo that take one, plus every
  # systemd unit's command line (catches `--bind 0.0.0.0:…` style flags).
  # An unset Hermes host means "every interface", so null counts as wildcard.
  # Not covered: binds inside app source (hn-summaries/server.py binds
  # 0.0.0.0 and :: in Python; the firewall keeps it tailnet-only).
  isWildcard = a: a == null || lib.elem a ["" "0.0.0.0" "::" "[::]"];
  unitText = s: toString (s.serviceConfig.ExecStart or "") + " " + (s.script or "");
  wildcardBinds =
    lib.optionalAttrs config.services.gatus.enable {
      gatus = isWildcard (config.services.gatus.settings.web.address or null);
    }
    # tell-hermes.nix: the container shares the host network, so these
    # listeners face whatever the host faces.
    // lib.mapAttrs' (n: p: lib.nameValuePair "hermes-${n}" (isWildcard (p.host or null)))
    (lib.filterAttrs (n: p: lib.elem n ["api_server" "webhook"] && (p.enabled or false))
      (config.services.hermes-agent.settings.platforms or {}))
    // lib.mapAttrs' (n: s: let
      t = unitText s;
    in
      lib.nameValuePair "systemd:${n}" (contains "0.0.0.0" t || contains "[::]" t))
    config.systemd.services;
  # Existing all-interface binds, kept tailnet-only by the firewall trusting
  # tailscale0 alone. Each is a decision to revisit, not a pattern to copy.
  wildcardBindAllowlist = [
    # Gatus web.address = 0.0.0.0 (gatus.nix): the ts-status sidecar reaches
    # it over the Docker bridge, which loopback would not serve.
    "gatus"
    # gunicorn --bind 0.0.0.0:8000 (easy-afd.nix), mirroring the app repo's
    # serve.sh; nginx (proxy.nix) proxies to it on 127.0.0.1:8000.
    "systemd:easy-afd"
  ];
  badWildcardBinds = lib.attrNames (lib.filterAttrs (n: bad: bad && !lib.elem n wildcardBindAllowlist) wildcardBinds);

  # Docker published ports. Docker writes its own iptables rules ahead of
  # the NixOS firewall, so `8080:80` is reachable from the LAN no matter
  # what the firewall says. Publish on loopback or a tailnet IP only.
  # Compose files have no YAML parser at eval time, so this matches
  # short-syntax port lines ("8080:80", "127.0.0.1:8880:8880") and flags
  # long-syntax `published:` outright; a bare container port ("- 80") is
  # not caught.
  portLine = ''[[:space:]]*-[[:space:]]*["']?(([[][0-9a-fA-F:]*[]]|[0-9.]+):)?[0-9]+(-[0-9]+)?:[0-9]+(-[0-9]+)?(/(tcp|udp))?["']?[[:space:]]*(#.*)?'';
  privateBind = ''[[:space:]]*-?[[:space:]]*["']?(127\.0\.0\.1|[[]::1[]]|100\.[0-9.]+):.*'';
  exposedPort = l:
    (builtins.match portLine l != null && builtins.match privateBind l == null)
    || builtins.match "[[:space:]]*published:.*" l != null;
  exposedPortsIn = text: lib.filter exposedPort (lib.splitString "\n" text);
  publishedPorts =
    lib.mapAttrs' (n: s: lib.nameValuePair "compose stack ${n}" (exposedPortsIn (builtins.readFile s.composeFile)))
    (config.majordouble.composeStacks or {})
    // lib.mapAttrs' (n: c: lib.nameValuePair "oci container ${n}" (lib.filter (p: exposedPort "- ${p}") c.ports))
    (config.virtualisation.oci-containers.containers or {});
  badPublishedPorts = lib.filterAttrs (_: ls: ls != []) publishedPorts;

  # ── Secrets (repo-wide) ──────────────────────────────────────────────────
  # Secret values live only in sops files under secrets/ and reach hosts as
  # /run/secrets paths. Cheap, low-noise check over the flake source (git-
  # tracked files): everything under secrets/ is sops-encrypted, and nothing
  # else holds a private key. Split strings so this file doesn't match.
  src = toString inputs.self;
  repoFiles = map (p: lib.removePrefix "${src}/" (toString p)) (lib.filesystem.listFilesRecursive inputs.self);
  # readFile can't hold NUL bytes, so binaries are skipped.
  textFiles = lib.filter (f: builtins.match ".*\\.(png|jpe?g|gif|ico|icns|pdf|zip|gz)" f == null) repoFiles;
  read = f: builtins.readFile "${src}/${f}";
  # Not lib.hasInfix: its ".*x.*" match overflows the regex stack on large
  # files (flake.lock). split searches instead of matching the whole text.
  contains = needle: text: lib.length (builtins.split (lib.escapeRegex needle) text) > 1;
  unencryptedSecrets = lib.filter (f: lib.hasPrefix "secrets/" f && !(contains "\nsops:\n" (read f) && contains "ENC[" (read f))) textFiles;
  keyMarkers = [("PRIVATE" + " KEY-----") ("AGE-SECRET" + "-KEY-1")];
  strayKeys = lib.filter (f: !lib.hasPrefix "secrets/" f && lib.any (m: contains m (read f)) keyMarkers) textFiles;
in {
  assertions =
    [
      {
        assertion = pin != null;
        message = "${host}: no stateVersion pin in modules/invariants.nix. Add one with the release this host was installed with.";
      }
      {
        assertion = pin == null || config.system.stateVersion == pin.system;
        message = "${host}: system.stateVersion is ${toString config.system.stateVersion}, pinned at ${toString pin.system}. Never change it on an existing machine (modules/invariants.nix).";
      }
      {
        assertion = pin == null || homeStateVersion == (pin.home or null);
        message = "${host}: home.stateVersion is ${toString homeStateVersion}, pinned at ${toString (pin.home or null)}. Never change it on an existing machine (modules/invariants.nix).";
      }
      {
        assertion = unencryptedSecrets == [];
        message = "${host}: not sops-encrypted: ${toString unencryptedSecrets}. Files under secrets/ must be edited with `sops`, never written in plaintext.";
      }
      {
        assertion = strayKeys == [];
        message = "${host}: private key material outside secrets/: ${toString strayKeys}. Move it into a sops file and reference it by path.";
      }
    ]
    # NixOS only: these options don't exist on nix-darwin.
    ++ lib.optionals isNixos (let
      fw = config.networking.firewall;
    in [
      {
        assertion = fw.enable;
        message = "${host}: the firewall must stay enabled (tailnet-only baseline, nixos-common.nix).";
      }
      {
        # NixOS adds lo itself.
        assertion = lib.subtractLists ["lo"] fw.trustedInterfaces == ["tailscale0"];
        message = "${host}: the firewall may trust only tailscale0, not ${toString fw.trustedInterfaces}.";
      }
      {
        # 22 is the LAN SSH fallback for when tailscaled is down. Docker-range
        # iptables rules in extraCommands (gatus.nix, proxy.nix) are not
        # covered: they open ports to containers on the box, not to the LAN.
        assertion =
          lib.subtractLists [22] fw.allowedTCPPorts
          == []
          && fw.allowedUDPPorts == []
          && fw.allowedTCPPortRanges == []
          && fw.allowedUDPPortRanges == []
          && lib.all (i: i == "tailscale0") (lib.attrNames fw.interfaces);
        message = "${host}: a firewall port is open beyond LAN SSH (22). Serve it on the tailnet instead.";
      }
      {
        assertion = openFirewallServices == [];
        message = "${host}: openFirewall = true on ${toString openFirewallServices} opens it to the LAN. Serve it on the tailnet instead.";
      }
      {
        assertion = badWildcardBinds == [];
        message = "${host}: listens on every interface: ${toString badWildcardBinds}. Bind 127.0.0.1 (behind a ts-* sidecar) or the tailnet; see wildcardBindAllowlist in modules/invariants.nix.";
      }
      {
        assertion = badPublishedPorts == {};
        message = "${host}: Docker publishes ports on every interface, bypassing the firewall: ${lib.concatStringsSep "; " (lib.mapAttrsToList (n: ls: "${n}: ${lib.concatMapStringsSep ", " lib.trim ls}") badPublishedPorts)}. Use 127.0.0.1:host:container.";
      }
      {
        assertion = config.services.openssh.settings.PasswordAuthentication == false;
        message = "${host}: SSH password auth must stay off.";
      }
      {
        assertion = config.services.tailscale.enable;
        message = "${host}: Tailscale must stay enabled; it is the only remote path.";
      }
    ]);
}
