#!/usr/bin/env bash
# One PR end to end: prepare, review, post, then stop its stack. A stage whose output already exists for the current
# head is skipped, so a re-run resumes where the last one failed.
#
# Usage: NAME=<repo config> run.sh <pr>
# Ends with "RUN PASS #<n> <state> <url>", "RUN FAIL: #<n> at <stage>: <why, when known>", or "RUN MOVED #<n> ..." when
# a push moved the head past the queued one, which the next pass picks up with its own CI wait.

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

# The queue holds the head seen at discover: one pushed while this PR waited or prepared is reviewed by the next pass.
# A push once the review has started is the post skill's to handle (post.sh).
unmoved() {
  local head
  head="$(gh pr view "$N" --repo "$REPO" --json headRefOid -q .headRefOid 2>/dev/null)"
  [ -z "$head" ] || [ "$head" = "$SHA" ] && return 0
  "$ENGINE/teardown.sh" "$N" >/dev/null
  echo "RUN MOVED #$N head moved from ${SHA:0:7} to ${head:0:7} before the $1; the next pass reviews ${head:0:7}"
  exit 0
}

# A head that moved since a failed run starts again from prepare.
done_at() { [ "$(cat "$RUN/$1" 2>/dev/null)" = "$SHA" ]; }
done_at prepare.ok || { unmoved prepare; stage prepare "$ENGINE/prepare.sh" "$N"; }
done_at reviewed.sha || { unmoved review; stage review "$ENGINE/review.sh" "$N"; }
[ "$(jq -r .sha "$RUN/posted.json" 2>/dev/null)" = "$SHA" ] || stage post "$ENGINE/post.sh" "$N"
"$ENGINE/teardown.sh" "$N" >/dev/null

echo "RUN PASS #$N $(jq -r '.state | ascii_downcase | gsub("_"; " ")' "$RUN/posted.json") $(jq -r .url "$RUN/posted.json")"
