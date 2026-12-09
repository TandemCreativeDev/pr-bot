#!/usr/bin/env bash
# One PR end to end: prepare, review, post, then stop its stack. A stage whose output already exists for the current
# head is skipped, so a re-run resumes where the last one failed.
#
# Usage: NAME=<repo config> run.sh <pr>
# Ends with "RUN PASS #<n> <state> <url>" or "RUN FAIL: #<n> at <stage>: <why, when known>".

. "$(dirname "$0")/lib.sh"
N="${1:?usage: run.sh <pr>}"
RUN="$(run_dir "$N")"
SHA="$(jq -r ".[] | select(.number==$N) | .sha" "$STATE/queue.json")"
[ -n "$SHA" ] || die RUN "#$N is not in the queue"

stage() {
  local name="$1" why; shift
  rm -f "$RUN/failed.txt"
  if ! "$@"; then
    why="$(cat "$RUN/failed.txt" 2>/dev/null)"
    "$ENGINE/teardown.sh" "$N" >/dev/null
    echo "RUN FAIL: #$N at $name${why:+: $why}"
    exit 1
  fi
}

# A head that moved since a failed run starts again from prepare.
done_at() { [ "$(cat "$RUN/$1" 2>/dev/null)" = "$SHA" ]; }
done_at prepare.ok || stage prepare "$ENGINE/prepare.sh" "$N"
done_at reviewed.sha || stage review "$ENGINE/review.sh" "$N"
[ "$(jq -r .sha "$RUN/posted.json" 2>/dev/null)" = "$SHA" ] || stage post "$ENGINE/post.sh" "$N"
"$ENGINE/teardown.sh" "$N" >/dev/null

echo "RUN PASS #$N $(jq -r '.state | ascii_downcase | gsub("_"; " ")' "$RUN/posted.json") $(jq -r .url "$RUN/posted.json")"
