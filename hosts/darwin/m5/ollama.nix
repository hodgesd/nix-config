# Ollama on m5, reachable only over the tailnet:
#   http://m5.jaguar-duckbill.ts.net:11434      (OpenAI-style API under /v1)
#
# Carried over from the retired studio host; docs/studio/phase-2.md and
# phase-3.md hold the measurements behind the odd-looking parts.
#
# Pull models by hand (state, not config), on m5:
#   ollama pull qwen4:35b-a3b-nvfp4   # everyday, 33 GiB
#   ollama pull qwen3.8:27b-mlx       # slower, stronger, 18 GiB
#
# Disable: drop ./ollama.nix from default.nix imports and switch.
{
  username,
  unstablePkgs,
  ...
}: let
  base = unstablePkgs.ollama;
  home = "/Users/${username}";
  # One value for both the listen address (daemon) and the dial address (CLI).
  host = "m5.jaguar-duckbill.ts.net:11434";

  # Ollama's MLX engine, about 2x faster than its llama.cpp engine when
  # measured on the studio. nixpkgs builds it out (compiling Metal shaders
  # needs full Xcode), so take the prebuilt library from upstream's release of
  # the SAME version. When nixpkgs-unstable bumps ollama the version in this
  # URL follows and the hash fails the build until it is updated from the
  # release's sha256sum.txt: loud, never a silent mismatch.
  mlx = unstablePkgs.fetchurl {
    url = "https://github.com/ollama/ollama/releases/download/v${base.version}/ollama-darwin.tgz";
    hash = "sha256-9us3Qvr6btm/4zfdy4BHpPw2m7dfTrQJd2FiThnAEqw=";
  };

  # Copied, not symlinked: ollama looks for the library beside its own
  # resolved path, so a symlinkJoin would not find it. v4 is the build
  # M5-generation GPUs load.
  ollama = unstablePkgs.runCommand "ollama-${base.version}-mlx" {inherit (base) meta;} ''
    mkdir -p $out
    cp -R ${base}/. $out/
    chmod -R u+w $out
    tar -xzf ${mlx} -C $out/lib/ollama mlx_metal_v4
    test -f $out/lib/ollama/mlx_metal_v4/mlx.metallib
  '';
in {
  environment.systemPackages = [ollama];
  # Without this the CLI dials 127.0.0.1, where nothing listens.
  environment.variables.OLLAMA_HOST = host;

  # A system daemon, not a user agent: it needs no login session of its own.
  launchd.daemons.ollama.serviceConfig = {
    # wait4path: launchd can start this before the /nix volume is mounted, and
    # a missing executable makes it abandon the job for the whole uptime.
    ProgramArguments = [
      "/bin/sh"
      "-c"
      "/bin/wait4path ${ollama}/bin/ollama && exec ${ollama}/bin/ollama serve"
    ];
    # WHY not root: the API can run and delete models for any caller, so give
    # it no more than the user's rights.
    UserName = username;
    RunAtLoad = true;
    # Also the retry loop while Tailscale is still coming up: until then the
    # bind below fails and ollama exits.
    KeepAlive = true;
    ThrottleInterval = 15;
    ProcessType = "Interactive"; # no background throttling
    StandardOutPath = "${home}/Library/Logs/ollama.log";
    StandardErrorPath = "${home}/Library/Logs/ollama.log";
    EnvironmentVariables = {
      # SECURITY: Ollama has no authentication, so this address IS the access
      # control. Keep it the MagicDNS name (tailscale interface only); never
      # 0.0.0.0 or a LAN address. Not loopback + `tailscale serve` like the
      # mini's bridges, because Ollama answers 403 to the proxied Host header.
      OLLAMA_HOST = host;
      # Local means local: turn off Ollama's cloud models and web search.
      OLLAMA_NO_CLOUD = "1";
      # launchd does not set HOME from UserName.
      HOME = home;
      OLLAMA_MODELS = "${home}/.ollama/models";
      # Shared with a person at the keyboard, so unlike the studio: one model
      # at a time (the two above total 51 GiB, over the ~48 GiB macOS gives
      # the GPU by default), unloaded after 30 idle minutes, and a bounded
      # context (the automatic default can be 256k, which costs many GiB). The
      # last two are defaults: a client can ask for more in its request.
      OLLAMA_MAX_LOADED_MODELS = "1";
      OLLAMA_KEEP_ALIVE = "30m";
      OLLAMA_CONTEXT_LENGTH = "65536";
    };
  };
}
