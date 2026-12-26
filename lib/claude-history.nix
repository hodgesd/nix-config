# Keep Claude Code history for at least a year. Unset, Claude Code deletes
# transcripts older than 30 days when a session starts, without a message.
#
# Run it as the account whose ~/.claude it should cover. It edits one key and
# leaves the rest of settings.json alone, because Claude Code writes that
# file too; for the same reason this is not a `home.file` symlink. A higher
# value set by hand is kept.
#
# WHY not managed settings (/etc/claude-code, one file for every account):
# setting cleanupPeriodDays there also puts a limit on Claude Desktop
# sessions, which are otherwise kept forever.
{pkgs}:
pkgs.writeShellScript "claude-history" ''
  set -eu
  jq=${pkgs.jq}/bin/jq
  settings="$HOME/.claude/settings.json"
  tmp=""
  # Never fatal: bad JSON or an unwritable home must not stop an activation.
  trap 'rm -f "$tmp"; echo "claude-history: could not update $settings" >&2; exit 0' ERR

  # `numbers`: jq ranks any string above any number, so "30" would pass.
  if "$jq" -e '(.cleanupPeriodDays | numbers) >= 365' "$settings" >/dev/null 2>&1; then
    exit 0
  fi

  mkdir -p "$HOME/.claude"
  [ -s "$settings" ] || echo '{}' > "$settings"
  # A temp file and a rename, so a failure can't truncate the real settings.
  tmp=$(mktemp "$settings.XXXXXX")
  "$jq" -e '.cleanupPeriodDays = 365' "$settings" > "$tmp"
  mv "$tmp" "$settings"
''
