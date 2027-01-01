# bball — tonight's and this week's local basketball games as plain text, for
# the iPhone Shortcuts "Local games" and "Ask Hoops". bball/server.py runs the
# SwiftBar plugin from the pinned swiftbar_plugins input, so the answers match
# the Macs' menu and move with the same `nix flake update swiftbar_plugins`.
#
#   http://nixos-infra-1.jaguar-duckbill.ts.net:8092/today   spoken summary
#   http://nixos-infra-1.jaguar-duckbill.ts.net:8092/week    7-day context for
#                                                            "Use Model"
#
# WHY HTTP and not the mini's SSH setup (hosts/darwin/mini/bball-shortcut.nix):
# this VM runs Tailscale SSH, which answers port 22 on the tailnet itself and
# never reads authorized_keys, so a forced command would not be enforced. A
# read-only page of public schedules needs no key on the phone at all.
#
# Reachability: same as hn-summaries.nix. Binds all interfaces, but the
# firewall trusts tailscale0 only. Never add the port to allowedTCPPorts.
#
# Disable: remove ./bball.nix from default.nix imports and its gatus.nix check,
# then deploy. State to delete: /var/cache/private/bball.
{
  inputs,
  pkgs,
  ...
}: let
  # Free on the VM (`ss -ltn`, 2027-01-01). gatus.nix polls it by number;
  # change both together.
  port = 8092;
  # The plugin's own dependency list (its PEP 723 header).
  pyEnv = pkgs.python3.withPackages (ps: [ps.aiohttp ps.beautifulsoup4 ps.truststore]);
in {
  systemd.services.bball = {
    description = "Local basketball games as text for the iPhone Shortcuts";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target"];
    wants = ["network-online.target"];

    environment = {
      BBALL_SCRIPT = "${inputs.swiftbar_plugins}/bball.6h.py";
      BBALL_PORT = toString port;
      # The plugin's last-good data, shown when a site is down.
      XDG_CACHE_HOME = "/var/cache/bball";
      HOME = "/var/cache/bball";
    };

    # Unit-level, not serviceConfig — see easy-afd.nix for why.
    startLimitBurst = 5;
    startLimitIntervalSec = 60;

    # Same set as hn-summaries.nix: it only talks HTTP(S).
    serviceConfig = {
      DynamicUser = true;
      CacheDirectory = "bball";
      ExecStart = "${pyEnv}/bin/python3 ${./bball/server.py}";
      Restart = "always";
      RestartSec = "5s";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
    };
  };
}
