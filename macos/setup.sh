#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARED_DIR="$SCRIPT_DIR/../shared"

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../shared/lib.sh
source "$SHARED_DIR/lib.sh"

# Which Brewfiles to install, and whether to set up desktop-only config.
#   server: Brewfile.base + Brewfile.server -- shell, git, remote access, colima.
#   dev:    Brewfile.base + Brewfile.dev, plus Ghostty and Finder prefs.
# DOTFILES_PROFILE wins, then the choice saved by a previous run, then a prompt.
# The choice is saved so a re-run (or a later `git pull` + setup) does not ask
# again, nor quietly turn a server into a dev box.
PROFILE_FILE="$HOME/.config/dotfiles/profile"

profile="${DOTFILES_PROFILE:-}"
if [ -z "$profile" ] && [ -f "$PROFILE_FILE" ]; then
    profile="$(cat "$PROFILE_FILE")"
    echo "Using saved profile '$profile' (set DOTFILES_PROFILE to override)."
fi
if [ -z "$profile" ]; then
    if [ -t 0 ]; then
        echo "Which kind of machine is this?"
        echo "  1) dev    -- full dev toolchain and desktop apps"
        echo "  2) server -- stripped down: shell, git, remote access, colima"
        while [ -z "$profile" ]; do
            read -r -p "Choose [1/2]: " choice
            case "$choice" in
                1|dev)    profile=dev ;;
                2|server) profile=server ;;
            esac
        done
    else
        # Nothing to prompt on (CI, piped stdin). Dev is what this script
        # installed before profiles existed.
        echo "No terminal to prompt on; defaulting to the dev profile."
        profile=dev
    fi
fi

case "$profile" in
    dev|server) brewfiles=("$SCRIPT_DIR/Brewfile.base" "$SCRIPT_DIR/Brewfile.$profile") ;;
    *)          echo "Unknown profile '$profile' (expected 'dev' or 'server')." >&2; exit 1 ;;
esac

mkdir -p "$(dirname "$PROFILE_FILE")"
echo "$profile" > "$PROFILE_FILE"

echo "=== macOS Setup ($profile) ==="
echo ""

# Set default shell to zsh
if [ "$SHELL" != "/bin/zsh" ]; then
    echo "[1/11] Setting default shell to zsh..."
    chsh -s /bin/zsh
else
    echo "[1/11] Default shell is already zsh."
fi

# Create Developer directory
echo "[2/11] Creating ~/Developer directory..."
mkdir -p "$HOME/Developer"

# Install Homebrew if not present (also installs Xcode CLT)
if ! command -v brew &>/dev/null; then
    echo "[3/11] Installing Homebrew..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    # Add brew to PATH for Apple Silicon
    if [[ $(uname -m) == "arm64" ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    fi
else
    echo "[3/11] Homebrew already installed, updating..."
    brew update
fi

# Homebrew refuses to load formulae and casks from third-party taps until they
# are explicitly trusted, so on a fresh machine `brew bundle` aborts the moment
# it reaches the first cask from one. Trust exactly the taps this Brewfile
# declares -- nothing broader -- so adding a tap to a Brewfile is the single
# place that decision gets made. `brew trust` is idempotent and does not need
# the tap to be tapped yet.
echo "[4/11] Trusting third-party taps from the Brewfiles..."
while read -r tap; do
    echo "  $tap"
    brew trust --tap "$tap"
done < <(awk -F'"' '/^tap "/ { print $2 }' "${brewfiles[@]}")

# Install packages from the profile's Brewfiles, base first.
echo "[5/11] Installing packages from the Brewfiles..."
for brewfile in "${brewfiles[@]}"; do
    echo "  $(basename "$brewfile")"
    brew bundle --verbose --file="$brewfile"
done

# Node is managed by fnm, not a global brew node, so the Brewfile alone leaves
# a machine with no node at all. `fnm default` is the part that matters: without
# it, the --use-on-cd hook in .zshrc only resolves a version inside projects
# that pin one, and a plain shell has no node. Re-running is a no-op; fnm warns
# and exits 0 if the version is already installed.
echo "[6/11] Installing Node LTS via fnm..."
fnm install --lts
fnm default lts-latest

# Link .zshrc, aliases and git config into place
echo "[7/11] Installing shell and git config..."
install_file "$SHARED_DIR/.zshrc" "$HOME/.zshrc"
install_file "$SHARED_DIR/.aliases" "$HOME/.aliases"

# .zshenv, which zsh reads for every shell rather than only interactive ones.
# Required for the unattended-signing hook below: an agent runner injects
# GIT_SIGNING_UNATTENDED into each command's environment, after .zshrc was read.
install_file "$SHARED_DIR/.zshenv" "$HOME/.zshenv"

echo "  Installing git config..."
migrate_gitconfig
install_file "$SHARED_DIR/.gitconfig" "$HOME/.gitconfig"

# Unattended signing helpers, sourced by .zshrc. Inert until a key exists at
# $GIT_SIGNING_KEY, so linking it on every machine costs nothing.
install_file "$SHARED_DIR/git-signing.sh" "$HOME/.git-signing.sh"

echo "[8/11] Installing oh-my-posh themes..."
install_file "$SHARED_DIR/theme.omp.json" "$HOME/.config/oh-my-posh/theme.omp.json"

# Claude Code statusline.
# Requires jq. To enable, add this to ~/.claude/settings.json:
#   "statusLine": { "type": "command", "command": "bash ~/.claude/statusline-command.sh" }
# No chmod needed: the repo tracks claude-statusline.sh as executable, and the
# installed path is a symlink to it.
install_file "$SHARED_DIR/claude-statusline.sh" "$HOME/.claude/statusline-command.sh"

# Rex terminal: config plus the issue/PR → worktree helper its actions call.
# Reload a running server with `rex config reload`.
install_file "$SCRIPT_DIR/rex/init.lua" "$HOME/.config/rex/init.lua"
install_file "$SCRIPT_DIR/rex/bin/rex-wt" "$HOME/.config/rex/bin/rex-wt"
install_file "$SCRIPT_DIR/rex/branch-rules.json" "$HOME/.config/rex/branch-rules.json"

# Steps 9 and 10 are for a Mac someone sits at. A server has no Ghostty, and
# nobody browsing it in Finder.
if [ "$profile" = "server" ]; then
    echo "[9/11] Skipping Ghostty config (server profile)."
    echo "[10/11] Skipping macOS preferences (server profile)."
else
    echo "[9/11] Installing Ghostty config..."
    install_file "$SCRIPT_DIR/ghostty.config" "$HOME/Library/Application Support/com.mitchellh.ghostty/config"

    # Set macOS defaults
    echo "[10/11] Setting macOS preferences..."

    # Show filename extensions in Finder
    defaults write NSGlobalDomain AppleShowAllExtensions -bool true

    # Show path bar in Finder
    defaults write com.apple.finder ShowPathbar -bool true

    # Show status bar in Finder
    defaults write com.apple.finder ShowStatusBar -bool true

    # Set new Finder windows to open to Desktop
    defaults write com.apple.finder NewWindowTarget -string "PfDe"
    defaults write com.apple.finder NewWindowTargetPath -string "file://${HOME}/Desktop/"

    # Show icons for external drives, internal drives, servers, and removable media on Desktop
    defaults write com.apple.finder ShowExternalHardDrivesOnDesktop -bool true
    defaults write com.apple.finder ShowHardDrivesOnDesktop -bool true
    defaults write com.apple.finder ShowMountedServersOnDesktop -bool true
    defaults write com.apple.finder ShowRemovableMediaOnDesktop -bool true

    # Disable natural scroll direction
    defaults write NSGlobalDomain com.apple.swipescrolldirection -bool false

    # Show full POSIX path in Finder title bar
    defaults write com.apple.finder _FXShowPosixPathInTitle -bool true

    # Disable warning when changing a file extension
    defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false

    # Use list view as default in all Finder windows
    defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"

    # Show ~/Library folder (hidden by default).
    # `xattr -d` exits 1 when the attribute is absent, which is the normal case on
    # modern macOS — without the guard that aborts the whole script under `set -e`.
    chflags nohidden ~/Library
    xattr -d com.apple.FinderInfo ~/Library 2>/dev/null || true

    # Expand General and Open With panes in Get Info window
    defaults write com.apple.finder FXInfoPanesExpanded -dict \
            General -bool true \
            OpenWith -bool true \

    # Restart Finder to apply changes
    killall Finder 2>/dev/null || true
fi

echo ""
echo "=== Setup complete! ==="

# Step 11: Reload the shell config
echo "[11/11] Loading the new shell configuration..."
reload_shell
