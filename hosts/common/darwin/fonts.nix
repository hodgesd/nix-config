# hosts/common/darwin/fonts.nix
# Font packages for Darwin systems. Not on the mini: over SSH the terminal you
# sit at draws the text.
{
  lib,
  machine,
  pkgs,
  ...
}: {
  fonts.packages = lib.optionals (machine.primaryUse != "server") [
    pkgs.nerd-fonts.fira-code
    pkgs.nerd-fonts.fira-mono
    pkgs.nerd-fonts.hack
    pkgs.nerd-fonts.jetbrains-mono
  ];
}
