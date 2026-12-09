#!/usr/bin/env bash
# Runs the repo's review skill headless in the PR's worktree, in a new session kept for the post and for questions.
#
# Usage: NAME=<repo config> review.sh <pr>
# Writes $STATE/<pr>/{session.id,review.json,review.md,reviewed.sha}.

. "$(dirname "$0")/lib.sh"
N="${1:?usage: review.sh <pr>}"
RUN="$(run_dir "$N")"; WT="$(wt_dir "$N")"
LOG="$RUN/review.log"; FAIL_FILE="$RUN/failed.txt"
SHA="$(meta "$N" .sha)"
[ "$(cat "$RUN/prepare.ok" 2>/dev/null)" = "$SHA" ] || die REVIEW "#$N not prepared at $SHA"

# A follow-up resumes the PR's review session, so the skill sees its own earlier round; anything else starts fresh.
if [ "$(meta "$N" '.mode // "review"')" = followup ] && [ -f "$RUN/session.id" ]; then
  SID="$(cat "$RUN/session.id")"
  SESSION=(--resume "$SID")
  PROMPT="${FOLLOWUP_PROMPT//%n/$N}"
else
  SID="$(new_uuid)"
  echo "$SID" > "$RUN/session.id"
  SESSION=(--session-id "$SID" --name "pr-$N review")
  PROMPT="${REVIEW_PROMPT//%n/$N}"
fi
echo "$(date -u +%FT%TZ) $SHA $SID $(meta "$N" '.mode // "review"')" >> "$RUN/sessions.log"
FLAGS=()
while IFS= read -r f; do FLAGS+=("$f"); done < <(claude_flags "$RUN")

cd "$WT" || exit 1
cap "$REVIEW_TIMEOUT" claude -p "${SESSION[@]}" "${FLAGS[@]}" \
  --append-system-prompt "$(cat "$RUN/context.md")" --output-format json "$PROMPT" \
  < /dev/null > "$LOG" 2>&1
RC=$?
grep '^{' "$LOG" | tail -1 > "$RUN/review.json"   # cap folds stderr in; the result is the last JSON line
kill_ports "$N"

[ "$RC" -eq 124 ] && die REVIEW "timed out after $((REVIEW_TIMEOUT / 60)) min (REVIEW_TIMEOUT; resume: cd $WT && claude --resume $SID)"
jq -r '.result // empty' "$RUN/review.json" > "$RUN/review.md" 2>/dev/null
if [ "$RC" -ne 0 ] || [ ! -s "$RUN/review.md" ] || [ "$(jq -r .is_error "$RUN/review.json" 2>/dev/null)" = true ]; then
  CAUSE="$(claude_cause "$RUN/review.json" "$LOG" "$RC")"
  fail REVIEW "${CAUSE:-the session returned no report (exit $RC)}"
  tail -15 "$RUN/review.md" 2>/dev/null || tail -15 "$LOG"
  exit 1
fi
echo "$SHA" > "$RUN/reviewed.sha"
DENIED="$(jq -r '.permission_denials | length | select(. > 0)' "$RUN/review.json" 2>/dev/null)"
echo "REVIEW PASS #$N ($(meta "$N" '.mode // "review"'), \$$(jq -r '.total_cost_usd // 0 | . * 100 | round / 100' "$RUN/review.json")${DENIED:+, $DENIED tool calls denied})"
