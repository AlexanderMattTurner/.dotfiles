#!/bin/bash
# bin/disk-hygiene.bash — scheduled disk cleanup: package-manager store prunes
# plus a reaper for stale AI-agent git worktrees.
#
# Why this exists: on 2026-10-04 the Mac's data volume hit 99% full (6.5GiB
# free of 460GiB) and glovebox launches failed with ENOSPC. Hand cleanup that
# day recovered ~8GiB from `pnpm store prune` (~2GiB), `limactl prune`
# (~2GiB), and stale git worktrees left by AI agent sessions under
# /tmp/claude-worktrees/* and agent-glovebox/.claude/worktrees/* (each
# holding ~0.9GiB of .venv/node_modules). See CLAUDE.md "Disk space" for why
# the owner decided to move this from doctor naming prunes to a scheduled job
# running them.
#
# This NEVER touches a lima instance or runs `limactl delete` — lima VM
# images are live content, not garbage (CLAUDE.md "Disk space"). `glovebox gc
# --schedule install` already prunes glovebox's own state separately; this
# script does not duplicate it.
#
# Usage:
#   bash bin/disk-hygiene.bash [--dry-run]

set -euo pipefail

DRY_RUN=false
for arg in "$@"; do
    case "$arg" in
    --dry-run) DRY_RUN=true ;;
    -h | --help)
        cat <<'EOF'
usage: disk-hygiene.bash [--dry-run]

Prune package-manager stores, reap stale AI-agent worktrees, and warn on low
disk space. Never touches lima/glovebox VMs.
EOF
        exit 0
        ;;
    *)
        printf 'disk-hygiene.bash: unknown argument %q\n' "$arg" >&2
        exit 2
        ;;
    esac
done

# REPO_DIR always resolves to this script's own checkout, for lib sourcing.
# DOTFILES_DIR/GLOVEBOX_DIR are overridable so tests can point the reaper at
# fixture repos instead of this machine's real dotfiles/glovebox checkouts.
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DOTFILES_DIR="${DISK_HYGIENE_DOTFILES_DIR:-$REPO_DIR}"
GLOVEBOX_DIR="${DISK_HYGIENE_GLOVEBOX_DIR:-$DOTFILES_DIR/agent-glovebox}"

# shellcheck source=lib/disk-space.sh disable=SC1091
source "$REPO_DIR/bin/lib/disk-space.sh"

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

log() {
    printf ':: disk-hygiene: %s\n' "$1"
}

# Each prune gets a bounded timeout and a failure here is logged, not fatal —
# one slow or broken tool must not stop the rest of the sweep.
PRUNE_TIMEOUT="${DISK_HYGIENE_PRUNE_TIMEOUT:-300}"

run_prune() {
    local name="$1"
    shift
    if $DRY_RUN; then
        log "would run: $name ($*)"
        return 0
    fi
    log "running $name..."
    local rc=0
    timeout "$PRUNE_TIMEOUT" "$@" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        log "$name: ok"
    else
        log "$name: FAILED (exit $rc) — continuing"
    fi
}

if command_exists uv; then
    run_prune "uv cache prune" uv cache prune
fi
if command_exists pnpm; then
    run_prune "pnpm store prune" pnpm store prune
fi
if command_exists brew; then
    run_prune "brew cleanup" brew cleanup --prune=all
fi
if command_exists pre-commit; then
    run_prune "pre-commit gc" pre-commit gc
fi
if command_exists limactl; then
    # limactl prune reclaims unreferenced cache/template data only — it never
    # deletes an instance, so this does not touch lima VMs. See CLAUDE.md
    # "Disk space": never limactl delete, never prune a running instance away.
    run_prune "limactl prune" limactl prune
fi

# ── Stale AI-agent worktree reaper ──────────────────────────────────────────
#
# AI agent sessions (Claude Code, glovebox) create git worktrees under
# /tmp/claude-worktrees/* and under <repo>/.claude/worktrees/* in every repo
# Claude Code has opened. A session that ends without cleaning up leaves one
# behind forever — each holds a full .venv/node_modules checkout, so they
# silently ate 55GiB by 2026-12-06. A worktree is reaped once it is unlocked,
# holds no gitignored .env file, and neither it nor any changed file in it
# has been touched for a week. One with uncommitted edits, untracked files or
# commits no remote branch holds is first archived to a commit under
# refs/archive/worktrees/ in its repo; a clean, pushed one is just removed.
# Agents abandon edits routinely, so skipping those (as this did before)
# left most stale worktrees in place.
STALE_DAYS="${DISK_HYGIENE_STALE_DAYS:-7}"
STALE_SECS=$((STALE_DAYS * 86400))
NOW="$(date +%s)"

mtime_of() {
    if [[ "$(uname)" == "Darwin" ]]; then
        stat -f %m "$1" 2>/dev/null
    else
        stat -c %Y "$1" 2>/dev/null
    fi
}

# Remove $2 (a worktree path) from the repo at $1 if every safety condition
# holds. Logs the outcome either way.
reap_worktree() {
    local repo="$1" wt="$2" locked="$3"
    local label="$wt"

    if [[ "$locked" == "locked" ]]; then
        log "skip $label: locked"
        return 0
    fi

    if [[ ! -d "$wt" ]]; then
        log "skip $label: directory already gone"
        return 0
    fi

    # A commit leaves the tree clean and the directory's mtime unmoved, so
    # the newest of the worktree's own HEAD, index and reflog counts too.
    # Read before `git status` below, which rewrites the index.
    local mtime age gitdir f m
    mtime="$(mtime_of "$wt")"
    if [[ -z "$mtime" ]]; then
        log "skip $label: cannot stat mtime"
        return 0
    fi
    gitdir="$(sed -n 's/^gitdir: //p' "$wt/.git" 2>/dev/null)"
    for f in HEAD index logs/HEAD; do
        m="$(mtime_of "$gitdir/$f")" || continue
        [[ -n "$m" ]] && ((m > mtime)) && mtime="$m"
    done
    age=$((NOW - mtime))
    if ((age < STALE_SECS)); then
        log "skip $label: modified $((age / 86400))d ago, under ${STALE_DAYS}d"
        return 0
    fi

    local status
    status="$(git -C "$wt" status --porcelain 2>/dev/null)" || {
        log "skip $label: git status failed"
        return 0
    }

    local head
    head="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || {
        log "skip $label: cannot resolve HEAD"
        return 0
    }

    # The directory's own mtime misses an edit in a subdirectory, so a dirty
    # tree is fresh if any changed file is.
    if [[ -n "$status" ]] && changed_since_cutoff "$wt"; then
        log "skip $label: a changed file is under ${STALE_DAYS}d old"
        return 0
    fi

    # A .env-style file is a person's local data, often a secret: never
    # archived into git objects, never deleted. A failed listing keeps the
    # worktree too.
    local envs
    envs="$(git -C "$wt" ls-files --others --ignored --exclude-standard -- ':(glob)**/.env' ':(glob)**/.env.*' ':(glob)**/.envrc')" || {
        log "skip $label: cannot list its ignored files"
        return 0
    }
    if [[ -n "$envs" ]]; then
        log "skip $label: holds a gitignored .env file"
        return 0
    fi

    # Every removal below passes --force, which deletes populated submodule
    # checkouts — and `ignore = all` (dotfiles' agent-glovebox) hides their
    # changes from the status above. The archive does not hold them either.
    if nested_checkout_holds_work "$wt"; then
        log "skip $label: a submodule checkout in it holds unpushed or uncommitted work"
        return 0
    fi

    # Ignored files the repo's own tracked .gitignore calls build output
    # (.venv, node_modules, caches) are regenerable and go with the checkout.
    # Any other ignored file (global excludes, info/exclude, an untracked
    # .gitignore) is a person's data: archived when small, else kept.
    local keep_list kib=0 entry k
    keep_list="$(mktemp)"
    local_ignored "$wt" >"$keep_list" || {
        rm -f "$keep_list"
        log "skip $label: cannot classify its ignored files"
        return 0
    }
    while IFS= read -r entry; do
        k="$(du -sk "$wt/$entry" 2>/dev/null | cut -f1)"
        kib=$((kib + ${k:-999999}))
    done <"$keep_list"
    if ((kib > 1024)); then
        rm -f "$keep_list"
        log "skip $label: holds ${kib}KiB of ignored files that are not build output"
        return 0
    fi

    # Abandoned edits, kept ignored files and commits no remote branch holds
    # are archived as one commit under refs/archive/worktrees/, then the
    # checkout is removed.
    local needs_archive=false
    if [[ -n "$status" || -s "$keep_list" || -z "$(git -C "$repo" branch -r --contains "$head" 2>/dev/null)" ]]; then
        needs_archive=true
    fi

    if $DRY_RUN; then
        rm -f "$keep_list"
        if $needs_archive; then
            log "would archive and remove $label"
        else
            log "would remove $label"
        fi
        return 0
    fi

    if $needs_archive; then
        local ref
        ref="$(archive_worktree "$repo" "$wt" "$head" "$keep_list")" || {
            rm -f "$keep_list"
            log "skip $label: archiving failed (a nested repo, or the ref exists)"
            return 0
        }
        rm -f "$keep_list"
        if git -C "$repo" worktree remove --force "$wt" 2>/dev/null; then
            log "archived to $ref and removed $label (restore: git -C $repo worktree add <dir> $ref)"
        else
            log "skip $label: git worktree remove failed (archived to $ref)"
        fi
        return 0
    fi
    rm -f "$keep_list"

    # --force because git refuses any worktree holding a submodule without
    # it; the status, ignored-file and submodule checks above are the guard.
    if git -C "$repo" worktree remove --force "$wt" 2>/dev/null; then
        log "removed $label"
    else
        log "skip $label: git worktree remove failed"
    fi
}

# local_ignored <wt> — prints, one per line, each ignored path in WT (an
# ignored directory as one entry) that no TRACKED .gitignore names as build
# output. Fails when git cannot list them.
local_ignored() {
    local wt="$1" list src num pat path
    list="$(mktemp)"
    git -C "$wt" ls-files --others --ignored --exclude-standard --directory -z >"$list" || {
        rm -f "$list"
        return 1
    }
    while IFS= read -r -d '' src && IFS= read -r -d '' num && IFS= read -r -d '' pat && IFS= read -r -d '' path; do
        : "$num"
        if [[ "$(basename "$src")" == .gitignore && "$src" != /* ]] &&
            git -C "$wt" ls-files --error-unmatch -- ":(literal)$src" >/dev/null 2>&1; then
            # A tracked rule can still name editor or local-config files.
            case "$pat" in
            .idea* | .vscode* | *.local | *.local.*) ;;
            *) continue ;;
            esac
        fi
        printf '%s\n' "$path"
    done < <(git -C "$wt" check-ignore -v -n -z --stdin <"$list" 2>/dev/null || true)
    rm -f "$list"
}

# nested_checkout_holds_work <wt> — true when a populated submodule in WT
# (at any depth) has uncommitted or untracked files, a stash, a HEAD no remote
# branch contains, or local-branch commits no remote has. A git failure
# counts as work, so the worktree stays.
nested_checkout_holds_work() {
    local wt="$1" sub dir
    while IFS= read -r sub; do
        [[ -n "$sub" ]] || continue
        dir="$wt/$sub"
        [[ -z "$(git -C "$dir" status --porcelain 2>&1)" ]] || return 0
        [[ -z "$(git -C "$dir" stash list 2>&1)" ]] || return 0
        [[ -z "$(git -C "$dir" log --branches --not --remotes -1 --format=%H 2>&1)" ]] || return 0
        [[ -n "$(git -C "$dir" branch -r --contains HEAD 2>/dev/null)" ]] || return 0
    done < <(git -C "$wt" submodule foreach --quiet --recursive 'printf "%s\n" "$displaypath"' 2>/dev/null || echo "<submodule listing failed>")
    return 1
}

# changed_since_cutoff <wt> — true when a modified or untracked file in WT
# was written within STALE_DAYS.
changed_since_cutoff() {
    local wt="$1" entry m
    while IFS= read -r -d '' entry; do
        # A rename or copy carries its source path as one more NUL field.
        case "$entry" in R* | C*) IFS= read -r -d '' _ || true ;; esac
        m="$(mtime_of "$wt/${entry:3}")" || continue
        [[ -n "$m" ]] && ((NOW - m < STALE_SECS)) && return 0
    done < <(git -C "$wt" status --porcelain -z --untracked-files=all 2>/dev/null)
    return 1
}

# add_kept_ignored <idx> <wt> <keep_list> — force-adds each path listed in
# KEEP_LIST to the scratch index IDX.
add_kept_ignored() {
    local idx="$1" wt="$2" entry
    while IFS= read -r entry; do
        GIT_INDEX_FILE="$idx" git -C "$wt" add -f -- ":(literal)$entry" || return 1
    done <"$3"
}

# archive_worktree <repo> <wt> <head> <keep_list> — commits WT's tracked
# edits, untracked files and the ignored paths in KEEP_LIST on top of HEAD
# through a scratch index (the worktree's own index and files stay
# untouched), creates refs/archive/worktrees/<id>-<stamp> at it, and prints
# that ref. <id> is the worktree's admin-dir name, unique within the repo,
# and the ref is only ever created, never moved. Fails when the archive
# would record a nested repository as a bare gitlink, losing its files.
archive_worktree() {
    local repo="$1" wt="$2" head="$3" idx tree added commit ref id
    id="$(basename "$(git -C "$wt" rev-parse --git-dir)")" || return 1
    ref="refs/archive/worktrees/$id-$(date +%Y%m%d%H%M%S)"
    idx="$(mktemp)"
    if GIT_INDEX_FILE="$idx" git -C "$wt" read-tree "$head" &&
        GIT_INDEX_FILE="$idx" git -C "$wt" add -A . &&
        add_kept_ignored "$idx" "$wt" "$4" &&
        tree="$(GIT_INDEX_FILE="$idx" git -C "$wt" write-tree)" &&
        added="$(git -C "$wt" diff-tree -r --diff-filter=A "$head" "$tree")" &&
        ! grep -q '^:000000 160000 ' <<<"$added" &&
        commit="$(git -C "$wt" -c user.name=disk-hygiene -c user.email=disk-hygiene@localhost \
            commit-tree "$tree" -p "$head" -m "disk-hygiene: archive of abandoned worktree $wt")" &&
        git -C "$repo" update-ref "$ref" "$commit" ""; then
        rm -f "$idx"
        printf '%s\n' "$ref"
        return 0
    fi
    rm -f "$idx"
    return 1
} 2>/dev/null

# Parse `git worktree list --porcelain` into path|locked pairs, one per
# worktree (skipping the first, which is the repo's primary checkout).
reap_repo_worktrees() {
    local repo="$1" filter="$2"
    [[ -d "$repo/.git" || -f "$repo/.git" ]] || return 0

    local path="" locked=""
    while IFS= read -r line; do
        case "$line" in
        worktree\ *)
            if [[ -n "$path" && "$path" == *"$filter"* ]]; then
                reap_worktree "$repo" "$path" "$locked"
            fi
            path="${line#worktree }"
            locked=""
            ;;
        locked*) locked="locked" ;;
        esac
    done < <(git -C "$repo" worktree list --porcelain 2>/dev/null)
    if [[ -n "$path" ]] && [[ "$path" == *"$filter"* ]]; then
        reap_worktree "$repo" "$path" "$locked"
    fi
}

# Every repo Claude Code has opened on this machine is a key of `projects` in
# ~/.claude.json, so the sweep covers all of them, not just this repo and
# agent-glovebox. /tmp/claude-worktrees/* belongs to whichever repo each
# worktree was added from, so git-worktree-list is read per owning repo,
# once per repo (several project paths can be worktrees of one repo).
CLAUDE_JSON="${DISK_HYGIENE_CLAUDE_JSON:-$HOME/.claude.json}"
candidate_repos() {
    printf '%s\n' "$DOTFILES_DIR" "$GLOVEBOX_DIR"
    if [[ -f "$CLAUDE_JSON" ]]; then
        if command_exists jq; then
            jq -r '(.projects // {}) | keys[]' "$CLAUDE_JSON" 2>/dev/null || true
        else
            log "jq not on PATH: sweeping only $DOTFILES_DIR and $GLOVEBOX_DIR" >&2
        fi
    fi
}

SEEN_REPOS=""
while IFS= read -r project; do
    [[ -n "$project" && -d "$project" ]] || continue
    # macOS privacy (TCC) hides ~/Downloads, ~/Documents and ~/Desktop from
    # a LaunchAgent's /bin/bash unless it has Full Disk Access; say so
    # rather than silently sweeping less.
    if ! ls "$project" >/dev/null 2>&1; then
        log "skip $project: cannot read it (macOS privacy: give /bin/bash Full Disk Access to sweep it)"
        continue
    fi
    # Most project paths (~, ~/Downloads) are no repo: git fails, and under
    # pipefail + set -e a bare assignment would end the whole script there.
    main="$(git -C "$project" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" || continue
    [[ -n "$main" && -d "$main" ]] || continue
    # bash 3.2 (launchd's /bin/bash) has no associative arrays.
    if printf '%s' "$SEEN_REPOS" | grep -Fxq -- "$main"; then
        continue
    fi
    SEEN_REPOS="$SEEN_REPOS$main"$'\n'
    reap_repo_worktrees "$main" "/tmp/claude-worktrees/"
    reap_repo_worktrees "$main" "/.claude/worktrees/"
    if $DRY_RUN; then
        log "dry run: skipping git worktree prune in $main"
    else
        git -C "$main" worktree prune 2>/dev/null || true
    fi
done < <(candidate_repos)

# ── Low-disk notification ───────────────────────────────────────────────────
DISK_STATE="$(disk_space_health)"
case "$DISK_STATE" in
low:* | critical:*)
    FREE_GIB="${DISK_STATE#*:}"
    log "$DISK_STATE free — notifying"
    if command_exists osascript && ! $DRY_RUN; then
        osascript -e "display notification \"${FREE_GIB}GiB free — run: dotfiles doctor\" with title \"Low disk space\"" 2>/dev/null || true
    fi
    ;;
esac

log "done"
