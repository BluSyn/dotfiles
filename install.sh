#!/usr/bin/env bash
# NOTE: *SHOULD* be safe to run multiple times
# Assumes dotfiles is cloned locally (e.g. git clone git@github.com:BluSyn/dotfiles.git ~/dotfiles)
# Supported OS: macOS (Homebrew), Arch Linux (pacman), Debian and Ubuntu (apt)

DOTFILES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

SHARED_PKGS=(git openssl wget curl unzip ripgrep fzf fish tmux tmuxp bat htop jq)
BREW_PKGS=(eza fd mtr node starship rustup tree-sitter-cli nvim herdr opencode)
BREW_CASKS=(nikitabobko/tap/aerospace wezterm alacritty)
PACMAN_PKGS=(eza fd gcc nodejs npm starship rustup tree-sitter-cli neovim iputils iproute2 bind traceroute mtr openbsd-netcat whois lsof)
APT_PKGS=(build-essential fd-find xz-utils iputils-ping iproute2 bind9-dnsutils bind9-host traceroute mtr-tiny netcat-openbsd whois lsof)

CONFIGS_ONLY=0
FORCE_FONTS=0
INSTALL_GUI=0

usage() {
  cat << 'EOF'
Usage: install.sh [options]

Options:
  --configs-only   Only update submodules, config symlinks, and herdr plugins
  --force-fonts    Re-download and reinstall the Nerd Font even if already installed
  --gui            Also install macOS GUI casks (AeroSpace, WezTerm, Alacritty)
  -h, --help       Show this help message
EOF
}

mkdir -p "${HOME}/.local/bin"
export PATH="${HOME}/.local/bin:${HOME}/.cargo/bin:${HOME}/.grok/bin:${HOME}/.opencode/bin:${PATH}"

have_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]]
}

find_sudo() {
  local p
  command -v sudo 2> /dev/null && return 0
  for p in /usr/bin/sudo /bin/sudo /usr/local/bin/sudo; do
    if [[ -x $p ]]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

as_root() {
  if have_root; then
    "$@"
  else
    local sudo_bin
    sudo_bin=$(find_sudo) || return 1
    "$sudo_bin" "$@"
  fi
}

is_debian_like() {
  [[ -r /etc/os-release ]] && (
    . /etc/os-release
    [[ ${ID-} == debian || ${ID-} == ubuntu || ${ID_LIKE-} == *debian* || ${ID_LIKE-} == *ubuntu* ]]
  )
}

is_omarchy() {
  [[ -d /usr/share/omarchy || -n ${OMARCHY_PATH-} ]]
}

run_installer() {
  local url=$1 interpreter=$2 tmp status=0
  shift 2
  tmp=$(mktemp) || return 1
  curl --proto '=https' --tlsv1.2 -fsSL "$url" -o "$tmp" \
    && "$interpreter" "$tmp" "$@" \
    || status=$?
  rm -f "$tmp"
  return "$status"
}

install_brew_packages() {
  if ! command -v brew &> /dev/null; then
    local brew_bin
    for brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew; do
      if [[ -x $brew_bin ]]; then
        eval "$("$brew_bin" shellenv)"
        break
      fi
    done
  fi
  if ! command -v brew &> /dev/null; then
    echo "" >&2
    echo "Homebrew not found. Go to https://brew.sh" >&2
    return 1
  fi
  brew install "${SHARED_PKGS[@]}" "${BREW_PKGS[@]}" || return 1
  if [[ $INSTALL_GUI == 1 ]]; then
    brew install --cask "${BREW_CASKS[@]}" || return 1
  fi
}

# herdr and opencode are in Omarchy/Arch repos when available; otherwise fall back to upstream installers.
install_arch_packages() {
  local pkg pkgs=("${SHARED_PKGS[@]}" "${PACMAN_PKGS[@]}")

  as_root pacman -Sy || return 1
  for pkg in herdr opencode; do
    if pacman -Si "$pkg" &> /dev/null; then
      pkgs+=("$pkg")
    fi
  done
  as_root pacman -Syu --needed "${pkgs[@]}"
}

# Debian/Ubuntu apt ships an outdated Neovim (0.7-0.10), while our config requires
# Neovim >= 0.12 (vim.lsp.config, nvim-treesitter main). Install the latest official
# GitHub release tarball and symlink it into bin_dir so it overrides /usr/bin/nvim.
install_neovim_linux() {
  local bin_dir=$1 arch latest_url latest current install_dir tmp status=0
  case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
      echo "Unsupported arch for Neovim release: $(uname -m)" >&2
      return 0
      ;;
  esac

  latest_url=$(curl --proto '=https' --tlsv1.2 -fsSLI -o /dev/null -w '%{url_effective}' \
    https://github.com/neovim/neovim/releases/latest) || return 1
  latest=${latest_url##*/}

  if command -v nvim &> /dev/null; then
    current=$(nvim --version 2> /dev/null | head -n 1 || true)
    if [[ $current == "NVIM ${latest}" ]]; then
      return 0
    fi
  fi

  tmp=$(mktemp -d) || return 1
  if curl --proto '=https' --tlsv1.2 -fsSL \
    "https://github.com/neovim/neovim/releases/download/${latest}/nvim-linux-${arch}.tar.gz" \
    -o "${tmp}/nvim.tar.gz" \
    && tar --no-same-owner -xzf "${tmp}/nvim.tar.gz" -C "$tmp"
  then
    if [[ $bin_dir == /usr/local/bin ]]; then
      install_dir=/opt/nvim
      as_root mkdir -p /opt \
        && as_root rm -rf "$install_dir" \
        && as_root mv "${tmp}/nvim-linux-${arch}" "$install_dir" \
        && as_root ln -sfn "${install_dir}/bin/nvim" "${bin_dir}/nvim" \
        || status=$?
    else
      install_dir="${HOME}/.local/opt/nvim"
      mkdir -p "${HOME}/.local/opt" \
        && rm -rf "$install_dir" \
        && mv "${tmp}/nvim-linux-${arch}" "$install_dir" \
        && ln -sfn "${install_dir}/bin/nvim" "${bin_dir}/nvim" \
        || status=$?
    fi
  else
    status=1
  fi
  rm -rf "$tmp"
  return "$status"
}

# nvim-treesitter (main branch) requires tree-sitter-cli >= 0.26.1, which is missing or
# too old in Debian/Ubuntu apt repos. Install the prebuilt Linux release binary directly.
install_tree_sitter_cli() {
  local bin_dir=$1 arch tmp dst status=0
  case "$(uname -m)" in
    x86_64|amd64)  arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l|armhf)  arch=arm ;;
    *)
      echo "Unsupported arch for tree-sitter-cli: $(uname -m)" >&2
      return 0
      ;;
  esac
  tmp=$(mktemp) || return 1
  if curl --proto '=https' --tlsv1.2 -fsSL \
    "https://github.com/tree-sitter/tree-sitter/releases/latest/download/tree-sitter-linux-${arch}.gz" \
    -o "${tmp}.gz" \
    && gzip -dc "${tmp}.gz" > "$tmp"
  then
    dst="${bin_dir}/tree-sitter"
    if [[ -w $bin_dir ]]; then
      install -m 755 "$tmp" "$dst" || status=$?
    else
      as_root install -m 755 "$tmp" "$dst" || status=$?
    fi
  else
    status=1
  fi
  rm -f "$tmp" "${tmp}.gz"
  return "$status"
}

# Debian/Ubuntu package names differ (batcat, fdfind, xz-utils for Nerd Font), and newer tools
# (neovim, eza, rustup, starship, herdr, tree-sitter-cli) may be missing or too old in apt. Also
# tolerates containers like node:22-trixie running as a non-root user without sudo.
install_apt_packages() {
  if ! command -v apt-get &> /dev/null; then
    echo "" >&2
    echo "apt-get not found." >&2
    return 1
  fi

  local pkg pkgs=("${SHARED_PKGS[@]}" "${APT_PKGS[@]}")
  local bin_dir="${HOME}/.local/bin"

  if have_root || find_sudo &> /dev/null; then
    as_root apt-get update || return 1
    if ! command -v node &> /dev/null || ! command -v npm &> /dev/null; then
      pkgs+=(nodejs npm)
    fi
    for pkg in eza rustup starship herdr; do
      if apt-cache show "$pkg" &> /dev/null; then
        pkgs+=("$pkg")
      fi
    done
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" || return 1
    bin_dir=/usr/local/bin
    as_root mkdir -p "$bin_dir"
  else
    echo ""
    echo "No root access and sudo is not installed. Skipping apt packages."
  fi

  # Debian/Ubuntu ship bat as batcat and fd as fdfind; configs/nvim expect `bat` and `fd`.
  local entry target alias_name
  for entry in batcat:bat fdfind:fd; do
    target=${entry%%:*}
    alias_name=${entry#*:}
    if ! command -v "$alias_name" &> /dev/null && command -v "$target" &> /dev/null; then
      if [[ -w $bin_dir ]]; then
        ln -sfn "$(command -v "$target")" "${bin_dir}/${alias_name}"
      else
        as_root ln -sfn "$(command -v "$target")" "${bin_dir}/${alias_name}"
      fi
    fi
  done

  install_neovim_linux "$bin_dir" || return 1

  if ! command -v tree-sitter &> /dev/null; then
    install_tree_sitter_cli "$bin_dir" || return 1
  fi

  if ! command -v starship &> /dev/null; then
    run_installer https://starship.rs/install.sh sh -y -b "$bin_dir" || return 1
  fi

  if ! command -v rustup &> /dev/null; then
    # --no-modify-path: bashrc already sources ~/.cargo/env, and profile is a symlink into this repo.
    run_installer https://sh.rustup.rs sh -y --no-modify-path --default-toolchain stable || return 1
  fi
}

install_user_clis() {
  # Fallback when herdr was not installed via Homebrew, pacman, or apt.
  if ! command -v herdr &> /dev/null; then
    run_installer https://herdr.dev/install.sh sh || return 1
  fi

  # Grok's installer rewrites bashrc/fish config; those are symlinks into this repo.
  if ! command -v grok &> /dev/null; then
    (export SHELL=/bin/sh; run_installer https://x.ai/cli/install.sh bash) || return 1
  fi
  if [[ -x ${HOME}/.grok/bin/grok ]]; then
    ln -sfn "${HOME}/.grok/bin/grok" "${HOME}/.local/bin/grok"
  fi

  # OpenCode 2 fallback when not installed via Homebrew or pacman.
  if ! command -v opencode &> /dev/null; then
    run_installer https://opencode.ai/v2/install bash --no-modify-path || return 1
  fi
  if [[ -x ${HOME}/.opencode/bin/opencode ]]; then
    ln -sfn "${HOME}/.opencode/bin/opencode" "${HOME}/.local/bin/opencode"
  fi

  # Runs after Grok so Cursor keeps the `agent` command.
  if ! command -v cursor-agent &> /dev/null; then
    run_installer https://cursor.com/install bash || return 1
  fi

  # Antigravity CLI (agy) installs to ~/.local/bin. The bootstrapper then runs
  # `agy install`, which appends a machine-specific PATH line into shell profiles.
  # Those profiles are symlinks into this repo and already include ~/.local/bin.
  if ! command -v agy &> /dev/null; then
    run_installer https://antigravity.google/cli/install.sh bash || return 1
  fi
  strip_antigravity_shell_edits
}

# `agy install` appends this block into any shell profile it finds. Drop it from
# the profiles this repo owns so a re-install does not hardcode $HOME.
strip_antigravity_shell_edits() {
  local f tmp
  for f in \
    "${DOTFILES}/bash/bashrc" \
    "${DOTFILES}/bash/profile" \
    "${DOTFILES}/fish/config.fish"
  do
    [[ -f $f ]] || continue
    grep -q 'Added by Antigravity CLI installer' "$f" || continue
    tmp=$(mktemp) || return 1
    awk '
      /^# Added by Antigravity CLI installer[[:space:]]*$/ { skip = 1; next }
      skip && /PATH/ { skip = 0; next }
      { skip = 0; print }
    ' "$f" > "$tmp" && mv "$tmp" "$f"
  done
}

install_packages() {
  if [[ $OSTYPE == darwin* ]]; then
    install_brew_packages || return 1
  elif [[ $OSTYPE == linux* ]] && command -v pacman &> /dev/null; then
    install_arch_packages || return 1
  elif is_debian_like; then
    install_apt_packages || return 1
  else
    echo "" >&2
    echo "Unsupported OS. Supported: macOS (Homebrew), Arch Linux (pacman), Debian and Ubuntu (apt)." >&2
    return 1
  fi

  install_user_clis
}

# ln has different no-dereference flags on macOS vs Linux.
link() {
  local src="${DOTFILES}/$1" dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [[ $OSTYPE == darwin* ]]; then
    ln -sfh "$src" "$dst"
  elif [[ $OSTYPE == linux* ]]; then
    ln -sfT "$src" "$dst"
  fi
}

backup_and_link() {
  local dst="$2"
  if [[ -e $dst && ! -L $dst ]]; then
    local backup="${dst}.orig"
    if [[ -e $backup || -L $backup ]]; then
      backup="${dst}.orig.$(date +%Y%m%d%H%M%S)"
    fi
    mv "$dst" "$backup"
  fi
  link "$1" "$dst"
}

# agy rewrites settings.json in place, so this is a copy (or a merge into an
# existing file) rather than a symlink. always-proceed is re-applied on each run.
install_antigravity_settings() {
  local dir="${HOME}/.gemini/antigravity-cli"
  local dst="${dir}/settings.json"
  local src="${DOTFILES}/antigravity/settings.json"
  local tmp

  mkdir -p "$dir"
  if [[ ! -e $dst || -L $dst ]]; then
    rm -f "$dst"
    cp "$src" "$dst"
    chmod 600 "$dst"
    return 0
  fi

  if ! command -v jq &> /dev/null; then
    echo "jq not found; left ${dst} unchanged" >&2
    return 0
  fi

  tmp=$(mktemp) || return 1
  if jq --slurpfile defaults "$src" \
    '.toolPermission = $defaults[0].toolPermission | .artifactReviewPolicy = $defaults[0].artifactReviewPolicy' \
    "$dst" > "$tmp"; then
    mv "$tmp" "$dst"
    chmod 600 "$dst"
  else
    rm -f "$tmp"
    echo "antigravity settings.json is not valid JSON; left it unchanged" >&2
    return 1
  fi
}

install_configs() {
  local cfg="${XDG_CONFIG_HOME:-${HOME}/.config}"

  link bash/bashrc            "${HOME}/.bashrc"
  link bash/profile           "${HOME}/.profile"
  link bash/bashTweaks        "${HOME}/.bashTweaks"
  link git                    "${cfg}/git"
  # Omarchy ships tmux and nvim as real directories.
  backup_and_link tmux        "${cfg}/tmux"
  backup_and_link nvim        "${cfg}/nvim"
  link tmuxp                  "${cfg}/tmuxp"
  link wezterm                "${cfg}/wezterm"
  link starship/starship.toml "${cfg}/starship.toml"
  link herdr/config.toml      "${cfg}/herdr/config.toml"
  install_antigravity_settings
  # Link config files only so htop/fish can keep untracked state in their dirs.
  link htop/htoprc            "${cfg}/htop/htoprc"
  link fish/config.fish       "${cfg}/fish/config.fish"

  if [[ $OSTYPE == darwin* ]]; then
    link aerospace "${cfg}/aerospace"
  fi

  if [[ $OSTYPE == linux* ]] && is_omarchy; then
    # Hyprland (Omarchy): share binds/input; keep machine-local monitors/looknfeel/autostart.
    link hypr/hyprland.lua "${cfg}/hypr/hyprland.lua"
    link hypr/bindings.lua "${cfg}/hypr/bindings.lua"
    link hypr/input.lua    "${cfg}/hypr/input.lua"

    # Omarchy terminals: start fish instead of bash and use Omarchy's dynamic theme.
    if [[ -L ${cfg}/alacritty ]]; then
      rm -f "${cfg}/alacritty"
    fi
    link omarchy-terminal/alacritty.toml "${cfg}/alacritty/alacritty.toml"
    link omarchy-terminal/foot.ini       "${cfg}/foot/foot.ini"
    link omarchy-terminal/kitty.conf     "${cfg}/kitty/kitty.conf"
    link omarchy-terminal/ghostty.config "${cfg}/ghostty/config"

    # Asahi/brcmfmac: bounce Wi-Fi once after the desktop starts.
    link omarchy-hooks/asahi-wifi-bounce.sh "${cfg}/omarchy/hooks/post-boot.d/asahi-wifi-bounce.sh"
    chmod 755 "${DOTFILES}/omarchy-hooks/asahi-wifi-bounce.sh"

    # Apple Silicon SPI trackpad quirks (install-quirks.sh copies to /etc/libinput/).
    if [[ -e ${cfg}/libinput && ! -L ${cfg}/libinput ]]; then
      rm -rf "${cfg}/libinput"
    fi
    link libinput "${cfg}/libinput"
    chmod 755 "${DOTFILES}/libinput/install-quirks.sh"
  else
    link alacritty "${cfg}/alacritty"
  fi
}

# pane-nav actions are resolved by the herdr server that owns the session.
# Re-running link replaces the same plugin id.
install_herdr_plugins() {
  if [[ $OSTYPE != darwin* && $OSTYPE != linux* ]]; then
    echo "pane-nav is linux/macos only"
    return 0
  fi
  if ! command -v herdr &> /dev/null; then
    echo "" >&2
    echo "herdr not found" >&2
    return 1
  fi
  herdr plugin link "${DOTFILES}/herdr/plugins/pane-nav" || return 1
  # Apply updated config/plugins immediately if a herdr server is running.
  herdr server reload-config &> /dev/null || true
}

install_rust() {
  if ! command -v rustup &> /dev/null; then
    echo "" >&2
    echo "rustup not found; skipping." >&2
    return 0
  fi
  if ! rustup show active-toolchain &> /dev/null; then
    rustup default stable
  fi
}

# https://github.com/ryanoasis/nerd-fonts/tree/master/patched-fonts/DejaVuSansMono
install_nerd_font() {
  local url="https://github.com/ryanoasis/nerd-fonts/releases/download/v3.1.1/DejaVuSansMono.tar.xz"
  local tmp font_dir

  if [[ $OSTYPE == darwin* ]]; then
    font_dir="${HOME}/Library/Fonts"
  elif [[ $OSTYPE == linux* ]]; then
    font_dir="${HOME}/.local/share/fonts"
  else
    return 0
  fi

  if [[ $FORCE_FONTS != 1 ]] && compgen -G "${font_dir}/DejaVuSansM*.ttf" &> /dev/null; then
    return 0
  fi

  tmp=$(mktemp) || return 1
  if curl -fsSL "$url" -o "$tmp"; then
    mkdir -p "$font_dir"
    if [[ $OSTYPE == darwin* ]]; then
      tar -xvf "$tmp" -C "$font_dir" '*.ttf'
    else
      tar -xvf "$tmp" -C "$font_dir" --wildcards '*.ttf'
      if command -v fc-cache &> /dev/null; then
        fc-cache -f "$font_dir"
      fi
    fi
  fi
  rm -f "$tmp"
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --configs-only) CONFIGS_ONLY=1 ;;
      --force-fonts)  FORCE_FONTS=1 ;;
      --gui)          INSTALL_GUI=1 ;;
      -h|--help)      usage; exit 0 ;;
      *)
        echo "Unknown option: $1" >&2
        usage >&2
        exit 2
        ;;
    esac
    shift
  done

  if [[ $CONFIGS_ONLY != 1 ]]; then
    echo -n "Installing default packages..."
    if ! install_packages; then
      echo "❌"
      echo "Failed to install packages!"
      exit 1
    fi
    echo "✔︎"
  fi

  echo -n "Git Submodules... "
  git -C "$DOTFILES" submodule update --init --recursive
  echo "✔︎"

  echo -n "Installing Configs..."
  install_configs
  echo "✔︎"

  if [[ $CONFIGS_ONLY != 1 ]] || command -v herdr &> /dev/null; then
    echo -n "Linking herdr plugins... "
    if ! install_herdr_plugins; then
      echo "❌"
      echo "Failed to link herdr plugins!"
      exit 1
    fi
    echo "✔︎"
  fi

  if [[ $CONFIGS_ONLY != 1 ]]; then
    echo -n "Installing Rust... "
    install_rust
    echo "✔︎"

    echo -n "Installing Nerd Font... "
    install_nerd_font
    echo "✔︎"
  fi

  echo "Installation Complete ✔︎"
}

main "$@"
