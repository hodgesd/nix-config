# hosts/common/darwin/desktop/default.nix
# Desktop environment and GUI application configurations. Workstation Macs only:
# each file gates itself on `machine.primaryUse`. The mini has no desktop.
{...}: {
  imports = [
    ./karabiner.nix
    ./skhd.nix
    ./jankyborders.nix
    ./swiftbar-config.nix
    ./quicklook.nix
  ];
}
