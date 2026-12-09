#!/usr/bin/env bash
# Resumes the review session with the repo's post skill, then records the review it left on GitHub at this head,
# submitted or pending, whichever the skill chose.
#
# Usage: NAME=<repo config> post.sh <pr>
# Writes $STATE/<pr>/{post.json,post.md,posted.json}.

. "$(dirname "$0")/lib.sh"
N="${1:?usage: post.sh <pr>}"
RUN="$(run_dir "$N")"; WT="$(wt_dir "$N")"
LOG="$RUN/post.log"; FAIL_FILE="$RUN/failed.txt"
SHA="$(meta "$N" .sha)"
[ "$(cat "$RUN/reviewed.sha" 2>/dev/null)" = "$SHA" ] || die POST "#$N not reviewed at $SHA"

ME="$(gh api user -q .login 2> "$RUN/gh.err")" \
  || die POST "$(known_cause "$(cat "$RUN/gh.err")" | grep . || echo "gh api user failed: $(head -1 "$RUN/gh.err")")"
# Any head: a skill posts at the PR's current head, which a push during the review moves past $SHA.
latest_mine() {
  gh api "repos/$REPO/pulls/$N/reviews" --paginate --slurp \
    | jq -c --arg me "$ME" '[.[][] | select(.user.login == $me)] | last // empty'
}
BEFORE="$(latest_mine | jq -r '.id // empty')"

FLAGS=()
while IFS= read -r f; do FLAGS+=("$f"); done < <(claude_flags "$RUN")
cd "$WT" || exit 1
cap "$POST_TIMEOUT" claude -p --resume "$(cat "$RUN/session.id")" "${FLAGS[@]}" \
  --append-system-prompt "$(cat "$RUN/context.md")" --output-format json "${POST_PROMPT//%n/$N}" \
  < /dev/null > "$LOG" 2>&1
RC=$?
[ "$RC" -eq 124 ] && die POST "timed out after $((POST_TIMEOUT / 60)) min (POST_TIMEOUT)"
grep '^{' "$LOG" | tail -1 > "$RUN/post.json"
jq -r '.result // empty' "$RUN/post.json" > "$RUN/post.md" 2>/dev/null

REVIEW="$(latest_mine)"
if [ -z "$REVIEW" ] || [ "$(jq -r .id <<< "$REVIEW")" = "$BEFORE" ]; then
  # The session's own failure first, then a command the permissions refused, then what the skill said instead.
  CAUSE="$(claude_cause "$RUN/post.json" "$LOG" "$RC")"
  REFUSED="$(jq -r '[.permission_denials[]? | .tool_input.command // .tool_name] | last // empty' "$RUN/post.json" 2>/dev/null)"
  [ -z "$CAUSE" ] && [ -n "$REFUSED" ] && CAUSE="no review posted: the permissions refused \`$(cut -c1-120 <<< "$REFUSED")\`"
  [ -z "$CAUSE" ] && CAUSE="no review posted; the post skill said: $(grep -m1 . "$RUN/post.md" | cut -c1-200)"
  fail POST "$CAUSE"
  tail -15 "$RUN/post.md"
  exit 1
fi
# Findings by the severity dot that opens a comment, or a line of the review body (🔴 blocking, 🟡 warning,
# 🟢 suggestion, 🟣 praise), where the dot may follow a list marker and one anchor such as `path:line`:.
# A review that uses no dots counts none.
LINES="$( { jq -r '.body // ""' <<< "$REVIEW"; gh api "repos/$REPO/pulls/$N/reviews/$(jq -r .id <<< "$REVIEW")/comments" \
  --paginate --jq '.[].body | split("\n")[0]' 2>/dev/null; } )"
count() { grep -cE "^([-*] +)?([^ ]+ +)?$1" <<< "$LINES"; }
jq --arg sha "$SHA" --arg title "$(meta "$N" .title)" \
  --argjson blocking "$(count 🔴)" --argjson warning "$(count 🟡)" --argjson suggestion "$(count 🟢)" --argjson praise "$(count 🟣)" \
  '{sha: $sha, commit_id, review_id: .id, state, url: .html_url, title: $title,
    counts: {blocking: $blocking, warning: $warning, suggestion: $suggestion, praise: $praise}}' <<< "$REVIEW" > "$RUN/posted.json"
echo "POST PASS #$N ($(jq -r .state "$RUN/posted.json"))"
