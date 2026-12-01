#!/usr/bin/env bash
# Regression checks for parent conflict-resolution edits across Claude Code, Codex, and Antigravity.
set -eu
ROOT=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" python3 -I -B - "$ROOT" "$T" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
home, temp, claude_data, codex_data, agy_data, profiles = (
    scratch / name for name in ("home", "temp", "claude-data", "codex-data", "agy-data", "profiles")
)
for directory in (home, temp, claude_data, codex_data, agy_data, profiles):
    directory.mkdir(parents=True)

env = {
    "PATH": os.environ["PATH"],
    "HOME": str(home),
    "TMPDIR": str(temp),
    "CLAUDE_PLUGIN_DATA": str(claude_data),
    "PLUGIN_DATA": str(codex_data),
    "ODD_FLOW_HOME": str(profiles),
    "ODD_FLOW_STATE_DIR": str(scratch),
}
if os.name == "nt":
    env["SystemRoot"] = os.environ["SystemRoot"]

(profiles / "profiles.json").write_text('{"default":"A","profiles":{"A":{}}}', encoding="utf-8")
profile_script = root / "skills/odd-flow/scripts/profile.py"
for env_key in ("CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "ANTIGRAVITY_CONVERSATION_ID"):
    subprocess.run(
        [sys.executable, "-I", str(profile_script), "session-mode", "full-delegation"],
        env={**env, env_key: "parent"},
        check=True,
        capture_output=True,
    )

git_env = {
    **env,
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}


def git(repo, *args, check=True):
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=git_env,
        check=check,
        capture_output=True,
        text=True,
    )


def init_repo(path):
    path.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(path)], env=git_env, check=True)


def setup_conflict_pair(repo, *, rebase=False):
    init_repo(repo)
    (repo / "sub").mkdir()
    (repo / ".claude").mkdir()
    (repo / ".codex").mkdir()
    (repo / "conflict.txt").write_text("base\n", encoding="utf-8")
    (repo / "clean.txt").write_text("clean\n", encoding="utf-8")
    (repo / "sub/other.txt").write_text("other\n", encoding="utf-8")
    (repo / ".claude/settings.json").write_text('{"base":true}\n', encoding="utf-8")
    (repo / ".codex/hooks.json").write_text('{"base":true}\n', encoding="utf-8")
    git(repo, "add", ".")
    git(repo, "commit", "-q", "-m", "base")
    git(repo, "checkout", "-q", "-b", "side")
    (repo / "conflict.txt").write_text("side\n", encoding="utf-8")
    (repo / ".claude/settings.json").write_text('{"side":true}\n', encoding="utf-8")
    (repo / ".codex/hooks.json").write_text('{"side":true}\n', encoding="utf-8")
    git(repo, "commit", "-q", "-am", "side")
    git(repo, "checkout", "-q", "main")
    (repo / "conflict.txt").write_text("ours\n", encoding="utf-8")
    (repo / ".claude/settings.json").write_text('{"ours":true}\n', encoding="utf-8")
    (repo / ".codex/hooks.json").write_text('{"ours":true}\n', encoding="utf-8")
    git(repo, "commit", "-q", "-am", "ours")
    if rebase:
        git(repo, "checkout", "-q", "side")
        res = git(repo, "rebase", "main", check=False)
    else:
        res = git(repo, "merge", "side", check=False)
    assert res.returncode != 0, f"expected conflict in {repo}"


# 1. Merge conflict repo (also hosts nested repo with same relative name)
merge_repo = scratch / "merge_repo"
setup_conflict_pair(merge_repo, rebase=False)
nested_repo = merge_repo / "nested"
init_repo(nested_repo)
(nested_repo / "conflict.txt").write_text("nested\n", encoding="utf-8")
git(nested_repo, "add", "conflict.txt")
git(nested_repo, "commit", "-q", "-m", "nested")

# 2. Rebase conflict repo
rebase_repo = scratch / "rebase_repo"
setup_conflict_pair(rebase_repo, rebase=True)

# 3. Linked worktree merge conflict
wt_main = scratch / "wt_main"
wt_linked = scratch / "wt_linked"
setup_conflict_pair(wt_main, rebase=False)
git(wt_main, "merge", "--abort")
git(wt_main, "worktree", "add", "-q", str(wt_linked), "side")
res = git(wt_linked, "merge", "main", check=False)
assert res.returncode != 0, "expected merge conflict in linked worktree"

# 4. Clean repo with conflict markers but no operation in progress
markers_repo = scratch / "markers_repo"
init_repo(markers_repo)
(markers_repo / "README.md").write_text("# readme\n", encoding="utf-8")
(markers_repo / "src").mkdir()
(markers_repo / "src/app.py").write_text("x = 1\n", encoding="utf-8")
(markers_repo / "odd/tasks").mkdir(parents=True)
(markers_repo / "conflict.txt").write_text(
    "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> side\n", encoding="utf-8"
)
git(markers_repo, "add", "README.md", "src/app.py", "conflict.txt")
git(markers_repo, "commit", "-q", "-m", "markers")

# 4b. Conflicting git stash pop (unmerged file with no MERGE_HEAD or rebase dir)
stash_repo = scratch / "stash_repo"
init_repo(stash_repo)
(stash_repo / "conflict.txt").write_text("base\n", encoding="utf-8")
git(stash_repo, "add", "conflict.txt")
git(stash_repo, "commit", "-q", "-m", "base")
(stash_repo / "conflict.txt").write_text("stashed\n", encoding="utf-8")
git(stash_repo, "stash", "push", "-q")
(stash_repo / "conflict.txt").write_text("committed\n", encoding="utf-8")
git(stash_repo, "commit", "-q", "-am", "committed")
res = git(stash_repo, "stash", "pop", "-q", check=False)
assert res.returncode != 0, "expected conflict on git stash pop"
assert "conflict.txt" in git(stash_repo, "diff", "--name-only", "--diff-filter=U").stdout.splitlines()
assert not (stash_repo / ".git/MERGE_HEAD").exists()
assert not (stash_repo / ".git/rebase-merge").exists()
assert not (stash_repo / ".git/rebase-apply").exists()

# 4c. Cherry-pick conflict (CHERRY_PICK_HEAD)
cherry_repo = scratch / "cherry_repo"
setup_conflict_pair(cherry_repo, rebase=False)
git(cherry_repo, "merge", "--abort")
res = git(cherry_repo, "cherry-pick", "side", check=False)
assert res.returncode != 0, "expected cherry-pick conflict"
assert (cherry_repo / ".git/CHERRY_PICK_HEAD").is_file()

# 4d. Revert conflict (REVERT_HEAD)
revert_repo = scratch / "revert_repo"
init_repo(revert_repo)
(revert_repo / "conflict.txt").write_text("base\n", encoding="utf-8")
git(revert_repo, "add", "conflict.txt")
git(revert_repo, "commit", "-q", "-m", "base")
(revert_repo / "conflict.txt").write_text("second\n", encoding="utf-8")
git(revert_repo, "commit", "-q", "-am", "second")
(revert_repo / "conflict.txt").write_text("third\n", encoding="utf-8")
git(revert_repo, "commit", "-q", "-am", "third")
res = git(revert_repo, "revert", "--no-edit", "HEAD~1", check=False)
assert res.returncode != 0, "expected revert conflict"
assert (revert_repo / ".git/REVERT_HEAD").is_file()

# 4e. Rebase --apply conflict (rebase-apply dir)
rebase_apply_repo = scratch / "rebase_apply_repo"
setup_conflict_pair(rebase_apply_repo, rebase=False)
git(rebase_apply_repo, "merge", "--abort")
git(rebase_apply_repo, "checkout", "-q", "side")
res = git(rebase_apply_repo, "rebase", "--apply", "main", check=False)
assert res.returncode != 0, "expected rebase --apply conflict"
assert (rebase_apply_repo / ".git/rebase-apply").is_dir()

# 5. Symlink fixtures
probe = scratch / "symlink-probe"
try:
    os.symlink(scratch / "symlink-target", probe)
except OSError as error:
    if os.name != "nt" or getattr(error, "winerror", None) != 1314:
        raise
    symlink_skip = "symlinks require elevated privilege on Windows (WinError 1314)"
else:
    probe.unlink()
    symlink_skip = None

if not symlink_skip:
    outside_dir = scratch / "outside_dir"
    outside_dir.mkdir()
    (outside_dir / "link_conflict.txt").symlink_to(merge_repo / "conflict.txt")
    (outside_dir / "dirlink").symlink_to(merge_repo / "sub", target_is_directory=True)

# 6. Failing and slow git shims
import shutil

real_git = shutil.which("git")
assert real_git, "git not found on PATH"

fail_bin = scratch / "fail_bin"
fail_bin.mkdir()
(fail_bin / "git").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
(fail_bin / "git").chmod(0o755)

slow_bin = scratch / "slow_bin"
slow_bin.mkdir()
(slow_bin / "git").write_text(
    f'#!/bin/sh\ncase " $* " in\n  *" --absolute-git-dir "*|*" diff "*) sleep 2.5 ;;\nesac\nexec "{real_git}" "$@"\n',
    encoding="utf-8",
)
(slow_bin / "git").chmod(0o755)

slow_diff_bin = scratch / "slow_diff_bin"
slow_diff_bin.mkdir()
(slow_diff_bin / "git").write_text(
    f'#!/bin/sh\ncase " $* " in\n  *" diff "*) sleep 2.5 ;;\nesac\nexec "{real_git}" "$@"\n',
    encoding="utf-8",
)
(slow_diff_bin / "git").chmod(0o755)

failed = 0
DELEGATE = "Full delegation sends workspace changes to a bounded writer."


def run_hook(payload, *, runtime=None, cwd=scratch, extra_env=None):
    args = [sys.executable, "-I", str(root / "scripts/pre-tool-use.py")]
    if runtime:
        args.extend(["--runtime", runtime])
    merged = dict(env)
    if runtime == "antigravity":
        merged["PLUGIN_DATA"] = str(agy_data)
    if extra_env:
        merged.update(extra_env)
    return subprocess.run(
        args,
        cwd=cwd,
        env=merged,
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        timeout=12,
    )


def check_claude(label, tool, target, cwd, expected, extra_env=None):
    global failed
    field = "notebook_path" if tool == "NotebookEdit" else "file_path"
    actual = run_hook(
        {
            "tool_name": tool,
            "tool_input": {field: target},
            "session_id": "parent",
            "cwd": str(cwd),
            "agent_id": "",
        },
        extra_env=extra_env,
    )
    try:
        assert actual.returncode == 0 and not actual.stderr
        if expected is None:
            assert not actual.stdout
        else:
            output = json.loads(actual.stdout)["hookSpecificOutput"]
            assert output["hookEventName"] == "PreToolUse"
            assert output["permissionDecision"] == expected
            expected_reason = f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}"
            assert output["permissionDecisionReason"] == expected_reason, (
                f"{output['permissionDecisionReason']!r} != {expected_reason!r}"
            )
    except (AssertionError, ValueError, KeyError) as exc:
        failed += 1
        print(f"FAIL {label}: expected {expected or 'silence'}, got {actual!r} ({exc})")
    else:
        print(f"PASS {label}")


def check_codex(label, body, cwd, denied_target=None):
    global failed
    actual = run_hook(
        {
            "hook_event_name": "PreToolUse",
            "tool_name": "apply_patch",
            "tool_input": {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"},
            "session_id": "parent",
            "cwd": str(cwd),
        },
        runtime="codex",
    )
    try:
        assert actual.returncode == 0 and not actual.stderr
        if denied_target is None:
            assert not actual.stdout
        else:
            output = json.loads(actual.stdout)["hookSpecificOutput"]
            assert output["hookEventName"] == "PreToolUse"
            assert output["permissionDecision"] == "deny"
            expected_reason = f"odd-flow: Parent edit denied for {denied_target!r}. {DELEGATE}"
            assert output["permissionDecisionReason"] == expected_reason, (
                f"{output['permissionDecisionReason']!r} != {expected_reason!r}"
            )
    except (AssertionError, ValueError, KeyError) as exc:
        failed += 1
        print(f"FAIL {label}: expected {'deny' if denied_target else 'silence'}, got {actual!r} ({exc})")
    else:
        print(f"PASS {label}")


def check_antigravity(label, target, cwd, denied=False):
    global failed
    actual = run_hook(
        {
            "hookEventName": "PreToolUse",
            "toolCall": {"id": "call-1", "name": "write_file", "args": {"Path": target}},
            "conversationId": "parent",
            "cwd": str(cwd),
            "workspacePaths": [str(cwd)],
        },
        runtime="antigravity",
    )
    try:
        assert actual.returncode == 0 and not actual.stderr
        output = json.loads(actual.stdout)
        if not denied:
            assert output == {"decision": "allow"}
        else:
            expected_reason = f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}"
            assert output == {"decision": "deny", "reason": expected_reason}, output
    except (AssertionError, ValueError, KeyError) as exc:
        failed += 1
        print(f"FAIL {label}: expected {'deny' if denied else 'allow'}, got {actual!r} ({exc})")
    else:
        print(f"PASS {label}")


# Claude Code allowed cases (Edit, Write, NotebookEdit)
for tool in ("Edit", "Write"):
    check_claude(f"claude {tool}: unmerged file during merge", tool, "conflict.txt", merge_repo, None)
    check_claude(f"claude {tool}: unmerged file during rebase", tool, "conflict.txt", rebase_repo, None)
    check_claude(f"claude {tool}: unmerged file during linked worktree merge", tool, "conflict.txt", wt_linked, None)
check_claude("claude NotebookEdit: unmerged file during merge", "NotebookEdit", "conflict.txt", merge_repo, None)
check_claude("claude Edit: unmerged file during cherry-pick", "Edit", "conflict.txt", cherry_repo, None)
check_claude("claude Edit: unmerged file during revert", "Edit", "conflict.txt", revert_repo, None)
check_claude("claude Edit: unmerged file during rebase --apply", "Edit", "conflict.txt", rebase_apply_repo, None)

# Claude Code denied cases (Edit and Write)
for tool in ("Edit", "Write"):
    check_claude(f"claude {tool}: clean file during rebase", tool, "clean.txt", rebase_repo, "deny")
    check_claude(f"claude {tool}: conflict markers with no operation", tool, "conflict.txt", markers_repo, "deny")
    check_claude(f"claude {tool}: non-unmerged file during merge", tool, "clean.txt", merge_repo, "deny")
    check_claude(
        f"claude {tool}: nested repo same relative name",
        tool,
        "nested/conflict.txt",
        merge_repo,
        "deny",
    )
    if symlink_skip:
        print(f"SKIP claude {tool}: symlink outside repo: {symlink_skip}")
        print(f"SKIP claude {tool}: .. through symlinked dir: {symlink_skip}")
    else:
        check_claude(
            f"claude {tool}: symlink outside repo to unmerged file",
            tool,
            str(scratch / "outside_dir/link_conflict.txt"),
            merge_repo,
            "deny",
        )
        check_claude(
            f"claude {tool}: .. path through symlinked directory",
            tool,
            "../outside_dir/dirlink/../conflict.txt",
            merge_repo,
            "deny",
        )

check_claude("claude Edit: conflicting git stash pop", "Edit", "conflict.txt", stash_repo, "deny")
check_claude(
    "claude Edit: GIT_DIR pointing at merging repo with clean worktree denied",
    "Edit",
    "conflict.txt",
    markers_repo,
    "deny",
    extra_env={"GIT_DIR": str(merge_repo / ".git"), "GIT_WORK_TREE": str(markers_repo)},
)

# Agent hook and settings files stay denied even when unmerged
for cfg in (".claude/settings.json", ".codex/hooks.json"):
    check_claude(f"claude Edit: unmerged {cfg} during merge denied", "Edit", cfg, merge_repo, "deny")
    check_claude(f"claude Edit: unmerged {cfg} during rebase denied", "Edit", cfg, rebase_repo, "deny")
check_codex(
    "codex apply_patch: unmerged .claude/settings.json during merge denied",
    '*** Update File: .claude/settings.json\n@@\n-{"ours":true}\n+{"resolved":true}',
    merge_repo,
    denied_target=".claude/settings.json",
)
check_antigravity(
    "antigravity write_file: unmerged .codex/hooks.json during merge denied",
    ".codex/hooks.json",
    merge_repo,
    denied=True,
)

# Git failing cases (shim exits non-zero, shim sleeps past 2s timeout)
for tool in ("Edit", "Write"):
    check_claude(
        f"claude {tool}: git exits non-zero",
        tool,
        "conflict.txt",
        merge_repo,
        "deny",
        extra_env={"PATH": f"{fail_bin}:{env['PATH']}"},
    )
check_claude(
    "claude Edit: git times out",
    "Edit",
    "conflict.txt",
    merge_repo,
    "deny",
    extra_env={"PATH": f"{slow_bin}:{env['PATH']}"},
)
check_claude(
    "claude Edit: git diff times out",
    "Edit",
    "conflict.txt",
    merge_repo,
    "deny",
    extra_env={"PATH": f"{slow_diff_bin}:{env['PATH']}"},
)

# Codex apply_patch allowed and denied
check_codex(
    "codex apply_patch: unmerged file during merge",
    "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
    merge_repo,
)
check_codex(
    "codex apply_patch: clean file during merge",
    "*** Update File: clean.txt\n@@\n-clean\n+edited",
    merge_repo,
    denied_target="clean.txt",
)
check_codex(
    "codex apply_patch: move unmerged to clean denied",
    "*** Update File: conflict.txt\n*** Move to: clean.txt\n@@\n-ours\n+resolved",
    merge_repo,
    denied_target="clean.txt",
)
check_codex(
    "codex apply_patch: move clean to unmerged denied",
    "*** Update File: clean.txt\n*** Move to: conflict.txt\n@@\n-clean\n+resolved",
    merge_repo,
    denied_target="clean.txt",
)
check_codex(
    "codex apply_patch: delete unmerged file allowed",
    "*** Delete File: conflict.txt",
    merge_repo,
)

# Antigravity write_file allowed and denied
check_antigravity("antigravity write_file: unmerged file during merge", "conflict.txt", merge_repo, denied=False)
check_antigravity("antigravity write_file: clean file during merge", "clean.txt", merge_repo, denied=True)

# Everyday edits stay denied (for base vs candidate table)
check_claude("everyday: README.md denied", "Edit", "README.md", markers_repo, "deny")
check_claude("everyday: src/app.py denied", "Edit", "src/app.py", markers_repo, "deny")
check_claude("everyday: src/new.py denied", "Write", "src/new.py", markers_repo, "deny")
check_claude("everyday: odd/tasks/x.md allowed", "Write", "odd/tasks/x.md", markers_repo, None)

sys.exit(bool(failed))
PY
