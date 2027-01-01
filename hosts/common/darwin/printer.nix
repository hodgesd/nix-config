# One pinned print queue for the office Canon MF644C on every Mac but the mini,
# which has no desktop to print from.
#
# Why: macOS ties AirPrint queues it adds from Bonjour to the printer's
# Bonjour *service name*. The Canon kept renaming itself
# ("Canon 644C (c9:ea:fe) (c9:ea:fe) (4) ...") after waking from sleep,
# because its "Sleep Mode Notification" handed its records to the
# HomePod/Apple TV sleep proxies and it then saw its own name as taken.
# Every rename left the old queue Offline and a new one got added.
# Fixed on the printer 2026-12-21 (Sleep Mode Notification off, mDNS name
# "Canon MF644C"); this module makes the Macs immune anyway by pointing at
# the MAC-derived hostname, which never changes.
#
# Disable: drop ./darwin/printer.nix from hosts/common/darwin-common.nix.
{
  lib,
  machine,
  ...
}: let
  queue = "Canon_MF644C";
  # Hostname, not Bonjour service name. The printer's IP (192.168.1.133,
  # MAC f4:a9:97:c9:ea:fe) is a UniFi fixed-IP client, so
  # ipps://192.168.1.133:10443/ipp/print works too if .local ever fails.
  uri = "ipps://Canonc9eafe.local.:10443/ipp/print";
in
  lib.mkIf (machine.primaryUse != "server") {
    # Use the default printer set below, not "Last Printer Used".
    system.defaults.CustomUserPreferences."org.cups.PrintingPrefs".UseLastPrinter = false;

    system.activationScripts.postActivation.text = ''
      echo "setting up printer ${queue}..." >&2

      if /usr/bin/lpstat -v '${queue}' >/dev/null 2>&1; then
        # Already there: keep it pointed at the stable URI.
        /usr/sbin/lpadmin -p '${queue}' -E -v '${uri}' || true
      else
        # "everywhere" builds the driver by querying the printer (AirPrint),
        # so the printer must be reachable; off-network laptops just retry
        # on the next switch instead of failing activation.
        /usr/sbin/lpadmin -p '${queue}' -E -v '${uri}' -m everywhere \
          -D 'Canon MF644C' -L 'Hodges Office' -o printer-is-shared=false \
          || echo "warning: printer not reachable; ${queue} will be added on the next darwin-rebuild" >&2
      fi

      # Then delete the Canon queues macOS added from Bonjour under the old names,
      # but only once the pinned queue exists: if the printer was off just now, an
      # old queue is the only one this Mac has. Activation runs with
      # `set -e -o pipefail` and grep exits 1 when nothing matches, so collect the
      # names first and never fail on an empty list.
      if /usr/bin/lpstat -v '${queue}' >/dev/null 2>&1; then
        stale=$(/usr/bin/lpstat -v 2>/dev/null \
          | /usr/bin/sed -n 's/^device for \([^:]*\):.*/\1/p' \
          | /usr/bin/grep -E '^Canon_(644C|MF642C)' \
          | /usr/bin/grep -vx '${queue}' || true)
        for q in $stale; do
          /usr/sbin/lpadmin -x "$q" || true
        done
      fi

      /usr/sbin/lpadmin -d '${queue}' 2>/dev/null || true
    '';
  }
