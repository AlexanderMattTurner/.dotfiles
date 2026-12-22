"""bin/disk-hygiene.bash — scheduled prune + stale AI-agent worktree reaper.

Drives the real script against real git repos and worktrees (a stale,
clean, pushed worktree is the only thing it may ever remove), and against
stub prune tools on PATH to prove each tool runs once and a failing one
does not stop the rest. See CLAUDE.md "Disk space" for why this job exists:
on 2026-10-04 the machine filled to 99% full because nothing ran the
prunes doctor only used to name.
"""

import json
import os
import stat
import subprocess
import time
from pathlib import Path

import pytest

DOTFILES = Path(
    subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
)
SCRIPT = DOTFILES / "bin" / "disk-hygiene.bash"

REAL_PATH = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
DAY = 86400


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.com",
             "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.com"},
        check=True,
    )


def _set_mtime(path: Path, age_seconds: float) -> None:
    when = time.time() - age_seconds
    os.utime(path, (when, when))


def _wt_root(tmp_path: Path) -> Path:
    """A worktree directory the script's `/tmp/claude-worktrees/` filter
    matches — the reaper only looks under that substring or
    `/.claude/worktrees/`, so fixture worktrees must live under one."""
    root = tmp_path / "tmp" / "claude-worktrees"
    root.mkdir(parents=True)
    return root


def _gb_wt_root(tmp_path: Path) -> Path:
    """A worktree directory matching the `/.claude/worktrees/` filter."""
    root = tmp_path / "gb" / ".claude" / "worktrees"
    root.mkdir(parents=True)
    return root


def _make_repo(tmp_path: Path) -> tuple[Path, Path]:
    """A bare 'origin' plus a clone with one commit pushed to it."""
    tmp_path.mkdir(parents=True, exist_ok=True)
    origin = tmp_path / "origin.git"
    origin.mkdir()
    _git(origin, "init", "--bare", "-b", "main")

    repo = tmp_path / "dotfiles"
    _git(tmp_path, "clone", str(origin), str(repo))
    (repo / "README.md").write_text("hello\n")
    _git(repo, "add", "README.md")
    _git(repo, "commit", "-m", "init")
    _git(repo, "push", "origin", "main")
    return repo, origin


def _add_worktree(
    repo: Path,
    worktrees_root: Path,
    name: str,
    *,
    age_days: float = 10,
    untracked: bool = False,
    dirty_change: bool = False,
    local_commit: bool = False,
    pushed: bool = True,
    locked: bool = False,
) -> Path:
    wt = worktrees_root / name
    _git(repo, "worktree", "add", "-b", f"branch-{name}", str(wt))

    # A committed-but-unpushed change, so HEAD diverges from any ref already
    # on the remote (status stays clean).
    if local_commit:
        (wt / "README.md").write_text("changed\n")
        _git(wt, "add", "README.md")
        _git(wt, "commit", "-m", "local change")

    # An uncommitted modification to a tracked file (status is dirty).
    if dirty_change:
        (wt / "README.md").write_text("dirty\n")

    if untracked:
        (wt / "scratch.txt").write_text("junk\n")

    if pushed:
        _git(wt, "push", "origin", f"branch-{name}")

    if locked:
        _git(wt, "worktree", "lock", str(wt))

    _backdate(wt, age_days)
    return wt


def _backdate(wt: Path, age_days: float) -> None:
    """Age the directory and the worktree's own HEAD, index and reflog, which
    the reaper reads as its last activity."""
    gitdir = Path(_git(wt, "rev-parse", "--absolute-git-dir").stdout.strip())
    for f in (gitdir / "HEAD", gitdir / "index", gitdir / "logs" / "HEAD"):
        if f.exists():
            _set_mtime(f, age_days * DAY)
    _set_mtime(wt, age_days * DAY)


PRUNE_STUB = """#!/bin/sh
echo "$0 $*" >>"$CALLS_LOG"
exit {exit_code}
"""


def _make_stub(bin_dir: Path, name: str, exit_code: int = 0) -> None:
    stub = bin_dir / name
    stub.write_text(PRUNE_STUB.format(exit_code=exit_code))
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)


def _run(
    tmp_path: Path,
    dotfiles_repo: Path,
    *,
    extra_args: tuple[str, ...] = (),
    stub_dir: Path | None = None,
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess:
    path = f"{stub_dir}:{REAL_PATH}" if stub_dir else REAL_PATH
    env = {
        "PATH": path,
        "HOME": str(tmp_path / "home"),
        "DISK_HYGIENE_DOTFILES_DIR": str(dotfiles_repo),
        "DISK_SPACE_TARGET": str(tmp_path),
        **(extra_env or {}),
    }
    (tmp_path / "home").mkdir(exist_ok=True)
    return subprocess.run(
        ["bash", str(SCRIPT), *extra_args],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
    )


def _worktree_paths(repo: Path) -> list[str]:
    out = _git(repo, "worktree", "list", "--porcelain").stdout
    return [line[len("worktree ") :] for line in out.splitlines() if line.startswith("worktree ")]


# ── reaper: who gets removed, who is kept ───────────────────────────────────


def test_removes_clean_old_pushed_worktree(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    wt_root = _wt_root(tmp_path)
    wt = _add_worktree(repo, wt_root, "clean-old")

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert not wt.exists(), result.stdout
    assert str(wt) not in _worktree_paths(repo)


def _archive_refs(repo: Path) -> list[str]:
    out = _git(repo, "for-each-ref", "--format=%(refname)", "refs/archive/worktrees/").stdout
    return out.split()


@pytest.mark.parametrize(
    ("name", "kwargs", "path", "content"),
    [
        ("untracked", {"untracked": True}, "scratch.txt", "junk\n"),
        ("tracked-change", {"dirty_change": True}, "README.md", "dirty\n"),
        ("unpushed", {"local_commit": True, "pushed": False}, "README.md", "changed\n"),
    ],
)
def test_archives_then_removes_abandoned_work(
    tmp_path: Path, name: str, kwargs: dict[str, bool], path: str, content: str
) -> None:
    """Uncommitted edits, untracked files and unpushed commits used to keep a
    worktree forever; now they land in an archive ref and the checkout goes."""
    repo, _origin = _make_repo(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), name, **kwargs)
    for f in wt.rglob("*"):
        if ".git" not in f.parts:
            _set_mtime(f, 10 * DAY)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert not wt.exists(), result.stdout
    refs = _archive_refs(repo)
    assert len(refs) == 1 and f"/{name}-" in refs[0], refs
    assert _git(repo, "show", f"{refs[0]}:{path}").stdout == content


def test_dry_run_neither_archives_nor_removes(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), "dirty", dirty_change=True)
    _set_mtime(wt / "README.md", 10 * DAY)

    result = _run(tmp_path, repo, extra_args=("--dry-run",))
    assert result.returncode == 0, result.stderr
    assert wt.exists()
    assert _archive_refs(repo) == []
    assert "would archive and remove" in result.stdout


def test_keeps_worktree_whose_changed_file_is_recent(tmp_path: Path) -> None:
    """The directory is old but an edit inside it is fresh: still in use."""
    repo, _origin = _make_repo(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), "fresh-edit", dirty_change=True)
    _set_mtime(wt / "README.md", 1 * DAY)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert wt.exists()
    assert _archive_refs(repo) == []
    assert "a changed file is under" in result.stdout


def test_keeps_worktree_holding_ignored_env_file(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    (repo / ".gitignore").write_text(".env\n")
    _git(repo, "add", ".gitignore")
    _git(repo, "commit", "-m", "ignore env")
    _git(repo, "push", "origin", "main")
    wt = _add_worktree(repo, _wt_root(tmp_path), "has-env")
    (wt / ".env").write_text("SECRET=1\n")
    _set_mtime(wt, 10 * DAY)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert (wt / ".env").read_text() == "SECRET=1\n"
    assert "gitignored .env" in result.stdout


def test_keeps_locked_worktree(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    wt_root = _wt_root(tmp_path)
    wt = _add_worktree(repo, wt_root, "locked", locked=True)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert wt.exists()


def test_keeps_worktree_newer_than_stale_threshold(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    wt_root = _wt_root(tmp_path)
    wt = _add_worktree(repo, wt_root, "fresh", age_days=1)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert wt.exists()


def test_dry_run_removes_nothing(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    wt_root = _wt_root(tmp_path)
    wt = _add_worktree(repo, wt_root, "clean-old")

    result = _run(tmp_path, repo, extra_args=("--dry-run",))
    assert result.returncode == 0, result.stderr
    assert wt.exists()
    assert str(wt) in _worktree_paths(repo)
    assert "would remove" in result.stdout


def test_dotfiles_and_a_listed_repo_are_both_swept(tmp_path: Path) -> None:
    """dotfiles is always swept, and a second repo, such as an agent-glovebox
    clone, is swept through ~/.claude.json's projects list."""
    repo, _origin = _make_repo(tmp_path)
    gb_repo, _gb_origin = _make_repo(tmp_path / "gb-repo")
    wt_root = _wt_root(tmp_path)
    dotfiles_wt = _add_worktree(repo, wt_root, "d-clean-old")
    gb_wt_root = _gb_wt_root(tmp_path)
    gb_wt = _add_worktree(gb_repo, gb_wt_root, "g-clean-old")
    claude_json = tmp_path / "claude.json"
    claude_json.write_text(json.dumps({"projects": {str(gb_repo): {}}}))

    result = _run(
        tmp_path, repo, extra_env={"DISK_HYGIENE_CLAUDE_JSON": str(claude_json)}
    )
    assert result.returncode == 0, result.stderr
    assert not dotfiles_wt.exists()
    assert not gb_wt.exists()


def test_every_repo_in_claude_json_is_swept_once(tmp_path: Path) -> None:
    """System-wide: a repo Claude Code has opened is swept even though it is
    not dotfiles, and two project paths in one repo (its root and a
    subdirectory) sweep it once."""
    repo, _origin = _make_repo(tmp_path)
    other, _other_origin = _make_repo(tmp_path / "other")
    (other / "sub").mkdir()
    # A plain directory, like ~ or ~/Downloads, that jq's sorted keys visit
    # before `other`: git fails on it, and the sweep must go on past it.
    not_a_repo = tmp_path / "a-plain"
    not_a_repo.mkdir()
    wt = _add_worktree(other, _gb_wt_root(tmp_path), "other-clean-old")
    claude_json = tmp_path / "claude.json"
    claude_json.write_text(
        json.dumps(
            {
                "projects": {
                    str(not_a_repo): {},
                    str(other): {},
                    str(other / "sub"): {},
                    str(tmp_path / "deleted"): {},
                }
            }
        )
    )

    env = {"DISK_HYGIENE_CLAUDE_JSON": str(claude_json)}
    # Each repo visit logs one prune line under --dry-run, so this counts
    # visits: `other` and `other/sub` must fold into one.
    dry = _run(tmp_path, repo, extra_args=("--dry-run",), extra_env=env)
    visits = [
        line for line in dry.stdout.splitlines()
        if "skipping git worktree prune in" in line and line.endswith("/other/dotfiles")
    ]
    assert len(visits) == 1, dry.stdout

    result = _run(tmp_path, repo, extra_env=env)
    assert result.returncode == 0, result.stderr
    assert not wt.exists(), result.stdout
    assert "done" in result.stdout


def test_keeps_worktree_with_a_recent_commit(tmp_path: Path) -> None:
    """A commit leaves the tree clean and the directory mtime old; the
    worktree's own reflog still shows the session is live."""
    repo, _origin = _make_repo(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), "just-committed", local_commit=True, pushed=False)
    reflog = Path(_git(wt, "rev-parse", "--absolute-git-dir").stdout.strip()) / "logs" / "HEAD"
    os.utime(reflog, None)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert wt.exists()
    assert _archive_refs(repo) == []
    assert "modified 0d ago" in result.stdout


def _ignore_in_repo(repo: Path, pattern: str) -> None:
    (repo / ".gitignore").write_text(pattern + "\n")
    _git(repo, "add", ".gitignore")
    _git(repo, "commit", "-m", "ignore")
    _git(repo, "push", "origin", "main")


def test_keeps_worktree_holding_nested_env_file(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    _ignore_in_repo(repo, ".env")
    wt = _add_worktree(repo, _wt_root(tmp_path), "nested-env")
    (wt / "sub").mkdir()
    (wt / "sub" / ".env").write_text("SECRET=1\n")
    _backdate(wt, 10)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert (wt / "sub" / ".env").read_text() == "SECRET=1\n"
    assert "gitignored .env" in result.stdout


def test_build_output_goes_without_an_archive(tmp_path: Path) -> None:
    """node_modules, ignored by the repo's own tracked .gitignore, is
    regenerable: a clean pushed worktree holding it is simply removed."""
    repo, _origin = _make_repo(tmp_path)
    _ignore_in_repo(repo, "node_modules/")
    wt = _add_worktree(repo, _wt_root(tmp_path), "has-deps")
    (wt / "node_modules").mkdir()
    (wt / "node_modules" / "x.js").write_bytes(b"x" * 4_000_000)
    _backdate(wt, 10)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert not wt.exists(), result.stdout
    assert _archive_refs(repo) == []


def test_archives_small_locally_ignored_file(tmp_path: Path) -> None:
    """A file ignored only by info/exclude is a person's, not build output:
    it rides in the archive before the checkout goes."""
    repo, _origin = _make_repo(tmp_path)
    exclude = Path(_git(repo, "rev-parse", "--git-common-dir").stdout.strip())
    exclude = (repo / exclude if not exclude.is_absolute() else exclude) / "info" / "exclude"
    exclude.parent.mkdir(exist_ok=True)
    exclude.write_text("notes.txt\nbig.bin\n")
    wt = _add_worktree(repo, _wt_root(tmp_path), "has-notes")
    (wt / "notes.txt").write_text("remember this\n")
    _backdate(wt, 10)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert not wt.exists(), result.stdout
    refs = _archive_refs(repo)
    assert len(refs) == 1, refs
    assert _git(repo, "show", f"{refs[0]}:notes.txt").stdout == "remember this\n"

    big_wt = _add_worktree(repo, _wt_root(tmp_path), "has-big")
    (big_wt / "big.bin").write_bytes(b"x" * 2_000_000)
    _backdate(big_wt, 10)
    result = _run(tmp_path, repo)
    assert big_wt.exists()
    assert "ignored files that are not build output" in result.stdout


def test_keeps_worktree_whose_archive_would_drop_a_nested_repo(tmp_path: Path) -> None:
    """An untracked directory holding its own .git archives as a bare
    gitlink, without its files: the archive is refused and nothing deleted."""
    repo, _origin = _make_repo(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), "nested-repo")
    nested = wt / "vendor"
    nested.mkdir()
    _git(nested, "init", "-b", "main")
    (nested / "work.txt").write_text("only copy\n")
    _git(nested, "add", "work.txt")
    _git(nested, "commit", "-m", "only copy")
    for f in nested.rglob("*"):
        _set_mtime(f, 10 * DAY)
    _set_mtime(nested, 10 * DAY)
    _backdate(wt, 10)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    assert (nested / "work.txt").read_text() == "only copy\n"
    assert _archive_refs(repo) == []
    assert "archiving failed" in result.stdout


def _repo_with_submodule(tmp_path: Path) -> Path:
    repo, _origin = _make_repo(tmp_path)
    _sub_clone, sub_origin = _make_repo(tmp_path / "sub-src")
    _git(repo, "-c", "protocol.file.allow=always", "submodule", "add", str(sub_origin), "sub")
    _git(repo, "commit", "-m", "add submodule")
    _git(repo, "push", "origin", "main")
    return repo


@pytest.mark.parametrize("dirty", [False, True])
def test_submodule_checkout_guards_removal(tmp_path: Path, dirty: bool) -> None:
    """git refuses a worktree holding a submodule without --force; the reaper
    forces only when the populated submodule holds no work of its own."""
    repo = _repo_with_submodule(tmp_path)
    wt = _add_worktree(repo, _wt_root(tmp_path), "with-sub")
    _git(wt, "-c", "protocol.file.allow=always", "submodule", "update", "--init")
    if dirty:
        (wt / "sub" / "wip.txt").write_text("unsaved\n")
        _set_mtime(wt / "sub" / "wip.txt", 10 * DAY)
    _set_mtime(wt / "sub", 10 * DAY)
    _backdate(wt, 10)

    result = _run(tmp_path, repo)
    assert result.returncode == 0, result.stderr
    if dirty:
        assert (wt / "sub" / "wip.txt").read_text() == "unsaved\n"
        assert "a submodule checkout in it holds" in result.stdout
    else:
        assert not wt.exists(), result.stdout


def test_repo_absent_from_claude_json_is_not_swept(tmp_path: Path) -> None:
    repo, _origin = _make_repo(tmp_path)
    other, _other_origin = _make_repo(tmp_path / "other")
    wt = _add_worktree(other, _gb_wt_root(tmp_path), "unlisted")
    claude_json = tmp_path / "claude.json"
    claude_json.write_text(json.dumps({"projects": {}}))

    result = _run(tmp_path, repo, extra_env={"DISK_HYGIENE_CLAUDE_JSON": str(claude_json)})
    assert result.returncode == 0, result.stderr
    assert wt.exists()


# ── prune tool stubs ─────────────────────────────────────────────────────────


@pytest.fixture
def stub_tools(tmp_path: Path) -> tuple[Path, Path]:
    stub_dir = tmp_path / "stubs"
    stub_dir.mkdir()
    calls_log = tmp_path / "calls.log"
    for name, rc in (
        ("uv", 0),
        ("pnpm", 0),
        ("brew", 1),  # one deliberately fails
        ("pre-commit", 0),
        ("limactl", 0),
    ):
        _make_stub(stub_dir, name, exit_code=rc)
    return stub_dir, calls_log


def test_every_prune_tool_runs_once_and_a_failure_does_not_stop_the_rest(
    tmp_path: Path, stub_tools: tuple[Path, Path]
) -> None:
    stub_dir, calls_log = stub_tools
    repo, _origin = _make_repo(tmp_path)

    result = _run(
        tmp_path,
        repo,
        stub_dir=stub_dir,
        extra_env={"CALLS_LOG": str(calls_log)},
    )
    assert result.returncode == 0, result.stderr

    calls = calls_log.read_text().splitlines() if calls_log.exists() else []
    called_names = [Path(line.split()[0]).name for line in calls]
    for tool in ("uv", "pnpm", "brew", "pre-commit", "limactl"):
        assert called_names.count(tool) == 1, f"{tool} called {called_names.count(tool)} times: {calls}"

    # brew "failed" (stub exits 1); the script must still report completion.
    assert "FAILED" in result.stdout
    assert "done" in result.stdout


def test_dry_run_does_not_invoke_prune_tools(
    tmp_path: Path, stub_tools: tuple[Path, Path]
) -> None:
    stub_dir, calls_log = stub_tools
    repo, _origin = _make_repo(tmp_path)

    result = _run(
        tmp_path,
        repo,
        extra_args=("--dry-run",),
        stub_dir=stub_dir,
        extra_env={"CALLS_LOG": str(calls_log)},
    )
    assert result.returncode == 0, result.stderr
    assert not calls_log.exists() or calls_log.read_text() == ""
    assert "would run" in result.stdout
