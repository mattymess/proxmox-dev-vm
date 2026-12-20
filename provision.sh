#!/usr/bin/env bash
# ==============================================================================
# provision.sh
# Idempotent setup and update script for the remote dev VM. Runs as the normal
# (sudo-capable) user on first boot via cloud-init, and again whenever you run
# `dev-update`.
#
# Installs this script plus bin/ and share/ into /opt/proxmox-dev-vm. To update
# the scripts themselves, get a newer copy of this repo onto the VM (git clone /
# git pull / scp) and run its provision.sh once.
# ==============================================================================
set -euo pipefail

INSTALL_DIR="/opt/proxmox-dev-vm"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

APT=(sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 -o Acquire::Retries=5 -y)
# Retry transient network failures on every download.
fetch() { curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "$@"; }

ARCH=$(uname -m)
case "$ARCH" in
  x86_64)  CADDY_ARCH="amd64" ;;
  aarch64) CADDY_ARCH="arm64" ;;
  *)       echo "Unsupported architecture: $ARCH"; exit 1 ;;
esac

# --- Install scripts into /opt/proxmox-dev-vm ---------------------------------
echo "==> [1/7] Installing proxmox-dev-vm scripts into $INSTALL_DIR..."
if [ "$SRC_DIR" != "$INSTALL_DIR" ]; then
  sudo rm -rf "$INSTALL_DIR.new"
  sudo mkdir -p "$INSTALL_DIR.new"
  sudo cp -r "$SRC_DIR/provision.sh" "$SRC_DIR/bin" "$SRC_DIR/share" "$INSTALL_DIR.new/"
  sudo chown -R root:root "$INSTALL_DIR.new"
  sudo rm -rf "$INSTALL_DIR"
  sudo mv "$INSTALL_DIR.new" "$INSTALL_DIR"
fi
for tool in "$INSTALL_DIR"/bin/*; do
  sudo ln -sfn "$tool" "/usr/local/bin/$(basename "$tool")"
done

echo "==> [2/7] Updating OS packages & installing base dependencies..."
# Tailscale and mise come from their signed apt repos, so `apt-get upgrade`
# (dev-update) keeps them current. Each key is fetched once and trusted from
# then on.
TS_KEYRING=/usr/share/keyrings/tailscale-archive-keyring.gpg
TS_LIST=/etc/apt/sources.list.d/tailscale.list
if [ ! -s "$TS_KEYRING" ] || [ ! -s "$TS_LIST" ]; then
  echo "==> Adding Tailscale apt repository..."
  # shellcheck source=/dev/null
  CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  TS_TMP="$(mktemp -d)"
  fetch "https://pkgs.tailscale.com/stable/ubuntu/${CODENAME}.noarmor.gpg" -o "$TS_TMP/keyring.gpg"
  fetch "https://pkgs.tailscale.com/stable/ubuntu/${CODENAME}.tailscale-keyring.list" -o "$TS_TMP/tailscale.list"
  sudo install -D -m 0644 "$TS_TMP/keyring.gpg" "$TS_KEYRING"
  sudo install -D -m 0644 "$TS_TMP/tailscale.list" "$TS_LIST"
  rm -rf "$TS_TMP"
fi

# mise's repo is enabled with extrepo, as mise's docs recommend: extrepo pins
# the signing key from Debian's curated extrepo-data list.
if [ ! -s /etc/apt/sources.list.d/extrepo_mise.sources ]; then
  echo "==> Adding mise apt repository..."
  "${APT[@]}" update
  "${APT[@]}" install extrepo
  sudo extrepo enable mise
fi

"${APT[@]}" update
"${APT[@]}" upgrade
# Used by these scripts and the VM setup:
"${APT[@]}" install \
  qemu-guest-agent git curl zsh docker.io docker-compose-v2 ufw fail2ban \
  unattended-upgrades jq python3 tailscale mise zsh-autosuggestions zsh-syntax-highlighting
# General dev tools for you and your agents:
"${APT[@]}" install build-essential ripgrep fd-find fzf gh wget unzip
# Ubuntu names fd's command `fdfind`; make `fd` work too.
mkdir -p "$HOME/.local/bin"
ln -sfn /usr/bin/fdfind "$HOME/.local/bin/fd"

sudo usermod -aG docker "$USER"
if [ "$(getent passwd "$USER" | cut -d: -f7)" != /usr/bin/zsh ]; then
  echo "==> Setting zsh as the login shell for $USER..."
  sudo usermod -s /usr/bin/zsh "$USER"
fi

# --- Docker: publish container ports on localhost only ------------------------
# Docker writes its own iptables rules that bypass UFW, so `-p 3000:3000` would
# otherwise be reachable from the whole network. Bind published ports to
# 127.0.0.1 by default; reach them through SSH forwarding, `tailscale serve` or
# Caddy (`dev-route`), like any other dev server.
DOCKER_DAEMON_JSON=/etc/docker/daemon.json
if [ "$(sudo jq -r '.ip // empty' "$DOCKER_DAEMON_JSON" 2>/dev/null)" != "127.0.0.1" ]; then
  echo "==> Binding Docker published ports to 127.0.0.1..."
  sudo mkdir -p /etc/docker
  if sudo test -s "$DOCKER_DAEMON_JSON"; then
    sudo jq '.ip = "127.0.0.1"' "$DOCKER_DAEMON_JSON" | sudo tee "$DOCKER_DAEMON_JSON.new" >/dev/null
  else
    echo '{ "ip": "127.0.0.1" }' | sudo tee "$DOCKER_DAEMON_JSON.new" >/dev/null
  fi
  sudo mv "$DOCKER_DAEMON_JSON.new" "$DOCKER_DAEMON_JSON"
  sudo systemctl restart docker
fi

# --- 4GB Swap File ------------------------------------------------------------
if [ ! -f /swapfile ]; then
  echo "==> Creating 4GB swapfile..."
  sudo fallocate -l 4G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi

# --- Caddy with your DNS provider's plugin -------------------------------------
# The provider is set in share/caddy-dns.sh (Cloudflare by default). Custom
# builds come from Caddy's official build server. It publishes no checksums for
# custom builds, so we rely on HTTPS and sanity-check the binary.
# shellcheck source=share/caddy-dns.sh
. "$INSTALL_DIR/share/caddy-dns.sh"
CADDY_DNS_MODULE="dns.providers.${CADDY_DNS_PLUGIN##*/}"
echo "==> [3/7] Installing/updating Caddy with the $DNS_PROVIDER_NAME DNS plugin ($CADDY_ARCH)..."
CADDY_URL="https://caddyserver.com/api/download?os=linux&arch=${CADDY_ARCH}&p=${CADDY_DNS_PLUGIN//\//%2F}"
CADDY_TMP="$(mktemp)"
if fetch "$CADDY_URL" -o "$CADDY_TMP" && chmod +x "$CADDY_TMP" \
   && "$CADDY_TMP" list-modules 2>/dev/null | grep -xF "$CADDY_DNS_MODULE" >/dev/null; then
  NEW_VER="$("$CADDY_TMP" version)"
  OLD_VER="$(/usr/local/bin/caddy version 2>/dev/null || true)"
  # Also replace a binary built for another DNS provider (same version string).
  if [ "$NEW_VER" != "$OLD_VER" ] \
     || ! /usr/local/bin/caddy list-modules 2>/dev/null | grep -xF "$CADDY_DNS_MODULE" >/dev/null; then
    sudo install -m 0755 "$CADDY_TMP" /usr/local/bin/caddy
    echo "    Caddy: ${OLD_VER:-none} -> $NEW_VER ($CADDY_DNS_MODULE)"
    CADDY_CHANGED=1
  fi
elif [ -x /usr/local/bin/caddy ]; then
  echo "Warning: Caddy download failed; keeping existing $(/usr/local/bin/caddy version)."
else
  rm -f "$CADDY_TMP"
  echo "Error: could not download Caddy from the build server." >&2
  exit 1
fi
rm -f "$CADDY_TMP"

sudo groupadd --system caddy 2>/dev/null || true
sudo useradd --system --gid caddy --create-home --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy 2>/dev/null || true
sudo mkdir -p /etc/caddy/sites
sudo chown -R caddy:caddy /var/lib/caddy

cat << 'SERVICE' | sudo tee /etc/systemd/system/caddy.service >/dev/null
[Unit]
Description=Caddy Web Server
After=network-online.target
Wants=network-online.target
# Written by `dev-init` once a domain and DNS provider credentials are configured.
ConditionPathExists=/etc/caddy/Caddyfile

[Service]
Type=notify
User=caddy
Group=caddy
EnvironmentFile=/etc/caddy/caddy.env
ExecStart=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ProtectSystem=full
PrivateTmp=true

[Install]
WantedBy=multi-user.target
SERVICE
sudo systemctl daemon-reload
if [ -f /etc/caddy/Caddyfile ]; then
  sudo systemctl enable caddy
  # A Caddyfile that no longer fits the binary (e.g. after changing the DNS
  # provider) must not stop the rest of provisioning.
  if [ "${CADDY_CHANGED:-0}" = 1 ] && ! sudo systemctl restart caddy; then
    echo "Warning: Caddy failed to restart. If you changed the DNS provider, run dev-init;"
    echo "         otherwise see: journalctl -u caddy -n 50"
  fi
fi

# --- mise: Node.js, Bun, Corepack, npm agent CLIs, Starship & zoxide ----------
# mise checks Node.js downloads against Node's signed SHASUMS256.txt and Bun
# downloads against Bun's published checksums. Tools go in the global config
# (~/.config/mise/config.toml), which applies wherever a project pins nothing.
# A tool is added only when that config lacks it, so a version you set there
# yourself is kept. Codex, Gemini CLI and Corepack use mise's npm backend, so
# they stay installed whichever Node.js version a project switches to.
# Corepack's package also provides the pnpm and yarn commands.
echo "==> [4/7] Installing/updating Node.js LTS, Bun, Corepack, npm agent CLIs, Starship & zoxide (mise)..."
# Same PATH as every shell gets (mise shims first).
# shellcheck source=share/shell/env.sh
. "$INSTALL_DIR/share/shell/env.sh"
export MISE_YES=1

# Run from $HOME, outside any project, so mise reads only the global config.
cd "$HOME"
mkdir -p "$HOME/projects" # where repos go; trusted for mise below
# Also read .nvmrc, .node-version and package.json, not just mise.toml, so
# repos set up for nvm or fnm keep working (mise reads devEngines.runtime in
# package.json, not engines.node).
mise settings add idiomatic_version_file_enable_tools node
# Trust every mise config under ~/projects (where dev-init says to clone repos),
# so agents in a fresh clone are never stopped by mise's trust check. A cloned
# repo's mise.toml can then set env vars and run hooks on `cd` without asking.
# (`settings add` would append the path again on every run.)
if ! mise settings get trusted_config_paths | jq -e --arg p "$HOME/projects" 'index($p)' >/dev/null; then
  mise settings add trusted_config_paths "$HOME/projects"
fi
MISE_GLOBAL_TOOLS="$(mise ls --global --json | jq -r 'keys[]')"
MISE_NEW_TOOLS=()
# Starship and zoxide are installed even when share/shell/zshrc's switches leave
# them off, so turning them on needs no reprovisioning.
for spec in node@lts bun@latest npm:corepack@latest npm:@openai/codex@latest npm:@google/gemini-cli@latest \
            starship@latest zoxide@latest; do
  grep -qxF "${spec%@*}" <<< "$MISE_GLOBAL_TOOLS" || MISE_NEW_TOOLS+=("$spec")
done
if [ "${#MISE_NEW_TOOLS[@]}" -gt 0 ]; then
  mise use --global "${MISE_NEW_TOOLS[@]}"
fi
mise install
mise upgrade --global
cd "$SRC_DIR"

# --- Claude Code -------------------------------------------------------------
echo "==> [5/7] Installing/updating Claude Code..."
# Claude Code: official native installer. Its background auto-updater is
# disabled in share/shell/env.sh so updates only happen when you run `dev-update`.
if [ -x "$HOME/.local/bin/claude" ]; then
  "$HOME/.local/bin/claude" update
else
  fetch https://claude.ai/install.sh | bash
fi

# --- Refresh global AGENTS.md if it was imported from a URL -------------------
if [ -f "$HOME/.agents/.source_url" ]; then
  AGENTS_SRC_URL=$(cat "$HOME/.agents/.source_url")
  if [[ "$AGENTS_SRC_URL" == https://* ]]; then
    echo "==> Refreshing global AGENTS.md from $AGENTS_SRC_URL..."
    if fetch "$AGENTS_SRC_URL" -o "$HOME/.agents/AGENTS.md.tmp"; then
      mv "$HOME/.agents/AGENTS.md.tmp" "$HOME/.agents/AGENTS.md"
    else
      rm -f "$HOME/.agents/AGENTS.md.tmp"
      echo "Warning: Could not refresh remote AGENTS.md; keeping existing copy."
    fi
  else
    echo "Warning: ~/.agents/.source_url is not an https:// URL; skipping refresh."
  fi
fi

# --- Shell startup files ------------------------------------------------------
# Each file gets a small marked block at the top that sources the versioned
# files in share/shell, so updating this repo updates the shell setup. Your own
# lines below the block are kept; a symlinked file (dotfiles) is edited in place.
echo "==> [6/7] Configuring zsh & bash startup files..."
SHELL_DIR="$INSTALL_DIR/share/shell"
set_shell_block() { # set_shell_block <file> <block body>
  local file
  file="$(readlink -f "$1")"
  touch "$file"
  {
    printf '# >>> proxmox-dev-vm >>>\n%s\n# <<< proxmox-dev-vm <<<\n' "$2"
    # Drop any previous copy of the block.
    awk '
      $0 == "# >>> proxmox-dev-vm >>>" { skip = 1; next }
      $0 == "# <<< proxmox-dev-vm <<<" { skip = 0; next }
      !skip
    ' "$file"
  } > "$file.tmp"
  cat "$file.tmp" > "$file"
  rm -f "$file.tmp"
}
# ~/.zshenv runs for every zsh, including non-interactive `ssh vm <command>`.
set_shell_block "$HOME/.zshenv" "skip_global_compinit=1
[ -r $SHELL_DIR/env.sh ] && . $SHELL_DIR/env.sh"
set_shell_block "$HOME/.zshrc" "[ -r $SHELL_DIR/zshrc ] && . $SHELL_DIR/zshrc"
set_shell_block "$HOME/.bashrc" "[ -r $SHELL_DIR/env.sh ] && . $SHELL_DIR/env.sh
case \$- in *i*) [ -r $SHELL_DIR/bashrc ] && . $SHELL_DIR/bashrc ;; esac"

# --- Global Git Defaults & hook dispatcher ------------------------------------
echo "==> [7/7] Configuring Git defaults..."
git config --global --get init.defaultBranch >/dev/null || git config --global init.defaultBranch main
git config --global --get pull.rebase >/dev/null || git config --global pull.rebase true

# A global core.hooksPath replaces each repo's .git/hooks, so every hook name
# points at a dispatcher that first runs our extras (.env copy into new
# worktrees) and then the repo's own hook, if any.
GIT_HOOKS_DIR="$HOME/.config/git/hooks"
mkdir -p "$GIT_HOOKS_DIR"
for hook in applypatch-msg pre-applypatch post-applypatch pre-commit \
            pre-merge-commit prepare-commit-msg commit-msg post-commit \
            pre-rebase post-checkout post-merge pre-push post-rewrite \
            pre-auto-gc push-to-checkout sendemail-validate; do
  ln -sfn "$INSTALL_DIR/share/git-hook-dispatch" "$GIT_HOOKS_DIR/$hook"
done
git config --global core.hooksPath "$GIT_HOOKS_DIR"

echo "==> Provisioning complete!"
