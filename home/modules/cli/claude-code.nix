# Claude Code history retention (see lib/claude-history.nix)
{
  lib,
  pkgs,
  ...
}: {
  home.activation.claudeHistory = lib.hm.dag.entryAfter ["writeBoundary"] ''
    run ${import ../../../lib/claude-history.nix {inherit pkgs;}}
  '';
}
