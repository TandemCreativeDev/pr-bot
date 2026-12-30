# Shared settings and helpers. Source with NAME set to a repo's config name (repos/<NAME>.env).
#
# Layout, all under the bot user's home:
#   ~/repos/<NAME>/              the repo's clone, detached at its default branch: the base every worktree starts from
#   ~/pr-bot-state/<NAME>/       queue.json, and one folder per PR: meta.json, wt/, context.md, review.md, posted.json

set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOT_DIR="$(dirname "$ENGINE")"
CONF="$BOT_DIR/repos/${NAME:?NAME is the repo config name}.env"
[ -f "$CONF" ] || { echo "pr-bot FAIL: no config $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"

# The repo's own settings, from its clone at the default branch, so a PR cannot change how it is reviewed. Only these
# keys are read, as KEY=value lines, and the host config wins over them.
REPO_CONF="$HOME/repos/$NAME/.claude/pr-bot.env"
if [ -f "$REPO_CONF" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^(REVIEW_PROMPT|POST_PROMPT|FOLLOWUP_PROMPT|WAIT_FOR_CI|MODEL|SUPABASE_EXCLUDE|EXTRA_TOOLS|REVIEW_TIMEOUT|POST_TIMEOUT|INSTALL_TIMEOUT)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
    value="${value#\"}"; value="${value%\"}"
    [ -n "${!key:-}" ] || printf -v "$key" '%s' "$value"
  done < "$REPO_CONF"
fi

: "${REPO:?REPO (owner/name) missing from $CONF}"
: "${REVIEW_PROMPT:?REVIEW_PROMPT set in neither $CONF nor $REPO_CONF}"
: "${POST_PROMPT:?POST_PROMPT set in neither $CONF nor $REPO_CONF}"
MODEL="${MODEL:-opus}"
FOLLOWUP_PROMPT="${FOLLOWUP_PROMPT:-}"
SINCE="${SINCE:-}"
REQUESTED_ONLY="${REQUESTED_ONLY:-}"
[ "$REQUESTED_ONLY" = 1 ] || REQUESTED_ONLY=""
WAIT_FOR_CI="${WAIT_FOR_CI:-}"
# Host-wide cap on PR worktrees kept (each holds its dependencies): a new review waits while it is reached.
MAX_WORKTREES="${MAX_WORKTREES:-5}"
[ "$WAIT_FOR_CI" = 1 ] || WAIT_FOR_CI=""
SUPABASE_EXCLUDE="${SUPABASE_EXCLUDE:-studio,imgproxy,vector,logflare,supavisor}"
REVIEW_TIMEOUT="${REVIEW_TIMEOUT:-3600}"
POST_TIMEOUT="${POST_TIMEOUT:-900}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-900}"

ROOT="$HOME/repos/$NAME"
STATE="$HOME/pr-bot-state/$NAME"
LOG=""

# cap <seconds> <command...>: runs the command in its own process group and kills the whole group on timeout
# (exit 124), so package managers' children die with it. INT/TERM are passed on to the group.
cap() {
  local t="$1"; shift
  perl -e '
    my $t = shift;
    my $pid = fork();
    if (!defined $pid) { exit 125 }
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV; exit 127 }
    $SIG{ALRM} = sub { kill("KILL", -$pid); waitpid($pid, 0); exit 124 };
    $SIG{INT} = $SIG{TERM} = sub { kill("TERM", -$pid); waitpid($pid, 0); exit 143 };
    alarm $t;
    waitpid($pid, 0);
    alarm 0;
    exit($? >> 8);
  ' "$t" "$@" 2>&1
}

# fail <label> <reason>: prints a stage's failure line and keeps the reason in $FAIL_FILE, which run.sh passes on.
fail() {
  echo "$1 FAIL: $2${LOG:+ (log: $LOG)}"
  [ -z "${FAIL_FILE:-}" ] || echo "$2" > "$FAIL_FILE"
}
die() { fail "$1" "$2"; exit 1; }

# known_cause <text>: one line naming a failure pr-bot knows from the text of an error, or nothing.
known_cause() {
  local line
  if line="$(grep -iE -m1 "hit your .*limit|usage limit|(5-hour|weekly|session|opus|sonnet) limit|limit reached|rate_limit_error" <<< "$1")"; then
    echo "Claude usage limit reached ($(sed -E 's/^[[:space:]]+//' <<< "$line" | cut -c1-160)); retries each pass until it resets"
  elif grep -qiE "/login|sign-in was not accepted|invalid api key|oauth token|authentication_error" <<< "$1"; then
    echo "Claude refused the sign-in: renew CLAUDE_CODE_OAUTH_TOKEN with claude setup-token"
  elif grep -qiE "overloaded|api error: 5[0-9][0-9]|api_error|internal server error" <<< "$1"; then
    echo "Anthropic API unavailable; retries next pass"
  elif grep -iE "could not resolve host|i/o timeout|failed to connect|connection (refused|reset|timed out)|network is unreachable" <<< "$1" | grep -qi github \
    || grep -qiE "error connecting to api\.github\.com|gateway timeout|status code: 5[0-9][0-9]" <<< "$1"; then
    # gh auth status calls a token invalid whenever its request fails, so a network fault must be caught first. A
    # network error must name GitHub on its line: a local stack's refused connection is not GitHub's.
    echo "GitHub unreachable (DNS, network or a GitHub outage); retries next pass"
  elif grep -qiE "bad credentials|HTTP 401|token .*(expired|revoked|invalid)" <<< "$1"; then
    echo "GitHub refused GH_TOKEN: it expired or was revoked"
  elif grep -qiE "API rate limit exceeded|secondary rate limit" <<< "$1"; then
    echo "GitHub API rate limit reached; retries next pass"
  fi
}

# claude_cause <result json> <log> <exit code>: why a headless Claude run failed, or nothing when it did not.
claude_cause() {
  local status
  [ "$3" -ne 0 ] || [ "$(jq -r .is_error "$1" 2>/dev/null)" = true ] || return 0
  status="$(jq -r '.api_error_status // empty' "$1" 2>/dev/null)"
  case "$status" in
    429) known_cause "$(jq -r '.result // empty' "$1")" | grep . || echo "Claude usage limit reached; retries each pass until it resets" ;;
    401|403) echo "Claude refused the sign-in: renew CLAUDE_CODE_OAUTH_TOKEN with claude setup-token" ;;
    5??) echo "Anthropic API unavailable ($status); retries next pass" ;;
    *) known_cause "$(jq -r '.result // empty' "$1" 2>/dev/null; tail -30 "$2")" ;;
  esac
}

# run <cmd...>: runs a command into $LOG and returns its exit code.
run() { echo "\$ $*" >> "$LOG"; "$@" >> "$LOG" 2>&1; }

# step_failed <label> <name>: reports the command that just failed in $LOG, prints the tail and exits.
step_failed() {
  local cause
  cause="$(known_cause "$(tail -30 "$LOG")")"
  fail "$1" "$2${cause:+: $cause}"
  tail -15 "$LOG"
  exit 1
}

# step <label> <name> <cmd...>: runs a command into $LOG; on failure prints the tail and exits.
step() {
  local label="$1" name="$2"; shift 2
  run "$@" || step_failed "$label" "$name"
}

run_dir() { echo "$STATE/$1"; }
wt_dir() { echo "$STATE/$1/wt"; }
meta() { jq -r "$2" "$STATE/$1/meta.json"; }
new_uuid() { python3 -c 'import uuid; print(uuid.uuid4())'; }
dev_port() { echo $((4000 + $1 % 1000)); }
api_port() { echo $((6000 + $1 % 1000)); }
kill_ports() { local p; for p in "$(dev_port "$1")" "$(api_port "$1")"; do lsof -tiTCP:"$p" -sTCP:LISTEN 2>/dev/null | xargs -r kill 2>/dev/null; done; }
is_supabase() { [ -f "$1/supabase/config.toml" ]; }

node_pm_of() {
  if [ -f "$1/pnpm-lock.yaml" ]; then echo pnpm
  elif [ -f "$1/yarn.lock" ]; then echo yarn
  elif [ -f "$1/bun.lockb" ] || [ -f "$1/bun.lock" ]; then echo bun
  elif [ -f "$1/package-lock.json" ]; then echo npm
  fi
}

py_pm_of() {
  if [ -f "$1/uv.lock" ]; then echo uv
  elif [ -f "$1/poetry.lock" ]; then echo poetry
  fi
}

# DB_URL of whichever Supabase stack the config.toml in <dir> resolves to; empty when it is down.
supabase_db_url() {
  (cd "$1" && cap 20 supabase status -o env 2>/dev/null) | sed -n 's/^DB_URL="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | head -1
}

# Tools a session may use without asking. A repo's skills add their own grants on top, and EXTRA_TOOLS adds more.
ALLOWED="Read,Grep,Glob,Write,Edit,Skill,Bash(gh pr view*),Bash(gh pr diff*),Bash(gh pr checks*),Bash(gh pr list*),Bash(gh issue view*),Bash(gh repo view*),Bash(git diff*),Bash(git log*),Bash(git show*),Bash(git status*),Bash(git blame*),Bash(git grep*),Bash(git ls-files*),Bash(git rev-parse*),Bash(git merge-base*),Bash(git fetch*),Bash(export *),Bash(cd*),Bash(cp*),Bash(mv*),Bash(rm*),Bash(mkdir*),Bash(sed*),Bash(cat*),Bash(grep*),Bash(ls*),Bash(find*),Bash(head*),Bash(tail*),Bash(wc*),Bash(curl*),Bash(jq*),Bash(lsof*),Bash(kill*),Bash(sleep*),Bash(pnpm*),Bash(npm*),Bash(npx*),Bash(yarn*),Bash(bun*),Bash(bunx*),Bash(node*),Bash(tsx*),Bash(python*),Bash(pytest*),Bash(mypy*),Bash(ruff*),Bash(poetry*),Bash(uv*),Bash(go*),Bash(cargo*),Bash(docker ps*),Bash(docker logs*),Bash(docker exec supabase_*),Bash(psql*),Bash(supabase start*),Bash(supabase stop*),Bash(supabase status*),Bash(supabase db reset*),Bash(supabase db lint*),Bash(supabase db diff*),Bash(supabase migration list*),mcp__playwright"
# Never: changing the repo or the PR's state, or reaching a hosted database other than through a read-only role (README). Posting a review is the post skill's job.
DENIED="Bash(git push*),Bash(git commit*),Bash(git -C * push*),Bash(git -C * commit*),Bash(git -c * push*),Bash(git -c * commit*),Bash(git --git-dir* push*),Bash(git --git-dir* commit*),Bash(git --work-tree* push*),Bash(git --work-tree* commit*),Bash(gh pr merge*),Bash(gh pr close*),Bash(gh pr edit*),Bash(gh pr ready*),Bash(gh issue edit*),Bash(gh repo*delete*),Bash(supabase*--linked*),Bash(supabase*--db-url*),Bash(supabase*--remote*),Bash(supabase link*),Bash(bunx supabase*--linked*),Bash(bunx supabase*--db-url*),Bash(bunx supabase*--remote*),Bash(bunx supabase link*),mcp__supabase"

# Flags for every headless session on a PR: the review, the post and later questions. A shell redirect is checked
# against path-scoped Edit rules only, so the run folder, which holds the worktree, gets one. $1 is absolute, so
# `/$1` gives the `//` prefix Claude Code reads as the filesystem root; a single `/` anchors at the cwd.
claude_flags() {
  printf '%s\n' --model "$MODEL" --permission-mode dontAsk --add-dir "$1" \
    --allowedTools "$ALLOWED,Edit(/$1/**)${EXTRA_TOOLS:+,$EXTRA_TOOLS}" --disallowedTools "$DENIED"
}
