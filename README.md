# pr-bot

Reviews every new pull request on a Linux host of your own with Claude Code, and posts the review on GitHub as the
account whose tokens it holds. Any review and comment skills plug in: a repository names a review prompt and a post
prompt in `.claude/pr-bot.env`, and the bot runs them in one headless session on a worktree of the PR, with the
repo's dependencies installed and its local Supabase stack up.

Follow-ups are opt-in. With `REQUESTED_ONLY=1` on the host and a `FOLLOWUP_PROMPT` in the repo, a PR that requests
your review again after a push is reviewed again in its original session, so the skill sees its own earlier round.
Without them the bot reviews each PR once and the follow-up is yours.

## How a pass works

A systemd timer starts `pr-bot-run` 2 minutes after the last pass ended. For each repo configured on the host:

1. **Preflight.** Fetch, detach the clone `~/repos/<name>` at the default branch's head, start its base Supabase stack
   if it is down and apply new migrations to it, and remove the worktree of every PR merged or closed since. The base
   stack is disposable: if `supabase migration up` fails, usually because old local rows break a new migration,
   `supabase db reset --local` rebuilds it and the pass goes on. If the reset fails too, the preflight fails, and keeps
   failing without another reset until the default branch moves or you reset the stack by hand (see Running it).
2. **Discover.** Queue each open PR opened after `SINCE` that is not a draft, not from a fork, not yours, not labelled
   `no-ai-review` and never reviewed by the token's account; with `REQUESTED_ONLY=1`, only PRs that request its review.
   With `REQUESTED_ONLY=1` and a `FOLLOWUP_PROMPT`, a PR reviewed at an earlier head that requests the review again
   is queued as a follow-up. With `WAIT_FOR_CI=1`, a queued PR whose head still has Actions runs going waits for a
   later pass, so the review sees CI's result. Naming PRs (`pr-bot sweep <name> 412`) lifts all but
   the last of those.
3. **Per PR, one at a time** (`engine/run.sh`):
   - `prepare.sh`: a worktree at the PR head under `~/pr-bot-state/<name>/<n>/wt`, with every `.claude/`, `CLAUDE.md`
     and `.mcp.json` taken from the default branch, the clone's untracked local env
     files (`.env`, `.env.local`, `.env.development*`, `.env.test*`), its own Supabase stack on ports 551xx when it
     touches `supabase/migrations`, seeds or `config.toml`, and every lock file's install. `context.md` tells the
     session its ports and database; a stack or install failure goes in there as evidence.
   - `review.sh`: `claude -p` in the worktree with `REVIEW_PROMPT`, `context.md` appended to the system prompt. A
     follow-up moves the same worktree to the new head and resumes the PR's review session with `FOLLOWUP_PROMPT`.
   - `post.sh`: resumes that session with `POST_PROMPT`, then records the review the account now has at that head
     (`posted.json`), submitted or pending.
   - The PR's own stack stops; the worktree and session stay for questions until the PR closes.
   - A new PR waits while `MAX_WORKTREES` (default 5, set in the env file) worktrees are held across every repo; a
     follow-up reuses its own. Merged and closed PRs are cleared at the start of every pass, which frees one.
4. **Notify.** One Discord message per review posted or failed, one when a repo's preflight has failed
   `ALERT_AFTER` passes in a row (default 3) and one when it stops failing, one when the base stack was reset, naming
   the migration that failed (existing rows in a hosted database can break it too), and one when `MAX_WORKTREES` first
   holds a review back (naming the PRs holding them) and when it clears. A failure names its stage and, when pr-bot
   knows it, its cause: a Claude usage limit (with the reset the CLI gave), a refused Claude or GitHub sign-in, the
   API or GitHub being unreachable, a timeout, or the post command the permissions refused. A PR that keeps failing
   for the same cause is reported once.

A failed PR resumes from its failed stage on the next pass. A head that moves before the post starts again from
prepare.

## What it costs and what it can reach

- Each review is a session on the Claude plan behind `CLAUDE_CODE_OAUTH_TOKEN` (Opus unless `MODEL` says otherwise),
  so it counts against that plan's limits. One review runs at a time.
- An approval the post skill submits counts as that account's approval. On a repo whose ruleset needs one approval,
  a clean review makes the PR mergeable with no person reading it.
- A review runs the PR's code (install scripts, tests, builds) as `reviewer`, which is in the `docker` group and so
  is root on the host in all but name. Configure only repos whose every writer you trust.
- Sessions run in `dontAsk` mode: tools outside `engine/lib.sh`'s allow list, the skill's own grants (which last
  only the turn that loads the skill) and `EXTRA_TOOLS` are refused, and so is a file-tool write or shell redirect
  outside the worktree and the PR's run folder, whose `tmp/` is the session's scratch. A script the session runs
  (`node -e`, `python`, the PR's own tests) still writes wherever `reviewer` can. Pushing, committing, merging,
  closing or editing a PR and any hosted Supabase command are always refused. Posting a review is left to the
  post skill.
- Give the host no hosted database key and no model API key: each repo's env files point at its local stack. The
  one exception is a read-only role: a URL for a Postgres role with `SELECT` on the tables a review may read, its
  transactions read-only, set in the env file, where every session sees it. Any PR's code can read it too, so grant
  only data every writer to the repo may see.

## Files

| File | What it is |
|---|---|
| `install.sh` | Run as root: `reviewer` user, toolchain, `pr-bot*` commands, systemd units |
| `bin/pr-bot` | The command line: `sweep`, `status`, `ask`, `open`, `teardown`, `repos` |
| `bin/pr-bot-setup` | Run as `reviewer` after any config change: clones each repo, links the shared Claude config, checks Claude answers |
| `bin/pr-bot-run` | One pass, started by the timer |
| `engine/` | `sweep.sh` (preflight, discover, the loop), `run.sh`, `prepare.sh`, `review.sh`, `post.sh`, `teardown.sh` |
| `repos/<name>.env` | One per reviewed repo, on the host only (gitignored); `repos/example.env` shows its shape |
| `pr-bot.env.example` | Shape of a reviewed repo's `.claude/pr-bot.env` |
| `env.example` | Shape of `~reviewer/.config/pr-bot/env`: tokens and the webhook (mode 600, never committed) |
| `claude-settings.json` | The bot's `~/.claude/settings.json` |
| `systemd/pr-bot.{service,timer}` | A pass 2 minutes after the last one ended, so passes never overlap |
| `sync.sh`, `sync.conf.example` | Run on your laptop: copies gitignored Claude commands and project memory to the host |

## Install

On an Ubuntu 24.04 host with Docker. The clone lives in `/opt/pr-bot`, which the bot user can read but not change:

```bash
sudo git clone https://github.com/TandemCreativeDev/pr-bot.git /opt/pr-bot
sudo bash /opt/pr-bot/install.sh
```

Update later with `sudo git -C /opt/pr-bot pull && sudo bash /opt/pr-bot/install.sh`. `install.sh` copies the
invoking user's `authorized_keys` to `reviewer`, so `sync.sh` reaches it with the same key.

## Configuration

Two places, so a repo carries its own review rules and a host only says which repos it watches:

| File | Where | Holds |
|---|---|---|
| `.claude/pr-bot.env` | in the reviewed repo, read from its default branch | `REVIEW_PROMPT`, `POST_PROMPT` and optional tuning: `pr-bot.env.example` |
| `repos/<name>.env` | in `/opt/pr-bot` on the host, gitignored | `REPO`, `SINCE`, and any repo setting to override on this host: `repos/example.env` |
| `~reviewer/.config/pr-bot/env` | the bot user's home, mode 600 | tokens and the Discord webhook: `env.example` |

The repo file is read as plain `KEY=value` lines, never run, and only from the clone at the default branch. The
session's skills, instructions and settings come from that branch too, so a PR cannot change the rules it is reviewed
by. Its code still runs during the review.

## Add a repo

1. **Tokens, once per host.** `claude setup-token` on a machine with a browser, and a fine-grained GitHub token
   (permissions in `env.example`; an organisation may have to approve it). Put both in
   `~reviewer/.config/pr-bot/env`: `sudo -u reviewer nano /home/reviewer/.config/pr-bot/env` (a full path: your shell would expand `~` to your own home).
2. **In the repo**, commit `.claude/pr-bot.env` naming its review and post prompts.
3. **On the host**, `sudo cp /opt/pr-bot/repos/example.env /opt/pr-bot/repos/<name>.env` and set `REPO`, then either
   `REQUESTED_ONLY=1` (review only PRs that request you) or `SINCE` (now: `date -u +%FT%TZ`, so PRs already open are
   left alone). The first pass takes every PR that qualifies, one at a time.
4. **Setup.** `sudo -u reviewer -i pr-bot-setup` clones it to `~reviewer/repos/<name>`.
5. **Env files.** Write the repo's untracked env files in the clone, pointing at the local stack only. For a Supabase
   repo, start the stack once (`cd ~/repos/<name> && supabase start`) and copy the URL and keys from `supabase status`.
   Leave model API keys out, so nothing in a review can spend credits beyond the Claude plan.
6. **gh extensions.** If the review skill calls one (`gh stack`, for example), list it in `PR_BOT_GH_EXTENSIONS` in
   the env file and re-run `pr-bot-setup`.
7. **Skills.** The prompts' skills must reach the session: from the repo's own `.claude/skills`, or from the shared
   config (`PR_BOT_CLAUDE_CONFIG`, plus `./sync.sh` on your laptop for its gitignored parts).
8. **Try one PR**, then start the timer:

   ```bash
   sudo -u reviewer -i pr-bot sweep <name> <pr>
   sudo systemctl enable --now pr-bot.timer
   ```

## Running it

All as `reviewer` (`sudo -u reviewer -i ...`), except the journal and the timer. Without `-i`, sudo's shorter PATH
cannot find `claude` or `pr-bot`. Name paths under `/home/reviewer` in full: your own shell expands a glob there
before sudo runs, cannot read the folder, and fails with `zsh: no matches found`. Run a glob inside reviewer's shell
instead: `sudo -u reviewer -i bash -c 'ls ~/.cache/ms-playwright/chromium*'`.

| Want | Run |
|---|---|
| Watch passes | `journalctl -u pr-bot -f` |
| Where each PR got to | `pr-bot status <name>` |
| Ask a review's session a question | `pr-bot ask <name> <pr> "why ..."` |
| Resume a review interactively | `pr-bot open <name> <pr>`, then the command it prints |
| Review a PR by hand, now | `pr-bot sweep <name> <pr>` |
| Rebuild a base stack whose reset failed | `sudo -u reviewer -i bash -c 'cd ~/repos/<name> && supabase db reset'` |
| Pause | `sudo systemctl stop pr-bot.timer` |

## Sync

`PR_BOT_HOST=reviewer@<host> ./sync.sh` on your laptop, one way, after changing either of:

- the gitignored parts of the shared Claude config: `commands/` and `skills/_shared/fragments/repo-*.md`;
- the project memory of a repo in `sync.conf`, copied into the folder Claude Code uses for `~reviewer/repos/<name>`.

The tracked part of the shared config updates itself: each pass pulls `~reviewer/claude-config`.

## Known gaps

- claude.ai connectors (an issue tracker, for example) may not load under a `setup-token` login. A review skill that reads
  tickets through one then works without them.
- Worktrees live outside the clone, so project memory reaches a session only if Claude Code keys a worktree's memory
  to its main checkout. Check which folder under `~reviewer/.claude/projects/` the first session wrote to.
- Nothing watches the bot: if the host is down, no message says so.
