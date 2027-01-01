# Gatus — the homelab's monitor and status page, https://status.jaguar-duckbill.ts.net.
# Replaced Uptime Kuma on 2026-09-06 after a side-by-side trial; the
# inventory, mapping and comparison are in docs/GATUS-EVAL.md.
#
# Shape: a native systemd service (upstream services.gatus module) fronted
# by a Tailscale sidecar container (ts-status in stacks/homelab) that gives
# it a tailnet name and a Let's Encrypt cert, the same way Actual Budget
# and the other containers are exposed. Because Gatus is native rather
# than a container sharing the sidecar's network namespace, two things the
# other sidecars don't need appear below: the sidecar reaches Gatus over
# Docker's bridge (hence the firewall rule) and its serve.json proxies to
# host.docker.internal instead of loopback (declared via sidecars.nix).
#
# What Gatus cannot see from here is this VM dying — it shares the VM's
# fate, and so does ntfy. healthchecks.nix covers that from outside.
#
# ICMP checks: the upstream module already grants CAP_NET_RAW via
# AmbientCapabilities + CapabilityBoundingSet (see
# nixos/modules/services/monitoring/gatus.nix in nixpkgs). That is the one
# slice of root needed to open raw sockets for ping; the process otherwise
# runs as an unprivileged DynamicUser with NoNewPrivileges. Nothing to add.
#
# Disable: remove ./gatus.nix from default.nix imports and the ts-status
# service from stacks/homelab/docker-compose.yml, deploy. State to delete
# afterwards: /var/lib/private/gatus and /srv/homelab/ts-status (the
# sidecar's tailnet identity — also remove the node in the admin console).
{
  config,
  lib,
  pkgs,
  ...
}: let
  ntfy = "https://ntfy.jaguar-duckbill.ts.net";
  statusUrl = "https://status.jaguar-duckbill.ts.net";

  # Accept any 2xx, following redirects (adguard answers 302 → 200).
  http2xx = ["[STATUS] >= 200" "[STATUS] < 300"];

  # The TLS cert has more than a week left. Every cert checked with this
  # renews itself with about a third of its lifetime to go: NixOS ACME's
  # lego --dynamic for the hdgs.me names (proxy.nix, bj-drill.nix), and
  # tailscaled for the sidecars. That is 30 days on today's 90-day Let's
  # Encrypt certs and still 15 on the 45-day ones LE plans by 2028, so a
  # healthy cert never gets near a week. Failing this means renewal has
  # been broken for a week or more, with a week left to fix it before
  # browsers refuse the site. (A failed renewal itself pages nowhere.)
  certValid = "[CERTIFICATE_EXPIRATION] > 168h";

  # One alert channel for everything; thresholds come from default-alert.
  alerts = [{type = "ntfy";}];

  # 60 s interval, 45 s timeout. "Retries" are the alert's
  # failure-threshold of 3: three consecutive failures before paging.
  http = group: name: url: extraConditions: {
    inherit group name url alerts;
    interval = "60s";
    client.timeout = "45s";
    conditions = http2xx ++ extraConditions;
  };

  # Same 45 s timeout as http: ping's default is 10 s, which a tailnet
  # path relayed through DERP instead of direct can intermittently exceed
  # and page on a healthy box.
  icmp = group: name: host: {
    inherit group name alerts;
    url = "icmp://${host}";
    interval = "60s";
    client.timeout = "45s";
    conditions = ["[CONNECTED] == true"];
  };

  # Body of the page notify-failure@ sends: the failed unit's own words.
  # Its processes' output over the last three hours (long enough to span
  # a unit's Restart= retries), without Python traceback frames, cut down
  # to the lines that look like errors — or the last few lines of
  # anything, for a unit that fails without saying why. _SYSTEMD_UNIT
  # rather than -u so systemd's own "Failed with result" lines, which say
  # nothing the title doesn't, stay out.
  notifyFailure = pkgs.writeShellScript "notify-failure" ''
    set -u
    unit=$1
    out=$(${lib.getExe' pkgs.systemd "journalctl"} "_SYSTEMD_UNIT=$unit" \
        --since=-3h --output=cat --no-pager 2>/dev/null \
      | ${lib.getExe pkgs.gnugrep} -v -e '^[[:space:]]' -e '^Traceback')
    log=$(printf '%s\n' "$out" \
      | ${lib.getExe pkgs.gnugrep} -i -E 'fail|error|exception|denied|refused|not found' \
      | ${lib.getExe' pkgs.coreutils "tail"} -n 8)
    [ -n "$log" ] || log=$(printf '%s\n' "$out" | ${lib.getExe' pkgs.coreutils "tail"} -n 8)
    [ -n "$log" ] || log="No output captured. journalctl -u $unit"
    ${lib.getExe pkgs.curl} -fsS -m 15 --retry 3 --retry-delay 5 \
      -H "Title: $unit failed on nixos-infra" \
      -H "Priority: 4" \
      -H "Tags: warning" \
      -H "Click: ${statusUrl}" \
      --data-binary "$log" \
      "${ntfy}/$GATUS_NTFY_TOPIC" >/dev/null
  '';
in {
  # Dotenv blob: GATUS_NTFY_TOPIC, GATUS_REFRESH_TOKEN. Gatus expands
  # ''${VAR} in its YAML at startup, so the rendered config in /nix/store
  # carries only placeholders. restartUnits for the same reason as
  # easy-afd-env (default.nix): systemd doesn't notice EnvironmentFile
  # content changes on its own.
  sops.secrets.gatus-env.restartUnits = ["gatus.service"];

  services.gatus = {
    enable = true;
    environmentFile = config.sops.secrets.gatus-env.path;
    # openFirewall stays false (default): it would open 8080 on the LAN.
    settings = {
      # Binds all interfaces, but the firewall only trusts tailscale0 (plus
      # the Docker-range rule below), so this is tailnet-only — same
      # arrangement as easy-afd on :8000.
      web = {
        address = "0.0.0.0";
        port = 8080;
      };

      # SQLite under the unit's StateDirectory (/var/lib/gatus →
      # /var/lib/private/gatus because of DynamicUser). Deliberately not
      # backed up: it is only check history, and the config is this file.
      storage = {
        type = "sqlite";
        path = "/var/lib/gatus/data.db";
        caching = true;
      };

      ui = {
        title = "Homelab | Gatus";
        # Groups are boxes (below); opening grouped means each section
        # header answers "is this machine OK?" at a glance.
        default-sort-by = "group";
      };

      # ntfy is tailnet-only, so the topic name isn't really a secret, but
      # it lives in sops alongside the heartbeat token for tidiness.
      # priority is ntfy's 1-5 scale; a string here crashes Gatus at start.
      alerting.ntfy = {
        url = ntfy;
        topic = "\${GATUS_NTFY_TOPIC}";
        priority = 4;
        click = statusUrl;
        default-alert = {
          failure-threshold = 3;
          success-threshold = 2;
          send-on-resolved = true;
        };
      };

      # One group per box being watched.
      endpoints =
        [
          # The always-on Mac (Hermes bridges). Reachability only; its
          # services are checked by the sentinel in hermes-sentinel.nix.
          # failure-threshold 5 (vs the default 3) because this is a
          # reachability-only ping over the tailnet; a real outage is still
          # paged, just after ~5 min instead of ~3.
          ((icmp "mini" "ping" "100.122.244.86")
            // {
              alerts = [
                {
                  type = "ntfy";
                  failure-threshold = 5;
                }
              ];
            })
          # The mini's T3 Code server (hosts/darwin/mini/t3-server.nix), via
          # its tailscale serve port, so the daemon, the launcher and the
          # serve config are exercised together. Same threshold 5 as the
          # ping above: a locked mini after a power cut fails both.
          ((http "mini" "t3-server" "https://mini.jaguar-duckbill.ts.net:8324/" [])
            // {
              alerts = [
                {
                  type = "ntfy";
                  failure-threshold = 5;
                }
              ];
            })
          # The T3 Code VM (hosts/nixos/t3-code). Reachability only, same
          # threshold 5 as the Macs' tailnet pings. Its app is a user
          # service behind `tailscale serve`, outside Nix, so there is no
          # stable endpoint to poll beyond the box itself.
          ((icmp "t3-code" "ping" "100.116.99.114")
            // {
              alerts = [
                {
                  type = "ntfy";
                  failure-threshold = 5;
                }
              ];
            })
          # hp-mini, the Proxmox host under both VMs (tailnet name
          # `hypervisor`). This VM runs on it, so a dead hp-mini takes Gatus
          # down too and healthchecks.nix pages instead; this check only
          # catches the host's own tailscaled dropping off while the VMs run.
          ((icmp "hp-mini" "ping" "100.85.97.50")
            // {
              alerts = [
                {
                  type = "ntfy";
                  failure-threshold = 5;
                }
              ];
            })

          # UNAS Pro 8 on the LAN — backup and Data share target.
          (icmp "nas" "ping" "192.168.1.142")
          # Home Assistant Yellow — the house. A separate box, so unlike the
          # VM's own services Gatus can genuinely observe it dying; no
          # dead-man needed. Both checks deliberately go over the tailnet:
          # they exercise the Tailscale add-on, the only remote path to the
          # box. Plain HTTP on :8123 on purpose — the tailnet is WireGuard-
          # encrypted end to end, and the add-on's Tailscale Serve (HTTPS on
          # 443) failed to start in 0.30.0 so it is left disabled; see
          # docs/HOME-ASSISTANT.md. /manifest.json answers 200 without auth,
          # so no long-lived HA token has to live in sops just to monitor it.
          (icmp "yellow" "ping" "100.100.120.31")
          (http "yellow" "home-assistant" "http://homeassistant.jaguar-duckbill.ts.net:8123/manifest.json" [])
          # This VM's services, all through their tailnet/public names so
          # DNS, the sidecar, TLS and the app are exercised together.
          (http "nixos-infra" "actual-budget" "https://budget.jaguar-duckbill.ts.net" [])
          (http "nixos-infra" "ntfy" "http://ntfy.jaguar-duckbill.ts.net/dashboard" [])
          (http "nixos-infra" "adguard" "https://adguard.jaguar-duckbill.ts.net" [])
          (http "nixos-infra" "homepage" "https://homepage.jaguar-duckbill.ts.net" [])
          (http "nixos-infra" "librespeed" "https://librespeed.jaguar-duckbill.ts.net" [certValid])
          (http "nixos-infra" "metube" "https://metube.jaguar-duckbill.ts.net" [])
        ]
        # Every sidecar declared in sidecars.nix with a gatus name
        # (changedetection, stirling-pdf, ...).
        ++ lib.mapAttrsToList
        (name: s: http "nixos-infra" s.gatus "https://${name}.jaguar-duckbill.ts.net" s.conditions)
        (lib.filterAttrs (_: s: s.gatus != null) config.homelab.sidecars)
        ++ [
          # hn-summaries is native with no sidecar, so its tailnet name goes
          # straight to the port (8090, set in hn-summaries.nix). [BODY].ok
          # proves the app answered, not just that the socket is open.
          (http "nixos-infra" "hn-summaries" "http://nixos-infra-1.jaguar-duckbill.ts.net:8090/healthz" ["[BODY].ok == true"])
          # bball (8092, set in bball.nix): red after the plugin failed to answer a
          # Shortcut. The check never runs the plugin itself.
          (http "nixos-infra" "bball" "http://nixos-infra-1.jaguar-duckbill.ts.net:8092/healthz" ["[BODY].ok == true"])
          # Public name: DNS + nginx + the LE cert + the app in one poll.
          (http "nixos-infra" "easy-afd" "https://afd.hdgs.me/healthz" [certValid])
          # Static site (bj-drill.nix): the title proves nginx is serving
          # the app, not a default page.
          (http "nixos-infra" "bj-drill" "https://21.hdgs.me/" ["[BODY] == pat(*Basic Strategy Drill*)" certValid])
          # Its hand log (bj-drill-api): answers through nginx, so this also
          # proves the /api/ proxy, and [BODY].ok only comes from the app.
          (http "nixos-infra" "bj-drill-api" "https://21.hdgs.me/api/healthz" ["[BODY].ok == true"])
          # The hdgs.me registration itself. If it lapses, afd, 21 and the
          # Fastmail mail go with it. .me has no RDAP server, so Gatus falls
          # back to WHOIS (whois.nic.me), which its whois library parses —
          # checked against .me domains with the version Gatus 5.36 vendors,
          # 2026-12-05. It has to be the bare domain: for a subdomain that
          # lookup returns no date and no error, which reads as "expired",
          # so this can't ride on the afd check. The HTTP answer is ignored
          # (only conditions decide), so the apex needs no website.
          # 1h because Gatus refuses [DOMAIN_EXPIRATION] under 5m; it caches
          # the WHOIS answer for days regardless. A week, like certValid:
          # if this pages in a normal year, the registrar auto-renews later
          # than that — lower it then.
          {
            group = "nixos-infra";
            name = "hdgs.me-domain";
            url = "https://hdgs.me";
            interval = "1h";
            client.timeout = "45s";
            conditions = ["[DOMAIN_EXPIRATION] > 168h"];
            inherit alerts;
          }
          # Is Easy A/FD's data current? Same URL as the check above, which
          # only asks whether the app answers — and it answers 200 with
          # five-week-old data, as it did through September 2026. The app
          # knows which FAA cycle it holds and which is in force; this
          # asks it. A state check, so unlike the heartbeat below it
          # cannot be reset by a Gatus restart.
          #
          # 15 min x 12 = 3 h before paging: on changeover day the flags
          # are false from local midnight until the nightly refresh lands
          # (within the hour, see the timer in easy-afd.nix), and that
          # hour is normal. A refresh that outright fails pages on its
          # own within the hour through notify-failure@; this is for the
          # data being stale while everything claims to have worked.
          {
            group = "nixos-infra";
            name = "easy-afd-data";
            url = "https://afd.hdgs.me/healthz";
            interval = "15m";
            client.timeout = "45s";
            conditions = [
              "[STATUS] == 200"
              "[BODY].data.nasr_cycle_current == true"
              "[BODY].data.dtpp_cycle_current == true"
            ];
            alerts = [
              {
                type = "ntfy";
                failure-threshold = 12;
                success-threshold = 1;
                description = "Easy A/FD is serving an expired FAA data cycle";
              }
            ];
          }
        ];

      # Dead-man switch for the nightly Easy A/FD data refresh. The refresh
      # script in easy-afd.nix POSTs here on success (bearer token from the
      # shared GATUS_REFRESH_TOKEN); no POST for 36 h means it has not
      # completed a run since the night before last.
      # Key derived by Gatus from group + name: nixos-infra_easy-afd-refresh.
      #
      # The backstop, not the alarm. A failed run pages by itself
      # (notify-failure@) and stale data pages through easy-afd-data
      # above; what only this can see is a refresh that never started —
      # timer gone, unit masked, notifier broken.
      #
      # failure-threshold 1, not the default 3: here the window *is* the
      # tolerance, and each further "failure" is another whole window.
      # At 192 h x 3 this needed 24 days of silence to page — longer,
      # because Gatus restarts the window whenever it restarts, and a
      # deploy restarts Gatus. That, plus the 200 above, is how a refresh
      # that failed every week from 2026-09-07 went unreported until
      # someone looked at the site in October. A restart can still delay
      # this alert by up to one window; at 36 h that is tolerable.
      external-endpoints = [
        {
          group = "nixos-infra";
          name = "easy-afd-refresh";
          token = "\${GATUS_REFRESH_TOKEN}";
          heartbeat.interval = "36h";
          alerts = [
            {
              type = "ntfy";
              failure-threshold = 1;
              success-threshold = 1;
              description = "No successful Easy A/FD data refresh in 36 hours";
            }
          ];
        }
      ];
    };
  };

  # OnFailure= target for any unit on this host:
  #
  #   systemd.services.<name>.onFailure = ["notify-failure@%n.service"];
  #
  # pages the `gatus` ntfy topic with the unit's name and its last error
  # lines. For failures Gatus cannot see from outside — a oneshot that
  # exits non-zero is invisible to an HTTP poll, and a heartbeat only
  # shows that *something* stopped succeeding, long afterwards. Lives
  # here because this file owns the alert channel. %i is the failing
  # unit's full name; the topic comes from gatus-env so this cannot
  # drift from where Gatus itself alerts.
  #
  # Used by: easy-afd-refresh (easy-afd.nix).
  # Disable for a unit: drop its onFailure line.
  systemd.services."notify-failure@" = {
    description = "Page ntfy: %i failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notifyFailure} %i";
      EnvironmentFile = config.sops.secrets.gatus-env.path;
      # Needs to read the journal and reach ntfy, nothing else.
      DynamicUser = true;
      SupplementaryGroups = ["systemd-journal"];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
    };
  };

  # The sidecar talks to Gatus over the compose project's bridge
  # (homelab_default, 172.19.0.0/16). The firewall trusts tailscale0 only,
  # and Docker bridges are not tailscale0, so without this the proxy gets
  # "connection refused". Scoped to Docker's private range and to 8080;
  # the LAN (192.168.1.0/24) stays blocked.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 172.16.0.0/12 -p tcp --dport 8080 -j nixos-fw-accept
  '';

  # ts-status's serve.json (sidecars.nix). host.docker.internal is the
  # compose-provided name for "the VM itself". Not self-monitored: Gatus
  # polling its own status page would only ever say "up".
  homelab.sidecars.status = {
    upstream = "http://host.docker.internal:8080";
    gatus = null;
  };
}
