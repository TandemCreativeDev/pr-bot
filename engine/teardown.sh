#!/usr/bin/env bash
# Frees what one PR holds. By default the worktree and session stay, so the review can still be asked about.
#
# Usage: NAME=<repo config> teardown.sh <pr>          stop its servers and its own Supabase stack
#        NAME=<repo config> teardown.sh <pr> --full   also remove the worktree and every artefact

. "$(dirname "$0")/lib.sh"
N="${1:?usage: teardown.sh <pr> [--full]}"
RUN="$(run_dir "$N")"; WT="$(wt_dir "$N")"

kill_ports "$N"
if [ -f "$RUN/meta.json" ] && [ "$(meta "$N" .mig)" = true ] && [ -d "$WT" ]; then
  (cd "$WT" && cap 120 supabase stop --no-backup) >/dev/null 2>&1
fi

if [ "${2:-}" = "--full" ]; then
  [ -d "$WT" ] && git -C "$ROOT" worktree remove --force "$WT" 2>/dev/null
  git -C "$ROOT" worktree prune
  rm -rf "$RUN"
  echo "TEARDOWN PASS #$N (removed)"
else
  echo "TEARDOWN PASS #$N (stack stopped, worktree kept)"
fi
