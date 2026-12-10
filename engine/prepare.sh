#!/usr/bin/env bash
# Builds one PR's environment: a worktree at its head, the clone's untracked env files, its own Supabase stack when
# it touches the schema (the base stack otherwise), its dependencies, and context.md, which tells the review
# session where everything is.
#
# Usage: NAME=<repo config> prepare.sh <pr>
# A stack or install failure is written into context.md as evidence rather than stopping: a migration that does not
# apply is a finding.

. "$(dirname "$0")/lib.sh"
N="${1:?usage: prepare.sh <pr>}"
RUN="$(run_dir "$N")"; WT="$(wt_dir "$N")"
mkdir -p "$RUN"
FAIL_FILE="$RUN/failed.txt"
LOG="$RUN/prepare.log"; : > "$LOG"
cd "$ROOT" || exit 1

jq -e ".[] | select(.number==$N)" "$STATE/queue.json" > "$RUN/meta.json" 2>/dev/null \
  || die PREPARE "#$N is not in the queue: run sweep.sh $N"
SHA="$(meta "$N" .sha)"; BASE="$(meta "$N" .base)"; MIG="$(meta "$N" .mig)"
PORT="$(dev_port "$N")"; API_PORT="$(api_port "$N")"
APP_PORTS="3000 $PORT
5173 $PORT
8000 $API_PORT"

# --- worktree at the PR head -----------------------------------------------------------------------
step PREPARE "fetch" git fetch --quiet origin "$BASE" "pull/$N/head"
if [ -e "$WT/.git" ]; then
  step PREPARE "checkout $SHA" git -C "$WT" checkout --quiet --force --detach "$SHA"
  step PREPARE "clean worktree" git -C "$WT" clean -fdq
else
  step PREPARE "worktree add" git worktree add --quiet --detach "$WT" "$SHA"
fi

# What steers the session comes from the default branch, so a PR is not reviewed by its own rules.
DEFAULT="$(git symbolic-ref --short refs/remotes/origin/HEAD | cut -d/ -f2-)"
RULES=(':(glob)**/.claude/**' ':(glob)**/CLAUDE.md' ':(glob)**/.mcp.json')
OWN_RULES="$(git -C "$WT" diff --name-only --no-renames "origin/$DEFAULT" HEAD -- "${RULES[@]}")"
if [ -n "$OWN_RULES" ]; then
  # Only the files that differ: restore fails on a pattern that matches nothing.
  step PREPARE "restore review rules" git -C "$WT" restore --source="origin/$DEFAULT" --staged --worktree --pathspec-from-file=- <<< "$OWN_RULES"
fi

# Local env files only: .env, .env.local, .env.development*, .env.test*, never one for a remote or production.
git ls-files --others --ignored --exclude-standard --directory 2>/dev/null \
  | grep -E '(^|/)(\.env(\.local|\.development[^/]*|\.test[^/]*)?|\.dev\.vars)$' | grep -v node_modules \
  | while read -r f; do mkdir -p "$WT/$(dirname "$f")"; cp "$f" "$WT/$f"; done

# remap ':<old port>' to ':<new port>' in every copied env file
remap_env() {
  local map="$1" f
  git -C "$WT" ls-files --others --ignored --exclude-standard --directory 2>/dev/null | grep -E '(^|/)\.env[^/]*$' | grep -v node_modules \
    | while read -r f; do
        printf '%s\n' "$map" | while read -r old new; do
          [ -n "$old" ] && perl -pi -e "s/:${old}(?=[^0-9]|\$)/:${new}/g" "$WT/$f"
        done
      done
}

# --- database --------------------------------------------------------------------------------------
STACK_NOTE=""
if [ "$MIG" = "true" ]; then
  # One review runs at a time, so a PR's own stack always takes slot 1 (ports 551xx), beside the base stack.
  MAP="$(python3 "$ENGINE/patch_supabase.py" "$WT/supabase/config.toml" 1 "$N" "$PORT")" \
    || die PREPARE "could not patch supabase/config.toml"
  remap_env "$MAP
$APP_PORTS"
  (cd "$WT" && cap 120 supabase stop --no-backup) >> "$LOG" 2>&1
  START_OUT="$(cd "$WT" && cap 600 supabase start -x "$SUPABASE_EXCLUDE" 2>&1)"
  START_RC=$?
  printf '%s\n' "$START_OUT" >> "$LOG"
  if [ "$START_RC" -ne 0 ]; then
    STACK_NOTE="\`supabase start\` on a fresh stack with this PR's migrations and seed FAILED (exit $START_RC). That is a blocking finding in itself; this is its evidence:
$(printf '%s\n' "$START_OUT" | tail -25 | sed 's/^/  | /')"
  fi
else
  remap_env "$APP_PORTS"
fi
DB_URL=""
is_supabase "$WT" && DB_URL="$(supabase_db_url "$WT")"

# --- dependencies: a repo can carry a JS and a Python toolchain ------------------------------------
INSTALLS=()
case "$(node_pm_of "$WT")" in
  pnpm) INSTALLS+=("pnpm install --frozen-lockfile") ;;
  yarn) INSTALLS+=("yarn install --frozen-lockfile") ;;
  bun) INSTALLS+=("bun install --frozen-lockfile") ;;
  npm) INSTALLS+=("npm ci") ;;
esac
# A Python project may sit below the root (apps/api/pyproject.toml): install each one with a lock file.
while read -r lock; do
  [ -n "$lock" ] || continue
  dir="$(dirname "$lock")"
  case "$(basename "$lock")" in
    uv.lock) INSTALLS+=("cd $dir && uv sync") ;;
    poetry.lock) INSTALLS+=("cd $dir && poetry install --no-interaction") ;;
  esac
done < <(cd "$WT" && git ls-files '*uv.lock' '*poetry.lock')
INSTALL_FAIL=""
for cmd in "${INSTALLS[@]+"${INSTALLS[@]}"}"; do
  if ! (cd "$WT" && CI=1 cap "$INSTALL_TIMEOUT" sh -c "$cmd") >> "$RUN/install.log" 2>&1; then
    INSTALL_FAIL="$cmd"; break
  fi
done

# --- context for the session -----------------------------------------------------------------------
mkdir -p "$RUN/tmp"
{
  echo "## pr-bot environment"
  echo
  echo "You are reviewing PR #$N of $REPO unattended: nobody will answer a question, so decide and carry on."
  echo "Worktree (your cwd, detached at the PR head $SHA): $WT"
  echo "Your ports: app $PORT, API $API_PORT. Env files had :3000 and :5173 rewritten to :$PORT and :8000 to :$API_PORT,"
  echo "so start servers on these ports, in the background, and stop them before you finish."
  echo "Scratch: $RUN/tmp. Write probes, logs and redirected output there: a write outside $WT and $RUN, /tmp included,"
  echo "is refused. Start each command with the command itself: \`export VAR=value && cmd\`, not \`VAR=value cmd\`, and"
  echo "\`cd <dir> && git ...\`, not \`git -C <dir> ...\`; the other forms are refused."
  if [ -n "$OWN_RULES" ]; then
    echo "These files are the default branch ($DEFAULT) copies, on purpose, so git status shows them as changed although"
    echo "the checkout is the PR's head. Review the PR's version with \`git show HEAD:<path>\`:"
    printf '%s\n' "$OWN_RULES" | sed 's/^/  - /'
  fi
  if [ "$MIG" = "true" ]; then
    echo "Database: this PR's own Supabase stack, fresh from its migrations and seed. DB_URL=$DB_URL"
    echo "It is yours alone: write the rows a probe needs, and \`supabase db reset\` from your cwd rebuilds it."
  elif [ -n "$DB_URL" ]; then
    echo "Database: the base Supabase stack, at the default branch's schema (this PR changes none). DB_URL=$DB_URL"
    echo "Later reviews use it too: wrap every probe that writes in BEGIN; ... ROLLBACK;."
  fi
  [ -n "$DB_URL" ] && echo "Use \`psql \"\$DB_URL\"\` for SQL. That stack is local: a hosted database is reached only through a read-only URL the repo's review skill names, when the env file sets one."
  if [ -n "$STACK_NOTE" ]; then echo; echo "$STACK_NOTE"; fi
  if [ -n "$INSTALL_FAIL" ]; then
    echo
    echo "\`$INSTALL_FAIL\` FAILED, so gates and probes that need dependencies may not run:"
    tail -20 "$RUN/install.log" | sed 's/^/  | /'
  fi
} > "$RUN/context.md"

echo "$SHA" > "$RUN/prepare.ok"
echo "PREPARE PASS #$N ($([ "$MIG" = true ] && echo "own stack" || echo "base stack"), port $PORT${INSTALL_FAIL:+, install FAILED})"
