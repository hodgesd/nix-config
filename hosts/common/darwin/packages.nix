# hosts/common/darwin/packages.nix
# Darwin-specific packages (macOS-only applications)
{
  lib,
  machine,
  pkgs,
  ...
}: {
  # Desktop apps, so not on the mini.
  environment.systemPackages = lib.optionals (machine.primaryUse != "server") (with pkgs; [
    iina
    jankyborders
  ]);
}
