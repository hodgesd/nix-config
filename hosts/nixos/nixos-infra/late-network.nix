# Repairs what a boot without network leaves broken once the network is
# back. On 2026-12-25 the Proxmox host's Ethernet link came up ~9 min after
# this VM did, and two things stayed broken until fixed by hand:
#
#   1. Each ts-<name> sidecar exits after 60 s without a tailnet login, so
#      docker kept restarting them. A restarted sidecar gets a NEW network
#      namespace, but its app (`network_mode: service:ts-<name>`) stays in
#      the old one: `docker ps` says Up, every URL says 502. Compose's
#      `depends_on` doesn't cover restarts made by the docker daemon.
#   2. dockerd's bind of /mnt/data burned through the mount's start limit in
#      under a second, which kills the automount for good. MeTube then ran
#      on the bare directory underneath, i.e. the VM's own disk.
#
# Both checks compare current state rather than react to events, so they
# also cover a sidecar that crashes, or a NAS mount that returns, any time
# after boot. When nothing is wrong a run changes nothing.
#
# Runs as root: it reads other users' /proc/<pid>/ns, drives docker and
# starts a mount. It takes no input and listens on nothing.
#
# Disable: remove ./late-network.nix from default.nix imports and deploy.
{
  config,
  lib,
  pkgs,
  ...
}: let
  repair = pkgs.writeShellApplication {
    name = "late-network-repair";
    runtimeInputs = [
      config.virtualisation.docker.package
      config.systemd.package
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      nas_mounted() { findmnt --types cifs --mountpoint /mnt/data >/dev/null; }

      # `docker restart` can stop an app and then fail to start it. A marker
      # here, set before each restart and cleared once it worked, is what
      # separates that from an app someone stopped on purpose.
      pending=$RUNTIME_DIRECTORY

      # "|| return 0" throughout: a container may vanish mid-run (deploy).
      repair_app() {
        local name=$1 app_running mode pid running sidecar_pid started
        local why="" app_ns sidecar_ns nas_dev app_dev

        read -r app_running mode pid < <(docker inspect \
          --format '{{.State.Running}} {{.HostConfig.NetworkMode}} {{.State.Pid}}' "$name") || return 0
        [[ $mode == container:* ]] || return 0
        [[ $app_running == true || -e $pending/$name ]] || return 0

        read -r running sidecar_pid started < <(docker inspect \
          --format '{{.State.Running}} {{.State.Pid}} {{.State.StartedAt}}' "''${mode#container:}") || return 0
        # Leave the app alone until its sidecar has outlived the 60 s login
        # timeout: an app can't start while its sidecar is down.
        [[ $running == true ]] || return 0
        (( $(date +%s) - $(date -d "$started" +%s) >= 120 )) || return 0

        if [[ $app_running != true ]]; then
          why="its last restart failed"
        else
          app_ns=$(readlink "/proc/$pid/ns/net") || return 0
          sidecar_ns=$(readlink "/proc/$sidecar_pid/ns/net") || return 0
          if [[ $app_ns != "$sidecar_ns" ]]; then
            why="its sidecar restarted"
          elif [[ $name == metube ]]; then
            # Different device = MeTube is not writing to the NAS.
            nas_dev=$(timeout -k 5 30 stat --format %d /mnt/data/Videos/MeTube) || return 0
            app_dev=$(timeout -k 5 30 stat --format %d "/proc/$pid/root/downloads") || return 0
            if [[ $app_dev != "$nas_dev" ]]; then why="/downloads is not the NAS"; fi
          fi
        fi

        if [[ -z $why ]]; then
          rm -f "$pending/$name"
          return 0
        fi
        echo "restarting $name: $why"
        touch "$pending/$name"
        if docker restart "$name" >/dev/null; then
          rm -f "$pending/$name"
        else
          echo "restart of $name failed; retrying next run" >&2
        fi
      }

      mapfile -t apps < <(docker ps --all --format '{{.Names}}')
      for app in "''${apps[@]}"; do
        if [[ $app != metube ]]; then repair_app "$app"; fi
      done

      # The NAS and its one user come last: a hung share can block this run,
      # and must not keep the apps above from being repaired.
      if ! nas_mounted; then
        systemctl reset-failed mnt-data.mount mnt-data.automount || true
        systemctl start mnt-data.automount || true
        # Any access triggers the mount. Still down? The next run retries.
        timeout -k 5 60 ls /mnt/data >/dev/null 2>&1 || true
        if nas_mounted; then echo "mounted /mnt/data"; fi
      fi
      # Never start MeTube without the NAS: it would fill the VM's disk.
      if nas_mounted; then repair_app metube; fi
    '';
  };
in {
  systemd.services.late-network-repair = {
    description = "Reattach sidecar apps and the NAS mount after a late network";
    after = ["docker.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe repair;
      TimeoutStartSec = "5m";
      # Restart markers must outlive the run that wrote them.
      RuntimeDirectory = "late-network-repair";
      RuntimeDirectoryPreserve = true;
    };
  };

  systemd.timers.late-network-repair = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "2m";
      OnUnitInactiveSec = "1m";
    };
  };
}
