#!/usr/bin/env bash
# Bootstrap dotfiles on a remote Linux box: an agent container or a persistent devbox.
# Installs tools to ~/bin (no sudo needed), then clones + stows dotfiles. Where sudo and
# systemd user services exist (a devbox), it also installs system packages and a Rex server.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/zzho325/dotfiles/main/setup/linux.sh | bash
set -euo pipefail

log() { echo "[dotfiles] $(date '+%H:%M:%S') $*"; }

# latest_asset prints the download URL of a GitHub repo's latest release asset matching a regex.
latest_asset() {
  curl -fsSL "https://api.github.com/repos/$1/releases/latest" \
    | grep -oE '"browser_download_url": *"[^"]+"' | cut -d'"' -f4 | grep -E "$2" | head -1
}

LOCAL_BIN="$HOME/bin"
DOTFILES="$HOME/dotfiles"
ARCH=$(uname -m)

mkdir -p "$LOCAL_BIN"
export PATH="$LOCAL_BIN:$PATH"

# ── 1. Install tools to userspace ────────────────────────────────────────────

if ! command -v stow &>/dev/null; then
  log "Installing stow..."
  STOW_VERSION="2.4.1"
  curl -fsSL "https://ftp.gnu.org/gnu/stow/stow-${STOW_VERSION}.tar.gz" -o /tmp/stow.tar.gz
  tar xzf /tmp/stow.tar.gz -C /tmp
  cd /tmp/stow-${STOW_VERSION}
  ./configure --prefix="$HOME/.local" 2>/dev/null && make install 2>/dev/null
  ln -sf "$HOME/.local/bin/stow" "$LOCAL_BIN/stow"
  cd - >/dev/null
  rm -rf /tmp/stow*
fi

if ! command -v starship &>/dev/null; then
  log "Installing starship..."
  curl -fsSL https://starship.rs/install.sh | sh -s -- -y -b "$LOCAL_BIN" >/dev/null 2>&1
fi

if ! command -v delta &>/dev/null; then
  log "Installing delta..."
  DELTA_VERSION="0.18.2"
  if [ "$ARCH" = "aarch64" ]; then
    DELTA_ARCH="aarch64-unknown-linux-gnu"
  else
    DELTA_ARCH="x86_64-unknown-linux-gnu"
  fi
  curl -fsSL "https://github.com/dandavison/delta/releases/download/${DELTA_VERSION}/delta-${DELTA_VERSION}-${DELTA_ARCH}.tar.gz" \
    | tar xz -C /tmp
  mv "/tmp/delta-${DELTA_VERSION}-${DELTA_ARCH}/delta" "$LOCAL_BIN/delta"
  rm -rf "/tmp/delta-${DELTA_VERSION}-${DELTA_ARCH}"
fi

if ! command -v fzf &>/dev/null; then
  log "Installing fzf..."
  FZF_VERSION="0.60.3"
  if [ "$ARCH" = "aarch64" ]; then
    FZF_ARCH="linux_arm64"
  else
    FZF_ARCH="linux_amd64"
  fi
  curl -fsSL "https://github.com/junegunn/fzf/releases/download/v${FZF_VERSION}/fzf-${FZF_VERSION}-${FZF_ARCH}.tar.gz" \
    | tar xz -C "$LOCAL_BIN"
fi

if ! command -v nvim &>/dev/null; then
  log "Installing neovim..."
  if [ "$ARCH" = "aarch64" ]; then
    NVIM_URL="https://github.com/neovim/neovim/releases/download/stable/nvim-linux-arm64.tar.gz"
  else
    NVIM_URL="https://github.com/neovim/neovim/releases/download/stable/nvim-linux-x86_64.tar.gz"
  fi
  # Kept whole so nvim finds its runtime next to the binary, with no VIMRUNTIME needed.
  rm -rf "$HOME/.local/share/nvim-dist" && mkdir -p "$HOME/.local/share/nvim-dist"
  curl -fsSL "$NVIM_URL" | tar xz -C "$HOME/.local/share/nvim-dist" --strip-components=1
  ln -sf "$HOME/.local/share/nvim-dist/bin/nvim" "$LOCAL_BIN/nvim"
fi

if ! command -v direnv &>/dev/null; then
  log "Installing direnv..."
  DIRENV_ARCH=$( [ "$ARCH" = "aarch64" ] && echo "arm64" || echo "amd64" )
  curl -fsSL "https://github.com/direnv/direnv/releases/latest/download/direnv.linux-${DIRENV_ARCH}" -o "$LOCAL_BIN/direnv"
  chmod +x "$LOCAL_BIN/direnv"
fi

MUSL_ARCH=$( [ "$ARCH" = "aarch64" ] && echo "aarch64" || echo "x86_64" )

if ! command -v jj &>/dev/null; then
  log "Installing jj..."
  curl -fsSL "$(latest_asset jj-vcs/jj "jj-v[^/]*-${MUSL_ARCH}-unknown-linux-musl\.tar\.gz$")" \
    | tar xz -C "$LOCAL_BIN" ./jj
fi

if ! command -v bat &>/dev/null; then
  log "Installing bat..."
  curl -fsSL "$(latest_asset sharkdp/bat "bat-v[^/]*-${MUSL_ARCH}-unknown-linux-musl\.tar\.gz$")" \
    | tar xz -C /tmp
  mv /tmp/bat-v*-"${MUSL_ARCH}"-unknown-linux-musl/bat "$LOCAL_BIN/bat"
  rm -rf /tmp/bat-v*
fi

if ! command -v eza &>/dev/null; then
  log "Installing eza..."
  curl -fsSL "$(latest_asset eza-community/eza "eza_${MUSL_ARCH}-unknown-linux-musl\.tar\.gz$")" \
    | tar xz -C "$LOCAL_BIN"
fi

if ! command -v lazygit &>/dev/null; then
  log "Installing lazygit..."
  LAZYGIT_ARCH=$( [ "$ARCH" = "aarch64" ] && echo "arm64" || echo "x86_64" )
  curl -fsSL "$(latest_asset jesseduffield/lazygit "_[Ll]inux_${LAZYGIT_ARCH}\.tar\.gz$")" \
    | tar xz -C "$LOCAL_BIN" lazygit
fi

# System packages, where sudo works without a password (a devbox; agent containers have none)
if sudo -n true 2>/dev/null && command -v dnf &>/dev/null; then
  log "Installing system packages..."
  sudo dnf install -y -q perl nodejs wget tree >/dev/null
fi

# Claude Code and Codex from npm. A ~/.local global prefix keeps installs and their self-updaters
# sudo-free; Codex's bare release binary lacks the package files its CLI needs.
if command -v npm &>/dev/null; then
  npm config set prefix "$HOME/.local"
  for pkg in claude:@anthropic-ai/claude-code codex:@openai/codex; do
    if [ ! -x "$HOME/.local/bin/${pkg%%:*}" ]; then
      log "Installing ${pkg%%:*}..."
      npm install -g --silent "${pkg#*:}@latest"
    fi
  done
fi

# Rex server, where systemd user services exist (a devbox), so sessions outlive ssh
if command -v loginctl &>/dev/null && [ -d /run/systemd/system ]; then
  if ! command -v rex &>/dev/null; then
    log "Installing Rex..."
    curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh -s -- --tarball >/dev/null 2>&1
  fi
  loginctl enable-linger "$USER" 2>/dev/null || sudo -n loginctl enable-linger "$USER" || true
  rex server install >/dev/null 2>&1 || log "rex server install failed; run it by hand"
fi

log "Tools installed to $LOCAL_BIN"

# ── 2. Clone dotfiles ────────────────────────────────────────────────────────
if [ -d "$DOTFILES/.git" ]; then
  log "Dotfiles already cloned, pulling latest..."
  git -C "$DOTFILES" pull --ff-only 2>/dev/null || true
else
  log "Cloning dotfiles..."
  git clone --depth=1 https://github.com/zzho325/dotfiles.git "$DOTFILES"
fi

# ── 3. Stow configs ──────────────────────────────────────────────────────────
log "Stowing configs..."

rm -f "$HOME/.zshrc" "$HOME/.gitconfig"

# The SKILL.md copies hardlinked below would block a re-stow, and --adopt would pull a stale copy
# back over an updated skill, so remove each dotfiles skill's copy first; they are recreated after.
for src in "$DOTFILES"/agents/.agents/skills*/*/SKILL.md; do
  dst="$HOME/.agents/${src#"$DOTFILES"/agents/.agents/}"
  [ -f "$dst" ] && [ ! -L "$dst" ] && [ "$(realpath "$dst")" != "$(realpath "$src")" ] && rm "$dst"
done
stow --adopt --no-folding -d "$DOTFILES" -t "$HOME" \
  zsh tmux starship git nvim jj claude codex agents

# Restore any files that --adopt may have overwritten in the repo
git -C "$DOTFILES" checkout -- . 2>/dev/null || true

# Codex needs real files, so replace the stowed SKILL.md symlinks with hardlinks.
for f in "$HOME/.agents/skills"/*/SKILL.md; do
  [ -L "$f" ] || continue
  src=$(readlink -f "$f")
  rm "$f"
  ln "$src" "$f"
done
ln -sfn "$HOME/.agents/agents" "$HOME/.claude/agents"
ln -sfn "$HOME/.agents/skills" "$HOME/.claude/skills"
if [ -d "$HOME/.agents/skills_local" ]; then
  for skill in "$HOME/.agents/skills_local"/*/; do
    ln -sfn "$skill" "$HOME/.agents/skills/$(basename "$skill")"
  done
fi

# ── 4. Machine-local shell config ───────────────────────────────────────────
cat > "$HOME/.zsh_local" << 'LOCALEOF'
[ -n "$TMUX" ] && export TERM=screen-256color
LOCALEOF

# Every shell needs these tools before .zshrc runs (it hooks direnv and starship), so PATH goes in
# .zshenv_local, not .zsh_local. Go from the devbox image lives in /usr/local/go.
if ! grep -q '$HOME/bin' "$HOME/.zshenv_local" 2>/dev/null; then
  echo 'export PATH="$HOME/bin:$HOME/.local/bin:$PATH"' >> "$HOME/.zshenv_local"
fi
if [ -d /usr/local/go ] && ! grep -q /usr/local/go "$HOME/.zshenv_local" 2>/dev/null; then
  echo 'export PATH="/usr/local/go/bin:$HOME/go/bin:$PATH"' >> "$HOME/.zshenv_local"
fi

log "Done! Dotfiles bootstrapped. Run 'exec zsh' or reconnect to pick up changes."
