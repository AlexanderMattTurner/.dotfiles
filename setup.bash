#!/bin/bash
set -euo pipefail

usage() {
    cat <<'EOF'
usage: bash setup.bash [--link-only]

  --link-only   refresh symlinks + run doctor; skip package installation
  -h, --help    show this message

With no flags, runs the full installer (Homebrew, Brewfile, launchd
agents, AI tooling) and finishes with a doctor.bash health summary.
EOF
}

# Validate args strictly — an unrecognized flag must not fall through to a
# full install (brew, sudo, chsh, launchd) the caller didn't ask for.
LINK_ONLY=false
for arg in "$@"; do
    case "$arg" in
    --link-only) LINK_ONLY=true ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        printf 'setup.bash: unknown argument %q\n\n' "$arg" >&2
        usage >&2
        exit 2
        ;;
    esac
done

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

status_msg() {
    echo ":: $1"
}

# Resolve dotfiles directory from this script's location
DOTFILES_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=bin/lib/safe_link.sh disable=SC1091
source "$DOTFILES_DIR/bin/lib/safe_link.sh"
# shellcheck source=bin/lib/symlinks.sh disable=SC1091
source "$DOTFILES_DIR/bin/lib/symlinks.sh"
# shellcheck source=bin/lib/retry.sh disable=SC1091
source "$DOTFILES_DIR/bin/lib/retry.sh"

# ── Symlinks (always run) ────────────────────────────────────────────────────
status_msg "Linking dotfiles..."
# Iterate both shared lists. safe_link handles all clobber/backup semantics —
# including directory targets like ~/.config/nvim. Launchagent plists below
# stay inline because they need bootout/bootstrap calls.
while IFS='|' read -r target source _label; do
    mkdir -p "$(dirname "$target")"
    safe_link "$source" "$target"
done < <(managed_symlinks)

while IFS='|' read -r target source _label; do
    mkdir -p "$(dirname "$target")"
    safe_link "$source" "$target"
done < <(repo_hook_symlinks)

# Prune rename-leftover symlinks (e.g. ~/.local/bin/claude-private pointing at a
# since-renamed wrapper under $DOTFILES_DIR). Without this, stale links linger
# until someone answers doctor.bash's interactive "Refresh symlinks now?"
# prompt — which can't run on the --link-only path.
bash "$DOTFILES_DIR/bin/lib/stale-symlinks.sh" --prune

# Retired artifacts of the Tailscale exit-node stack (egress is the Mullvad
# app now; clearing a Tailscale exit node deletes the default route, see
# CLAUDE.md "VPN"). Both lived only on machines set up before that change,
# and neither is reachable by the generic reconcile above: the SwiftBar link
# was the sole managed entry under ~/.config/swiftbar, so the stale-symlink
# scan no longer visits that directory; and the login agent is a rendered
# file, not a symlink. Runs before the --link-only return because that is
# the documented update path for an existing Mac. No-op once both are gone.
if [ "$(uname)" = "Darwin" ]; then
    RETIRED_SWIFTBAR_LINK="$HOME/.config/swiftbar/vpn.10s.bash"
    if [ -L "$RETIRED_SWIFTBAR_LINK" ] &&
        [[ "$(readlink "$RETIRED_SWIFTBAR_LINK")" == "$DOTFILES_DIR"/* ]]; then
        status_msg "Removing retired SwiftBar vpn plugin link"
        rm -f "$RETIRED_SWIFTBAR_LINK"
    fi
    # -e || -L: older setups symlinked the plist, and once its source is
    # deleted that link dangles, which a plain -f test would miss.
    TS_EXIT_PLIST_DEST="$HOME/Library/LaunchAgents/com.turntrout.tailscale-exit-node.plist"
    if [ -e "$TS_EXIT_PLIST_DEST" ] || [ -L "$TS_EXIT_PLIST_DEST" ]; then
        status_msg "Removing retired tailscale-exit-node launch agent"
        launchctl bootout "gui/$(id -u)" "$TS_EXIT_PLIST_DEST" 2>/dev/null || true
        rm -f "$TS_EXIT_PLIST_DEST"
    fi
    rm -rf "$HOME/Library/Logs/com.turntrout.tailscale-exit-node"
fi

[[ -f "$HOME/.extras.bash" ]] || touch "$HOME/.extras.bash"
[[ -f "$HOME/.extras.fish" ]] || touch "$HOME/.extras.fish"
[[ -f "$HOME/.hushlogin" ]] || touch "$HOME/.hushlogin"
[[ -f "$HOME/.vimextras" ]] || touch "$HOME/.vimextras"

if [ "$LINK_ONLY" = true ]; then
    status_msg "Symlinks refreshed."
    # setup.bash just reconciled every symlink, so doctor must not re-offer its
    # interactive "Refresh symlinks now?" prompt here — that would block the
    # --link-only path on input (and recurse back into setup.bash).
    bash "$DOTFILES_DIR/bin/doctor.bash" --quiet --no-refresh || true
    exit 0
fi

# ── Package installation (skipped with --link-only) ──────────────────────────

# Install Homebrew first -- many subsequent steps depend on it
install_homebrew() {
    # Capture curl's output (and check its exit status) before handing it to
    # bash -c: `bash -c "$(curl ...)"` discards curl's own exit code, so a
    # network failure that yields an empty body would otherwise run `bash -c
    # ""` — which exits 0 — and this function would silently "succeed"
    # without installing anything, defeating the retry wrapper below.
    local install_script
    install_script="$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || return 1
    NONINTERACTIVE=1 /bin/bash -c "$install_script" >/dev/null
}
if ! command_exists brew; then
    status_msg "Installing Homebrew..."
    retry 3 10 install_homebrew ||
        status_msg "WARN: Homebrew install failed after 3 attempts — rerun setup.bash."
fi

# Always (re)load brew shellenv into this script's environment — handles
# the case where brew was already installed but isn't in PATH (e.g., fresh
# bash invocation without ~/.profile sourced). Also ensures ~/.profile has
# the eval line on Linux for future login shells; the line is appended at
# most once.
if [ "$(uname)" = "Darwin" ]; then
    if [ -x /opt/homebrew/bin/brew ]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    fi
else
    if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
        eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
        # shellcheck disable=SC2016 # literal string, expanded at shell startup
        BREW_EVAL_LINE='eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"'
        if ! grep -qxF "$BREW_EVAL_LINE" "$HOME/.profile" 2>/dev/null; then
            echo "$BREW_EVAL_LINE" >>"$HOME/.profile"
        fi
    fi
fi

brew_quiet_install() {
    brew install --quiet "$@"
}

# Install all brew packages from Brewfile. Retry on transient failure —
# GitHub's HTTP/2 frontend occasionally drops `git clone` mid-tap, and a
# second attempt almost always succeeds. doctor.bash at the end of setup
# catches anything that's still missing after 3 tries.
status_msg "Installing from Brewfile..."
retry 3 10 brew bundle --quiet --file="$DOTFILES_DIR/Brewfile" ||
    status_msg "WARN: brew bundle failed after 3 attempts — doctor.bash will report missing packages."

# Bitwarden CLI bootstrap. Bitwarden is the cross-machine source of truth
# for secrets; envchain is the local runtime cache. We use the personal
# API key flow (so WebAuthn-only accounts work) and stash both the API
# credentials and the master password in macOS Keychain so the seeder
# can run unattended at shell startup.
#
# All prompts inside bw-login.bash are skippable (empty input).
if command_exists bw-node && [ -t 0 ]; then
    # `bw status` exits 0 with JSON containing status: "unauthenticated" |
    # "locked" | "unlocked". We grep for the logged-in markers; absence ==
    # not logged in (the safe default that triggers the bootstrap prompt).
    # Captured to a var rather than piped into `grep -q`: under `pipefail`, a
    # grep match can SIGPIPE-kill a still-writing upstream and turn that 141
    # into the pipeline's reported exit status.
    # `|| bw_status_out=""` matters here specifically: this script runs under
    # `set -e`, and unlike the `if ! cmd | grep -q ...` form this replaces, a
    # bare failing assignment is NOT in a `set -e`-exempt condition context —
    # it would abort the whole install (e.g. bw-node exiting 127 when
    # @bitwarden/cli isn't installed yet, which is normal this early in a
    # fresh run).
    bw_status_out="$(bw-node status --raw 2>/dev/null)" || bw_status_out=""
    if [[ ! "$bw_status_out" =~ \"status\":\"(locked|unlocked)\" ]]; then
        status_msg "Bitwarden CLI not logged in."
        read -rp "Run bw login bootstrap now? (y/N) " choice
        case "$choice" in
        y | Y) bash "$DOTFILES_DIR/bin/bw-login.bash" || status_msg "bw bootstrap skipped/failed; rerun bin/bw-login.bash later." ;;
        *) status_msg "Skipping. Rerun later with: bash $DOTFILES_DIR/bin/bw-login.bash" ;;
        esac
    fi
elif ! command_exists bw-node; then
    status_msg "WARN: bw-node not on PATH — Bitwarden bootstrap skipped. Run bin/bw-login.bash after setup completes."
fi

# GitHub CLI — install and authenticate on first login
if ! command_exists gh; then
    retry 3 5 brew_quiet_install gh ||
        status_msg "WARN: 'brew install gh' failed after 3 attempts — doctor.bash will report it missing."
fi
if ! gh auth status &>/dev/null; then
    if bash "$DOTFILES_DIR/bin/gh-auth-from-bw.bash" 2>/dev/null; then
        status_msg "gh authenticated from Bitwarden."
    elif [ -t 0 ]; then
        status_msg "Falling back to interactive gh auth (scopes needed: repo, read:org)."
        gh auth login --git-protocol ssh || status_msg "gh auth skipped — run 'gh auth login' later."
    else
        status_msg "Skipping gh auth (non-interactive, no Bitwarden PAT). Run 'gh auth login' manually."
    fi
fi

# Install fish and configure
"$DOTFILES_DIR"/bin/install_fish.bash

if [ "$(uname)" = "Darwin" ]; then
    status_msg "Configuring macOS packages..."

    # Escape $USER for literal sed replacement (guards against `/` and `&` in
    # unusual usernames). Used for both the sudoers and Tailscale templates.
    ESCAPED_USER="$(printf '%s' "$USER" | sed 's/[\/&]/\\&/g')"

    # Aerospace window manager setup (requires custom tap)
    retry 3 5 brew_quiet_install --cask nikitabobko/tap/aerospace ||
        status_msg "WARN: aerospace cask install failed after 3 attempts — rerun setup.bash to retry."

    # Brew autoupdate: update once a week (604800 seconds) with --sudo.
    # Uses a NOPASSWD sudoers fragment scoped to /opt/homebrew/bin/brew
    # so the background launchd job can run sudo without prompting.
    SUDOERS_TEMPLATE="$DOTFILES_DIR/etc/sudoers.d/brew-autoupdate.template"
    SUDOERS_DEST="/etc/sudoers.d/brew-autoupdate"
    if [ -f "$SUDOERS_TEMPLATE" ]; then
        SUDOERS_RENDERED="$(mktemp)"
        trap 'rm -f "$SUDOERS_RENDERED"' EXIT
        sed "s/__USERNAME__/$ESCAPED_USER/g" "$SUDOERS_TEMPLATE" >"$SUDOERS_RENDERED"
        # Compare content, not just existence (same pattern as the tailscale
        # plists below): an existence-only guard means a later template edit
        # never reaches already-provisioned machines. The fragment is
        # root:wheel 0440, unreadable by a plain user, so the comparison
        # itself needs sudo — a bare `cmp` would fail with "Permission
        # denied" on every run and force a reinstall regardless of drift.
        if [ ! -f "$SUDOERS_DEST" ] || ! sudo cmp -s "$SUDOERS_RENDERED" "$SUDOERS_DEST"; then
            if sudo visudo -cf "$SUDOERS_RENDERED" >/dev/null; then
                sudo install -o root -g wheel -m 0440 "$SUDOERS_RENDERED" "$SUDOERS_DEST"
            else
                status_msg "WARN: rendered sudoers fragment failed validation; skipping install."
            fi
        fi
        rm -f "$SUDOERS_RENDERED"
        trap - EXIT
    fi
    brew tap homebrew/autoupdate 2>/dev/null || true
    brew autoupdate start 604800 --upgrade --cleanup --sudo >/dev/null 2>&1 || true

    # OrbStack: lightweight Docker alternative for macOS
    retry 3 5 brew_quiet_install --cask orbstack ||
        status_msg "WARN: orbstack cask install failed after 3 attempts — rerun setup.bash to retry."

    # Tailscale VPN daemon — `com.$USER.tailscaled` is the sole daemon; boot
    # out homebrew's if present. Two daemons racing on /var/run/tailscaled.socket
    # leaves stale provenance on the socket → CLI hits EPERM on connect.
    TAILSCALE_PLIST_DEST="/Library/LaunchDaemons/com.$USER.tailscaled.plist"
    TAILSCALE_PLIST_RENDERED="$(mktemp)"
    trap 'rm -f "$TAILSCALE_PLIST_RENDERED"' EXIT
    sed "s/__USERNAME__/$ESCAPED_USER/g" "$DOTFILES_DIR/launchagents/com.tailscaled.plist.template" \
        >"$TAILSCALE_PLIST_RENDERED"
    needs_bootstrap=false
    if [ ! -f "$TAILSCALE_PLIST_DEST" ] || ! cmp -s "$TAILSCALE_PLIST_RENDERED" "$TAILSCALE_PLIST_DEST"; then
        sudo install -o root -g wheel -m 0644 "$TAILSCALE_PLIST_RENDERED" "$TAILSCALE_PLIST_DEST"
        needs_bootstrap=true
    fi
    rm -f "$TAILSCALE_PLIST_RENDERED"
    trap - EXIT

    HOMEBREW_TAILSCALED_PLIST="/Library/LaunchDaemons/homebrew.mxcl.tailscale.plist"
    if [ -f "$HOMEBREW_TAILSCALED_PLIST" ]; then
        status_msg "Removing homebrew.mxcl.tailscale (conflicts with com.$USER.tailscaled)"
        if sudo launchctl print system/homebrew.mxcl.tailscale &>/dev/null; then
            sudo launchctl bootout system/homebrew.mxcl.tailscale
        fi
        sudo rm -f "$HOMEBREW_TAILSCALED_PLIST"
        needs_bootstrap=true
    fi

    # App-Store Tailscale leaves /usr/local/bin/tailscale as a root-owned shim
    # pointing at /Applications/Tailscale.app/Contents/MacOS/tailscale. When
    # the app is uninstalled, the shim survives and shadows brew tailscale on
    # any Intel Mac (or any user with /usr/local/bin earlier in PATH).
    TAILSCALE_SHIM="/usr/local/bin/tailscale"
    if [ -e "$TAILSCALE_SHIM" ] && ! "$TAILSCALE_SHIM" version >/dev/null 2>&1; then
        status_msg "Removing broken App-Store tailscale shim at $TAILSCALE_SHIM"
        sudo rm -f "$TAILSCALE_SHIM"
    fi

    if $needs_bootstrap; then
        if sudo launchctl print "system/com.$USER.tailscaled" &>/dev/null; then
            sudo launchctl bootout "system/com.$USER.tailscaled"
        fi
        sudo launchctl bootstrap system "$TAILSCALE_PLIST_DEST"
    fi
    unset needs_bootstrap

    # `brew upgrade tailscale` swaps the CLI binary but leaves the old
    # tailscaled running under launchd. Kickstart the daemon so it respawns
    # on the current binary. Idempotent: no-op when matched.
    # shellcheck source=bin/lib/tailscale-resolve.sh disable=SC1091
    source "$DOTFILES_DIR/bin/lib/tailscale-resolve.sh"
    if ts_bin="$(find_tailscale)"; then
        skew_msg="$(tailscale_version_skew "$ts_bin")" && skew_rc=0 || skew_rc=$?
        if [ "$skew_rc" -ne 0 ]; then
            status_msg "Tailscale CLI/daemon skew ($skew_msg); kickstarting daemon"
            sudo launchctl kickstart -k "system/com.$USER.tailscaled"
        fi
    fi
    unset ts_bin skew_msg skew_rc

    # Mullvad split tunnel: apps in MULLVAD_SPLIT_APPS bypass the VPN (Anki
    # sync fails on Mullvad exit IPs). Idempotent: acts only on a missing app.
    # shellcheck source=bin/lib/mullvad.sh disable=SC1091
    source "$DOTFILES_DIR/bin/lib/mullvad.sh"
    if mullvad_cli="$(find_mullvad)"; then
        for split_app in "${MULLVAD_SPLIT_APPS[@]}"; do
            [ -d "$split_app" ] || continue
            split_state="$(mullvad_split_tunnel "$mullvad_cli" "$split_app")"
            if [ "$split_state" = off ]; then
                "$mullvad_cli" split-tunnel set on >/dev/null || true
                split_state="$(mullvad_split_tunnel "$mullvad_cli" "$split_app")"
            fi
            if [ "$split_state" = not-excluded ]; then
                status_msg "Excluding $split_app from the Mullvad tunnel"
                "$mullvad_cli" split-tunnel app add "$split_app" >/dev/null || true
                split_state="$(mullvad_split_tunnel "$mullvad_cli" "$split_app")"
            fi
            [ "$split_state" = excluded ] ||
                status_msg "WARN: could not exclude $split_app from Mullvad ($split_state)"
        done
    fi
    unset mullvad_cli split_app split_state

    # No Claude or Tailscale login agent is installed here, by design:
    #   - the ccr agent belonged to the retired claude-guard checkout; ccr and
    #     its wrappers are gone, and glovebox supervises its own processes;
    #   - the tailscale-exit-node applier is retired upstream — egress is the
    #     Mullvad app now, its plist template is deleted, and the eviction
    #     block near the top of this script actively removes any leftover.
    # Installing either here would fight that eviction on every run.
    mkdir -p "$HOME/Library/LaunchAgents"

    # Duplicati: the daily offsite backup. Its LaunchAgent is tracked here
    # rather than living only in ~/Library/LaunchAgents so a rebuilt machine
    # starts backing up again without anyone remembering to hand-write the
    # plist. It went unmanaged — and unchecked by doctor — long enough that
    # "are we backing up?" could only be answered by opening the web UI.
    #
    # Guarded on the app being present: KeepAlive would otherwise respawn a
    # missing binary in a tight loop.
    DUPLICATI_PLIST_DEST="$HOME/Library/LaunchAgents/com.duplicati.server.plist"
    if [ -d "/Applications/Duplicati.app" ]; then
        # launchd refuses to start an agent whose StandardOutPath directory
        # is missing. Non-fatal: a locked-down /Users/Shared must not abort
        # the whole installer before it reaches its closing doctor summary.
        mkdir -p "$HOME/Library/LaunchAgents" ||
            status_msg "WARN: could not create ~/Library/LaunchAgents"
        mkdir -p /Users/Shared/Duplicati/log ||
            status_msg "WARN: could not create /Users/Shared/Duplicati/log — Duplicati agent may not start"
        safe_link "$DOTFILES_DIR/launchagents/com.duplicati.server.plist" "$DUPLICATI_PLIST_DEST"
        # Bootstrap only when it isn't already loaded: a bootout/bootstrap
        # cycle here would abort a backup that happens to be mid-flight, and
        # re-running setup.bash must never cost a day of backup coverage.
        if ! launchctl print "gui/$(id -u)/com.duplicati.server" >/dev/null 2>&1; then
            launchctl bootstrap "gui/$(id -u)" "$DUPLICATI_PLIST_DEST" 2>/dev/null || true
        fi
    else
        status_msg "WARN: Duplicati.app missing — no offsite backups (brew install --cask duplicati)"
    fi

    # Disk hygiene: weekly package-manager-store prune + stale AI-agent
    # worktree reap (bin/disk-hygiene.bash). See CLAUDE.md "Disk space" —
    # this machine hit 99% full silently on 2026-10-04, so the owner decided
    # doctor should no longer just name these prunes, it should run them.
    # Rendered like the tailscaled plist (per-user paths), not safe_link'd.
    DISK_HYGIENE_PLIST_DEST="$HOME/Library/LaunchAgents/com.$USER.disk-hygiene.plist"
    DISK_HYGIENE_PLIST_RENDERED="$(mktemp)"
    trap 'rm -f "$DISK_HYGIENE_PLIST_RENDERED"' EXIT
    ESCAPED_HOME="$(printf '%s' "$HOME" | sed 's/[\/&]/\\&/g')"
    ESCAPED_DOTFILES_DIR="$(printf '%s' "$DOTFILES_DIR" | sed 's/[\/&]/\\&/g')"
    sed -e "s/__USERNAME__/$ESCAPED_USER/g" \
        -e "s/__DOTFILES_DIR__/$ESCAPED_DOTFILES_DIR/g" \
        -e "s/__HOME__/$ESCAPED_HOME/g" \
        "$DOTFILES_DIR/launchagents/com.disk-hygiene.plist.template" \
        >"$DISK_HYGIENE_PLIST_RENDERED"
    mkdir -p "$HOME/Library/Logs"
    if [ ! -f "$DISK_HYGIENE_PLIST_DEST" ] || ! cmp -s "$DISK_HYGIENE_PLIST_RENDERED" "$DISK_HYGIENE_PLIST_DEST"; then
        install -m 0644 "$DISK_HYGIENE_PLIST_RENDERED" "$DISK_HYGIENE_PLIST_DEST"
        # launchd keeps the plist it loaded, so a changed one (e.g. a new
        # PATH) only takes effect after a reload. Only on change: an
        # unchanged re-run must not kill a prune that is mid-flight.
        launchctl bootout "gui/$(id -u)/com.$USER.disk-hygiene" 2>/dev/null || true
    fi
    rm -f "$DISK_HYGIENE_PLIST_RENDERED"
    trap - EXIT
    # Bootstrap only when not already loaded, matching the Duplicati pattern:
    # a bootout/bootstrap cycle on every run would risk killing a prune that
    # happens to be mid-flight.
    if ! launchctl print "gui/$(id -u)/com.$USER.disk-hygiene" >/dev/null 2>&1; then
        launchctl bootstrap "gui/$(id -u)" "$DISK_HYGIENE_PLIST_DEST" 2>/dev/null || true
    fi

    # Install wally-cli for keyboard flashing. Non-fatal: doctor reports it
    # as an optional skip, so a flaky download must not abort setup here.
    if ! command_exists wally-cli && command_exists go; then
        go install github.com/zsa/wally-cli@latest >/dev/null ||
            status_msg "WARN: 'go install wally-cli' failed; rerun setup.bash to retry."
    fi

    # SlowQuit: hold-to-quit delay on Cmd-Q. Ships only as a DMG (no cask), so a
    # dedicated pinned+checksummed installer handles the download/mount/copy.
    # Non-fatal: doctor reports a missing /Applications/SlowQuit.app as a skip.
    retry 3 5 bash "$DOTFILES_DIR/bin/install-slowquit.bash" ||
        status_msg "WARN: SlowQuit install failed after 3 attempts — rerun setup.bash or bin/install-slowquit.bash to retry."

    # iTerm2 shell integration. Non-fatal for the same reason.
    if [ ! -f "$HOME/.iterm2_shell_integration.bash" ]; then
        curl -fsSL https://iterm2.com/shell_integration/install_shell_integration_and_utilities.sh | bash >/dev/null ||
            status_msg "WARN: iTerm2 shell integration install failed; rerun setup.bash to retry."
    fi

    # iTerm2 reads/writes preferences from the tracked repo copy via "Load
    # preferences from a custom folder" (takes effect on next iTerm2 launch).
    # No symlink here: iTerm2 saves prefs atomically (write temp + rename),
    # which would replace a symlink with a real file and silently de-track it —
    # hence pointing PrefsCustomFolder at the repo directory itself. The old
    # ~/Library symlink from that scheme is retired below.
    defaults write com.googlecode.iterm2 PrefsCustomFolder -string "$DOTFILES_DIR/apps"
    defaults write com.googlecode.iterm2 LoadPrefsFromCustomFolder -bool true
    if [ -L "$HOME/Library/com.googlecode.iterm2.plist" ]; then
        rm -f "$HOME/Library/com.googlecode.iterm2.plist"
    fi

else # Assume linux
    status_msg "Installing Linux packages..."

    retry 3 10 sudo apt-get update -qq ||
        status_msg "WARN: apt-get update failed after 3 attempts; package installs below may fail."
    # libsecret-tools provides `secret-tool`, the Linux equivalent of macOS
    # `security` used by bin/lib/secret-store.sh for caching bw credentials.
    retry 3 10 sudo apt-get install -y -qq python3-pynvim pipx cron libsecret-tools ||
        status_msg "WARN: apt-get install failed after 3 attempts; rerun setup.bash to retry."
fi

# Install CLI tools via uv (not in Brewfile -- they're Python packages).
# retry+WARN like the other installers so a transient PyPI blip doesn't abort
# setup before doctor.bash runs — doctor reports either tool if still missing.
if ! command_exists trash-put; then
    retry 3 5 uv tool install --quiet trash-cli ||
        status_msg "WARN: 'uv tool install trash-cli' failed after 3 attempts — doctor.bash will report trash-put missing."
fi

if command_exists uv; then
    retry 3 5 uv tool install --quiet pre-commit --with pre-commit-uv ||
        status_msg "WARN: 'uv tool install pre-commit' failed after 3 attempts — doctor.bash will report pre-commit missing."
fi

# Clear trash which is over 30 days old, monthly
if command_exists crontab && command_exists trash-empty; then
    CRON_ENTRY="@monthly $(command -v trash-empty) 30"
    if [ "$(crontab -l 2>/dev/null | grep "trash-empty" || true)" != "$CRON_ENTRY" ]; then
        # `grep -v` exits 1 on empty input; under `set -e`/pipefail that would
        # abort with an EMPTY crontab installed. `|| true` keeps the existing
        # entries (minus any stale trash-empty line) and appends the new one.
        {
            crontab -l 2>/dev/null | grep -v "trash-empty" || true
            echo "$CRON_ENTRY"
        } | crontab -
    fi
fi

status_msg "Setting up tmux..."
# Tmux plugin manager setup (must come after tmux is installed)
TPM_DIR="$HOME/.tmux/plugins/tpm"
if [ ! -d "$TPM_DIR/.git" ]; then
    rm -rf "$TPM_DIR"
    retry 3 5 git clone --quiet https://github.com/tmux-plugins/tpm "$TPM_DIR" >/dev/null ||
        status_msg "WARN: tpm clone failed after 3 attempts — rerun setup.bash."
fi
tmux source ~/.tmux.conf >/dev/null 2>&1 || true
~/.tmux/plugins/tpm/bin/install_plugins >/dev/null ||
    status_msg "WARN: TPM plugin install failed; rerun ~/.tmux/plugins/tpm/bin/install_plugins manually"

strip_pnpm_from_shell_configs() {
    local file
    # $HOME/.bashrc is a symlink to $DOTFILES_DIR/.bashrc (managed_symlinks
    # already relinked it earlier in this run) — editing the repo source below
    # is sufficient. `sed -i` doesn't follow symlinks, so also listing
    # $HOME/.bashrc here would replace the symlink with a standalone real
    # file, silently de-tracking it (doctor.bash would then FAIL it as "not a
    # symlink"). $HOME/.zshrc has no repo source and must be edited directly.
    for file in "$HOME/.zshrc" \
        "$DOTFILES_DIR/apps/fish/config.fish" \
        "$DOTFILES_DIR/.bashrc"; do
        [[ -f "$file" ]] || continue
        if grep -q '^# pnpm$' "$file" 2>/dev/null; then
            if [[ "$(uname)" == "Darwin" ]]; then
                sed -i '' '/^# pnpm$/,/^# pnpm end$/d' "$file"
            else
                sed -i '/^# pnpm$/,/^# pnpm end$/d' "$file"
            fi
        fi
    done
}

write_pnpm_extras() {
    local bash_file="$HOME/.extras.bash"
    local fish_file="$HOME/.extras.fish"

    if ! grep -q '^# pnpm$' "$bash_file" 2>/dev/null; then
        cat >>"$bash_file" <<'BASH_PNPM'

# pnpm
if [ "$(uname)" = "Darwin" ]; then
    export PNPM_HOME="$HOME/Library/pnpm"
else
    export PNPM_HOME="$HOME/.local/share/pnpm"
fi
case ":$PATH:" in
*":$PNPM_HOME:"*) ;;
*) export PATH="$PNPM_HOME:$PATH" ;;
esac
case ":$PATH:" in
*":$PNPM_HOME/bin:"*) ;;
*) export PATH="$PNPM_HOME/bin:$PATH" ;;
esac
# pnpm end
BASH_PNPM
    fi

    if ! grep -q '^# pnpm$' "$fish_file" 2>/dev/null; then
        cat >>"$fish_file" <<'FISH_PNPM'

# pnpm
if test (uname) = Darwin
    set -gx PNPM_HOME "$HOME/Library/pnpm"
else
    set -gx PNPM_HOME "$HOME/.local/share/pnpm"
end
if not string match -q -- "$PNPM_HOME" $PATH
    set -gx PATH "$PNPM_HOME" $PATH
end
if not string match -q -- "$PNPM_HOME/bin" $PATH
    set -gx PATH "$PNPM_HOME/bin" $PATH
end
# pnpm end
FISH_PNPM
    fi
}

if command_exists pnpm; then
    write_pnpm_extras
    strip_pnpm_from_shell_configs
    if [ "$(uname)" = "Darwin" ]; then
        export PNPM_HOME="${PNPM_HOME:-$HOME/Library/pnpm}"
    else
        export PNPM_HOME="${PNPM_HOME:-$HOME/.local/share/pnpm}"
    fi
    mkdir -p "$PNPM_HOME/bin"
    case ":$PATH:" in
    *":$PNPM_HOME/bin:"*) ;;
    *) export PATH="$PNPM_HOME/bin:$PATH" ;;
    esac
    case ":$PATH:" in
    *":$PNPM_HOME:"*) ;;
    *) export PATH="$PNPM_HOME:$PATH" ;;
    esac
    retry 3 5 pnpm install -g prettier ||
        status_msg "WARN: 'pnpm install -g prettier' failed; formatting may be unavailable"
    retry 3 5 pnpm install -g @bitwarden/cli ||
        status_msg "WARN: 'pnpm install -g @bitwarden/cli' failed; rerun to get bw CLI"
fi

# Make sure mise has a Node 22 install available for bin/bw-node, which
# pins Node 22 to avoid the inquirer/readline crash on Node 26+. Doesn't
# change the user's per-project Node default.
if command_exists mise; then
    if ! mise_err="$(mise install node@22 2>&1)"; then
        status_msg "WARN: mise install node@22 failed; bin/bw-node will fall back to PATH's node."
        [[ -n "$mise_err" ]] && printf '%s\n' "$mise_err" >&2
    fi
    unset mise_err
fi

# AI tooling: claude-code, aider, VSCodium + Roo, wut, llm commit-msg hook.
bash "$DOTFILES_DIR/bin/setup_llm.bash"

if [ "$(uname)" != "Darwin" ] && ! command_exists xmllint; then
    retry 3 10 sudo apt-get install -y libxml2-utils ||
        status_msg "WARN: 'apt-get install libxml2-utils' failed after 3 attempts — doctor.bash will report xmllint missing."
fi

# Backup existing neovim data (only on first run — skip if .bak already exists to
# avoid clobbering the original pre-dotfiles snapshot on repeated setup.bash runs).
for directory in ~/.local/{share,state}/nvim ~/.cache/nvim; do
    [[ -d "$directory" && ! -d "${directory}.bak" ]] || continue
    cp -r "$directory" "${directory}.bak" >/dev/null 2>&1 || true
done

status_msg "Setup complete. Running doctor.bash..."
bash "$DOTFILES_DIR/bin/doctor.bash" --no-refresh || true
