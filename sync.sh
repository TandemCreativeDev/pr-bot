#!/usr/bin/env bash
# Run on the laptop: copies to the bot what the public Claude config leaves out (gitignored commands and repo
# review fragments) and each repo's project memory listed in sync.conf. One way, the laptop is the
# source: the bot's copies are overwritten and anything deleted here is deleted there.
#
# Usage: PR_BOT_HOST=reviewer@<host> ./sync.sh
set -euo pipefail
HOST="${PR_BOT_HOST:?set PR_BOT_HOST, e.g. reviewer@<host>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="$HERE/sync.conf"
[ -f "$CONF" ] || { echo "no sync.conf: copy sync.conf.example and edit it" >&2; exit 1; }

echo "== private parts of ~/.claude"
(cd "$HOME/.claude" && git ls-files --others --ignored --exclude-standard -- commands skills/_shared/fragments) \
  | rsync -a --files-from=- "$HOME/.claude/" "$HOST:claude-config/"

echo "== project memory"
grep -vE '^\s*(#|$)' "$CONF" | while read -r src name; do
  src="${src/#\~/$HOME}"
  [ -d "$src" ] || { echo "  skip $name: no $src"; continue; }
  # Claude Code names a project's folder after its path, / replaced by -: the bot's clone is ~/repos/<name>.
  dest=".claude/projects/-home-reviewer-repos-$name/memory"
  ssh "$HOST" mkdir -p "$dest" < /dev/null
  rsync -a --delete "$src/" "$HOST:$dest/"
  echo "  $name: $(find "$src" -name '*.md' | wc -l | tr -d ' ') files"
done
