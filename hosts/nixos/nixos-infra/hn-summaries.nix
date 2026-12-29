# hn-summaries — one Hacker News discussion summary per story, shared by the
# Macs' daily_news SwiftBar plugin instead of each Mac paying OpenRouter for
# the same thread. A native systemd service (hn-summaries/server.py: aiohttp +
# beautifulsoup4 + sqlite3, no framework) plus a 30-minute warmer that
# summarises the current front page so the Macs' refreshes are cache hits.
# The thread flattening and the summary contract are the plugin's own code,
# copied verbatim, so both sides render the same tooltip.
#
# Reachability: binds :8090 on all interfaces, but the firewall in
# hosts/common/nixos-common.nix trusts tailscale0 only, so the Macs reach
# http://nixos-infra-1:8090 over WireGuard and the LAN gets nothing — the same
# arrangement as easy-afd (:8000) and Gatus (:8080). Plain HTTP on purpose:
# machine-to-machine JSON on an encrypted tailnet, no ts-* sidecar (that
# pattern is for browser-facing TLS). Never add the port to allowedTCPPorts.
#
# Spend: a dedicated OpenRouter key (sops hn-summaries-env, credit-limited at
# OpenRouter), a daily cap, single-flight per story, a per-call timeout and an
# input budget — the settings below. `journalctl -u hn-summaries | grep llm`
# is the ledger: one line per paid call with tokens and cost.
#
# Disable: remove ./hn-summaries.nix from default.nix imports and deploy; the
# plugin falls back to local cache → HN Companion → local llm on its own.
# State to delete afterwards: /var/lib/private/hn-summaries. Then revoke the
# key at OpenRouter and drop the sops entry.
#
# Articles: the same service also serves article summaries for Lobste.rs and
# the plugin's news sections (hn-summaries/lobsters.py), written by the local
# model on m5 on the timer below, so they cost nothing. Disable just that:
# remove the hn-summaries-lobsters service and timer. Summaries already stored
# are still served; new stories fall back to each article's own description.
{
  config,
  lib,
  pkgs,
  ...
}: let
  # ── Settings ────────────────────────────────────────────────────────────
  # Free port: 8000 easy-afd, 8080 gatus, 8321/8322 hermes egress, 9101-9103
  # MCP loopback are taken (repo grep + `ss -ltn` on the VM, 2026-09-26).
  # gatus.nix polls this port by number; change both together.
  port = 8090;
  # OpenRouter model id. 2026-09-26 bake-off on five front-page threads:
  # gpt-5-mini at minimal effort was the most accurate and the cheapest
  # (2.5-4.4 s, ~$0.003 a story); gemini-2.5-flash at reasoning low was 3×
  # slower, 2× the cost and stalled past 60 s twice.
  model = "openai/gpt-5-mini";
  reasoningEffort = "minimal"; # sent as reasoning.effort; "" sends none
  # Caps runaway output, and OpenRouter's per-call credit hold: it reserves
  # the model's full output limit up front, so a low balance fails with 402
  # for a 300-token reply without this.
  maxTokens = 4096;
  # Paid calls per UTC day, warmer included; after that the service answers
  # from cache and HN Companion only and logs once. The front page turns over
  # ~30-50 stories a day and Companion covers most of them.
  dailyLlmCap = 60;
  llmTimeout = 30; # seconds per paid call
  threadCharBudget = 80000; # chars of thread text per story, ~20k input tokens
  missTtlHours = 6; # a story whose paid call failed is not retried sooner
  warmEvery = "*:0/30"; # OnCalendar for the front-page warmer
  warmTop = 15; # Algolia front_page hits per warm run (the plugin shows 15)

  # Article summaries. The full MagicDNS name, or Ollama answers 403. Qwen4
  # beat Qwen3.8 27B on all five articles of the 2026-12-26 trial, in about
  # half the time (docs/HN-SUMMARIES.md).
  lobstersOllamaUrl = "http://m5.jaguar-duckbill.ts.net:11434";
  lobstersModel = "qwen4:35b-a3b-nvfp4";
  # Four batches a day, not every refresh: each run loads 33 GB on the machine
  # someone works at, for a few minutes.
  lobstersEvery = "*-*-* 05,11,16,21:20:00";

  pyEnv = pkgs.python3.withPackages (ps: [ps.aiohttp ps.beautifulsoup4 ps.trafilatura]);
  app = ./hn-summaries; # the directory: server.py imports lobsters.py

  # Warmer: fetch the front page from Algolia and ask the service — through
  # its own loopback port, so the single-flight locks and the daily cap
  # apply exactly as they do for the Macs. Prints id → source as its log.
  warm = pkgs.writeShellScript "hn-summaries-warm" ''
    set -eu
    ids=$(${lib.getExe pkgs.curl} -fsS -m 15 \
      "https://hn.algolia.com/api/v1/search?tags=front_page&hitsPerPage=${toString warmTop}" \
      | ${lib.getExe pkgs.jq} -r '[.hits[].objectID] | join(",")')
    [ -n "$ids" ] || { echo "no front-page ids from Algolia" >&2; exit 1; }
    ${lib.getExe pkgs.curl} -fsS -m 180 "http://127.0.0.1:${toString port}/hn?ids=$ids&llm=1" \
      | ${lib.getExe pkgs.jq} -c 'to_entries | map({(.key): .value.source}) | add'
  '';

  # Same set easy-afd.nix uses, plus no socket families beyond IP: the
  # process only ever talks HTTP(S) to Algolia, Companion and OpenRouter.
  hardening = {
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict"; # everything RO except StateDirectory
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    RestrictNamespaces = true;
    LockPersonality = true;
    RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
  };
in {
  # Dotenv: OPENROUTER_API_KEY=… — a key created for this service alone, so its
  # spend limit and revocation touch nothing else. restartUnits for the reason
  # default.nix explains: systemd doesn't notice EnvironmentFile content
  # changes, so a rotated key would otherwise sit unused until the next reboot.
  sops.secrets.hn-summaries-env.restartUnits = ["hn-summaries.service"];

  systemd.services.hn-summaries = {
    description = "Shared Hacker News discussion summaries for the daily_news plugin";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target"];
    wants = ["network-online.target"];

    environment = {
      HN_PORT = toString port;
      HN_MODEL = model;
      HN_REASONING_EFFORT = reasoningEffort;
      HN_MAX_TOKENS = toString maxTokens;
      HN_DAILY_LLM_CAP = toString dailyLlmCap;
      HN_LLM_TIMEOUT = toString llmTimeout;
      HN_THREAD_CHAR_BUDGET = toString threadCharBudget;
      HN_MISS_TTL_HOURS = toString missTtlHours;
      LOBSTERS_OLLAMA_URL = lobstersOllamaUrl;
      LOBSTERS_MODEL = lobstersModel;
      PYTHONUNBUFFERED = "1"; # ledger lines reach the journal as they happen
    };

    # Unit-level, not serviceConfig — see easy-afd.nix for why.
    startLimitBurst = 5;
    startLimitIntervalSec = 60;

    serviceConfig =
      hardening
      // {
        # No fixed user: nothing else needs to share files with it. The
        # SQLite db lives in /var/lib/private/hn-summaries (StateDirectory
        # under DynamicUser) and is deliberately not backed up: every row can
        # be regenerated, and the ledger is also in the journal.
        DynamicUser = true;
        StateDirectory = "hn-summaries";
        ExecStart = "${pyEnv}/bin/python3 ${app}/server.py";
        # Read by systemd as root before dropping privileges (the secret is
        # root-only 0400), same as every other EnvironmentFile on this host.
        EnvironmentFile = config.sops.secrets.hn-summaries-env.path;
        # "always", not "on-failure": a clean exit is still an outage.
        Restart = "always";
        RestartSec = "5s";
      };
  };

  systemd.services.hn-summaries-warm = {
    description = "Summarise the current HN front page into the hn-summaries cache";
    after = ["network-online.target" "hn-summaries.service"];
    wants = ["network-online.target"];
    requires = ["hn-summaries.service"];
    serviceConfig =
      hardening
      // {
        Type = "oneshot";
        DynamicUser = true;
        ExecStart = warm;
      };
  };

  systemd.timers.hn-summaries-warm = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = warmEvery;
      Persistent = true;
      RandomizedDelaySec = "3m";
    };
  };

  # m5 being off or busy is not a failure: the service answers {"skipped": …}
  # and the next run picks the stories up. No Persistent: a missed run is not
  # worth loading m5 for at boot.
  systemd.services.hn-summaries-lobsters = {
    description = "Summarise new Lobste.rs and news articles on m5";
    after = ["network-online.target" "hn-summaries.service"];
    wants = ["network-online.target"];
    requires = ["hn-summaries.service"];
    serviceConfig =
      hardening
      // {
        Type = "oneshot";
        DynamicUser = true;
        ExecStart = "${lib.getExe pkgs.curl} -fsS -m 1800 -X POST http://127.0.0.1:${toString port}/lobsters/refresh";
      };
  };

  systemd.timers.hn-summaries-lobsters = {
    wantedBy = ["timers.target"];
    timerConfig.OnCalendar = lobstersEvery;
  };
}
