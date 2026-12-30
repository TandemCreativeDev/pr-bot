#!/usr/bin/env bash
# One sweep of one repo: bring the clone and its base stack up to date, clear merged and closed PRs, queue the PRs
# to review, and review them one at a time.
#
# Usage: NAME=<repo config> sweep.sh [<pr>...]     with PR numbers: exactly those (draft/author/since filters off)
# Prints PREFLIGHT, DISCOVER and per-PR stage lines ("PREFLIGHT RESET: ..." when it rebuilt the base stack), each PR ending in "RUN PASS #<n> <url>", "RUN FAIL: #<n> ..." or "RUN MOVED #<n> ...".
# Exit 1 if any PR failed; re-running resumes each from its failed stage.

. "$(dirname "$0")/lib.sh"
mkdir -p "$STATE"
LOG="$STATE/preflight.log"; : > "$LOG"

# Identifies the base database: a reset or a new volume changes it, a restart does not. Empty when it cannot be read.
base_db_id() {
  local url
  url="$(supabase_db_url "$ROOT")"
  [ -n "$url" ] || return 0
  PGCONNECT_TIMEOUT=10 psql "$url" -XAtqc "select s.system_identifier || '-' || d.oid
    from pg_control_system() s, pg_database d where d.datname = current_database()" 2>/dev/null
}

# Applies new migrations to the base stack. It is disposable, so when old rows break one it is rebuilt from scratch,
# once per default-branch commit. $RESET_FAILED records a rebuild that failed: the commit, the database it left and
# the migration that led to it. That database may hold every migration but no seed, so it is not used again even if
# `migration up` would pass; a manual reset replaces it.
RESET_FAILED="$STATE/reset.failed"
migrate_base() {
  local head tried="" left="" migration="" unusable="" failed="" id
  head="$(git rev-parse HEAD)"
  [ -f "$RESET_FAILED" ] && read -r tried left migration < "$RESET_FAILED"
  [ -n "$left" ] && [ "$left" = "$(base_db_id)" ] && unusable=1

  if [ -n "$unusable" ] && [ "$tried" = "$head" ]; then
    LOG="$RESET_FAILED.log"
    die PREFLIGHT "supabase db reset already failed at ${head:0:7}: push a fix, or run supabase db reset in $ROOT"
  fi
  if [ -z "$unusable" ]; then
    if run cap 300 supabase migration up --local; then rm -f "$RESET_FAILED" "$RESET_FAILED.log"; return; fi
    migration="$(sed -n '/^\$ cap 300 supabase migration up/,$ s/^Applying migration \(.*\)\.\.\.$/\1/p' "$LOG" | tail -1)"
    failed="supabase migration up${migration:+ ($migration)}"
  fi
  if [ "$tried" != "$head" ]; then
    # No stdin: a reset would read answers to its storage bucket prompts from it.
    if run cap 600 supabase db reset --local < /dev/null; then
      rm -f "$RESET_FAILED" "$RESET_FAILED.log"
      if [ -n "$migration" ]; then
        echo "PREFLIGHT RESET: base stack rebuilt: migration $migration failed on the old database but applies to a fresh one. If existing rows broke it, they can break it on a hosted database too: check there before deploying it."
      else
        echo "PREFLIGHT RESET: base stack rebuilt: supabase migration up failed without naming a migration"
      fi
      return
    fi
    failed="${failed:+$failed, then }supabase db reset"
  fi
  id="$(base_db_id)"
  echo "$head ${id:--} $migration" > "$RESET_FAILED"
  cp "$LOG" "$RESET_FAILED.log"
  step_failed PREFLIGHT "$failed"
}

# --- preflight -------------------------------------------------------------------------------------
for bin in gh git jq python3 perl lsof claude; do command -v "$bin" >/dev/null || die PREFLIGHT "$bin not on PATH"; done
[ -d "$ROOT/.git" ] || die PREFLIGHT "no clone of $REPO at $ROOT (pr-bot-setup clones it)"
cd "$ROOT" || exit 1
step PREFLIGHT "gh auth" gh auth status
step PREFLIGHT "git fetch" git fetch --quiet --prune origin
DEFAULT="$(git symbolic-ref --short refs/remotes/origin/HEAD | cut -d/ -f2-)"
step PREFLIGHT "checkout origin/$DEFAULT" git checkout --quiet --detach "origin/$DEFAULT"

if is_supabase "$ROOT"; then
  for bin in docker supabase psql; do command -v "$bin" >/dev/null || die PREFLIGHT "$bin not on PATH (repo has supabase/config.toml)"; done
  step PREFLIGHT "docker running" docker info
  if [ -z "$(supabase_db_url "$ROOT")" ]; then
    step PREFLIGHT "supabase start (base stack)" cap 600 supabase start -x "$SUPABASE_EXCLUDE"
    [ -n "$(supabase_db_url "$ROOT")" ] || die PREFLIGHT "base supabase stack did not come up"
  fi
  # PRs without migrations are probed against the base stack, so it follows the default branch.
  migrate_base
fi
echo "PREFLIGHT PASS ($REPO at $(git rev-parse --short HEAD))"

# --- merged and closed PRs give back their worktree and stack ---------------------------------------
for dir in "$STATE"/[0-9]*/; do
  [ -d "$dir" ] || continue
  n="$(basename "$dir")"
  case "$(gh pr view "$n" --repo "$REPO" --json state -q .state 2>/dev/null)" in
    MERGED|CLOSED) "$ENGINE/teardown.sh" "$n" --full ;;
  esac
done
git worktree prune

# --- discover --------------------------------------------------------------------------------------
PICKED=()
for a in "$@"; do case "$a" in ''|*[!0-9]*) ;; *) PICKED+=("$a") ;; esac; done
FIELDS="number,title,url,isDraft,author,headRefName,headRefOid,baseRefName,isCrossRepository,labels,files,createdAt"
if [ "${#PICKED[@]}" -gt 0 ]; then
  PRS="$(for n in "${PICKED[@]}"; do gh pr view "$n" --repo "$REPO" --json "$FIELDS,state" || exit 1; done \
    | jq -s '[.[] | select(.state == "OPEN")]')" || die DISCOVER "gh pr view failed for one of: ${PICKED[*]}"
else
  # REQUESTED_ONLY=1: only PRs that ask the token's account (or one of its teams) for a review.
  SEARCH=(); [ -n "$REQUESTED_ONLY" ] && SEARCH=(--search "review-requested:@me")
  PRS="$(gh pr list --repo "$REPO" --state open --limit 200 --json "$FIELDS" ${SEARCH[@]+"${SEARCH[@]}"})" \
    || die DISCOVER "gh pr list failed"
fi
ME="$(gh api user -q .login)" || die DISCOVER "gh api user failed"
MINE="$STATE/my-reviews.json"
jq -r '.[].number' <<< "$PRS" | while read -r n; do
  gh api "repos/$REPO/pulls/$n/reviews" --paginate --slurp 2>/dev/null | jq --arg me "$ME" --arg n "$n" '
    [.[][] | select(.user.login == $me)] as $mine
    | {($n): {pending: any($mine[]; .state == "PENDING"),
              reviewed_sha: ([$mine[] | select(.state != "PENDING" and .state != "DISMISSED")] | last | .commit_id)}}'
done | jq -s 'add // {}' > "$MINE"
# Follow-ups need REQUESTED_ONLY: a re-request is the signal, so a push alone never starts one.
FOLLOWUPS="$([ -n "$FOLLOWUP_PROMPT" ] && [ -n "$REQUESTED_ONLY" ] && echo 1 || echo 0)"
python3 "$ENGINE/discover.py" "$STATE" "$ME" "$([ "${#PICKED[@]}" -gt 0 ] && echo 1 || echo 0)" "$MINE" "$SINCE" "$FOLLOWUPS" <<< "$PRS" \
  || die DISCOVER "discover.py failed"

# --- review, one PR at a time ----------------------------------------------------------------------
FAILED=()
for n in $(jq -r '.[].number' "$STATE/queue.json"); do
  # A new PR needs a worktree: it waits while MAX_WORKTREES are held, across every repo, until a PR closes and the
  # cleanup above frees one. A PR that already has its worktree (a follow-up, a resumed failure) goes ahead.
  if [ ! -d "$STATE/$n/wt" ]; then
    held="$(find "$HOME/pr-bot-state" -mindepth 3 -maxdepth 3 -type d -name wt 2>/dev/null | wc -l)"
    if [ "$held" -ge "$MAX_WORKTREES" ]; then echo "[#$n] waiting: $held of $MAX_WORKTREES worktrees held, until a reviewed PR closes"; continue; fi
  fi
  # WAIT_FOR_CI=1: a head whose Actions runs are still going waits for a later pass, so the review sees CI's result.
  if [ -n "$WAIT_FOR_CI" ]; then
    sha="$(jq -r ".[] | select(.number==$n) | .sha" "$STATE/queue.json")"
    going="$(gh run list --repo "$REPO" --commit "$sha" --json status --jq '[.[] | select(.status != "completed")] | length' 2>/dev/null)"
    if [ "${going:-0}" -gt 0 ]; then echo "[#$n] waiting: $going workflow run(s) still going on ${sha:0:7}"; continue; fi
  fi
  mkdir -p "$STATE/$n"
  "$ENGINE/run.sh" "$n" 2>&1 | tee "$STATE/$n/run.log" | sed -u "s/^/[#$n] /"
  grep -qE '^RUN (PASS|MOVED)' "$STATE/$n/run.log" || FAILED+=("$n")
done
[ "${#FAILED[@]}" -eq 0 ] || { echo "failed: ${FAILED[*]} (pr-bot sweep $NAME ${FAILED[*]} resumes each)"; exit 1; }
