#!/usr/bin/env bash
# Installs the PR review bot on an Ubuntu 24.04 host. Run as root (sudo bash install.sh) from the clone.
# Safe to re-run: every step checks before it changes anything.
#
# Run it from the clone in /opt/pr-bot (README). Makes the `reviewer` user (docker group, no sudo), installs the toolchain the reviews need, and installs the
# systemd timer. It does not write secrets: put them in ~reviewer/.config/pr-bot/env afterwards (README).
set -euo pipefail

BOT_USER=reviewer
NODE_MAJOR=24
BUN_VERSION=1.3.14
SUPABASE_VERSION=3.1.0
HERE="$(cd "$(dirname "$0")" && pwd)"

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker is not installed" >&2; exit 1; }

echo "== user"
id "$BOT_USER" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$BOT_USER"
usermod -aG docker "$BOT_USER"
HOME_DIR="$(getent passwd "$BOT_USER" | cut -d: -f6)"
# From the bot's home: npm and others fail in a directory the bot user cannot enter, such as the caller's home.
as_bot() { sudo -u "$BOT_USER" -H bash -lc "cd ~ && $*"; }

echo "== apt packages"
apt-get update -qq
apt-get install -y -qq git jq perl lsof curl unzip ca-certificates gnupg rsync \
  postgresql-client python3 python3-venv python3-pip pipx

if ! command -v gh >/dev/null; then
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /usr/share/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -qq && apt-get install -y -qq gh
fi

if ! node --version 2>/dev/null | grep -q "^v$NODE_MAJOR\."; then
  curl -fsSL "https://deb.nodesource.com/setup_$NODE_MAJOR.x" | bash -
  apt-get install -y -qq nodejs
fi

if ! supabase --version 2>/dev/null | grep -qx "$SUPABASE_VERSION"; then
  deb="$(mktemp --suffix .deb)"
  curl -fsSL -o "$deb" "https://github.com/supabase/cli/releases/download/v$SUPABASE_VERSION/supabase_${SUPABASE_VERSION}_linux_amd64.deb"
  dpkg -i "$deb" && rm -f "$deb"
fi

echo "== $BOT_USER toolchain"
as_bot "command -v bun >/dev/null && bun --version | grep -qx $BUN_VERSION || curl -fsSL https://bun.sh/install | bash -s bun-v$BUN_VERSION"
as_bot "command -v poetry >/dev/null || pipx install poetry"
as_bot "command -v claude >/dev/null || curl -fsSL https://claude.ai/install.sh | bash"
as_bot "grep -q 'pr-bot PATH' ~/.profile || printf '%s\n' '# pr-bot PATH' 'export PATH=\"\$HOME/.local/bin:\$HOME/.bun/bin:\$PATH\"' >> ~/.profile"
# Playwright's browser needs system libraries, which only root can install.
(cd / && npx -y playwright@latest install-deps chromium >/dev/null)
as_bot "npx -y playwright@latest install chromium >/dev/null"

echo "== layout"
# The laptop's sync.sh logs in as the bot user with the key that already reaches the admin account.
ADMIN="${SUDO_USER:-}"
if [ -n "$ADMIN" ] && [ -f "/home/$ADMIN/.ssh/authorized_keys" ] && [ ! -f "$HOME_DIR/.ssh/authorized_keys" ]; then
  install -d -o "$BOT_USER" -g "$BOT_USER" -m 700 "$HOME_DIR/.ssh"
  install -o "$BOT_USER" -g "$BOT_USER" -m 600 "/home/$ADMIN/.ssh/authorized_keys" "$HOME_DIR/.ssh/authorized_keys"
fi
as_bot "mkdir -p ~/.config/pr-bot ~/.claude/projects && chmod 700 ~/.config/pr-bot"
[ -f "$HOME_DIR/.config/pr-bot/env" ] || install -o "$BOT_USER" -g "$BOT_USER" -m 600 "$HERE/env.example" "$HOME_DIR/.config/pr-bot/env"
[ -f "$HOME_DIR/.claude/settings.json" ] || install -o "$BOT_USER" -g "$BOT_USER" -m 644 "$HERE/claude-settings.json" "$HOME_DIR/.claude/settings.json"
# The bot runs the scripts from this clone, which it can read but not change.
for cmd in pr-bot pr-bot-run pr-bot-setup; do ln -sfn "$HERE/bin/$cmd" "/usr/local/bin/$cmd"; done
sudo -u "$BOT_USER" test -r "$HERE/engine/lib.sh" || { echo "$BOT_USER cannot read $HERE: clone it to /opt/pr-bot" >&2; exit 1; }

echo "== systemd"
install -m 644 "$HERE/systemd/pr-bot.service" "$HERE/systemd/pr-bot.timer" /etc/systemd/system/
systemctl daemon-reload
echo "Installed. The timer stays off until the env file is filled in: see README, 'First start'."
