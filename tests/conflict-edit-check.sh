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

raw_scratch = Path(sys.argv[2])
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

# 1b. Non-git workspace folder hosting a merging repo (tests workspacePaths != toplevel)
ws_outer = scratch / "ws_outer"
nested_ws_repo = ws_outer / "nested_merge"
setup_conflict_pair(nested_ws_repo, rebase=False)

# 1c. Multi-subdir unmerged repo (for memoization / shared-deadline / space-path tests)
multi_repo = scratch / "multi_repo"
init_repo(multi_repo)
for rel in ("a.txt", "d1/b.txt", "d2/c.txt", "d2/deep/space file.txt"):
    target = multi_repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text("base\n", encoding="utf-8")
git(multi_repo, "add", ".")
git(multi_repo, "commit", "-q", "-m", "base")
git(multi_repo, "checkout", "-q", "-b", "side")
for rel in ("a.txt", "d1/b.txt", "d2/c.txt", "d2/deep/space file.txt"):
    (multi_repo / rel).write_text("side\n", encoding="utf-8")
git(multi_repo, "commit", "-q", "-am", "side")
git(multi_repo, "checkout", "-q", "main")
for rel in ("a.txt", "d1/b.txt", "d2/c.txt", "d2/deep/space file.txt"):
    (multi_repo / rel).write_text("ours\n", encoding="utf-8")
git(multi_repo, "commit", "-q", "-am", "ours")
res = git(multi_repo, "merge", "side", check=False)
assert res.returncode != 0, "expected conflict in multi_repo"

# 1d. Secondary merge repo and fsmonitor-configured repo
merge_repo_2 = scratch / "merge_repo_2"
setup_conflict_pair(merge_repo_2, rebase=False)
fsmon_repo = scratch / "fsmon_repo"
setup_conflict_pair(fsmon_repo, rebase=False)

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
    (merge_repo / "sub/link_conflict.txt").symlink_to(merge_repo / "conflict.txt")
    alias_merge_repo = scratch / "alias_merge_repo"
    alias_merge_repo.symlink_to(merge_repo, target_is_directory=True)

# 6. Failing, slow, and diagnostic git shims (POSIX-only; skipped on Windows)
import shutil

real_git = shutil.which("git")
assert real_git, "git not found on PATH"

shim_skip = "POSIX #!/bin/sh git shims do not run natively on Windows" if os.name == "nt" else None
if not shim_skip:
    def make_shim(name, script_body):
        shim_dir = scratch / name
        shim_dir.mkdir()
        shim = shim_dir / "git"
        shim.write_text(script_body, encoding="utf-8")
        shim.chmod(0o755)
        return shim_dir

    fail_bin = make_shim("fail_bin", "#!/bin/sh\nexit 1\n")
    fail_ls_files_bin = make_shim(
        "fail_ls_files_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*|*" ls-files "*) exit 1 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    bad_ls_files_bin = make_shim(
        "bad_ls_files_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" ls-files "*) printf "malformed\\0"; exit 0 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    no_diff_bin = make_shim(
        "no_diff_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*) exit 99 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    slow_bin = make_shim(
        "slow_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" --absolute-git-dir "*|*" diff "*|*" ls-files "*) exec sleep 3.5 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    slow_diff_bin = make_shim(
        "slow_diff_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*|*" ls-files "*) exec sleep 3.5 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    deadline_bin = make_shim(
        "deadline_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" --absolute-git-dir "*|*" diff "*|*" ls-files "*) sleep 1.1 ;;\nesac\nexec "{real_git}" "$@"\n',
    )
    count_log = scratch / "git_calls.log"
    count_bin = make_shim(
        "count_bin",
        f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{count_log}"\nexec "{real_git}" "$@"\n',
    )
    fsmon_marker = scratch / "fsmon_ran.txt"
    fsmon_hook = scratch / "fsmon_hook.sh"
    fsmon_hook.write_text(f'#!/bin/sh\nprintf "ran\\n" >> "{fsmon_marker}"\n', encoding="utf-8")
    fsmon_hook.chmod(0o755)
    git(fsmon_repo, "config", "core.fsmonitor", str(fsmon_hook))

failed = 0
DELEGATE = "Full delegation sends workspace changes to a bounded writer."
UNAVAILABLE_SUFFIX = " (conflict check unavailable)"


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


def check_claude(label, tool, target, cwd, expected, extra_env=None, suffix=""):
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
            expected_reason = f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}{suffix}"
            assert output["permissionDecisionReason"] == expected_reason, (
                f"{output['permissionDecisionReason']!r} != {expected_reason!r}"
            )
    except (AssertionError, ValueError, KeyError) as exc:
        failed += 1
        print(f"FAIL {label}: expected {expected or 'silence'}, got {actual!r} ({exc})")
    else:
        print(f"PASS {label}")


def check_codex(label, body, cwd, denied_target=None, extra_env=None, suffix="", expected_reason=None):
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
        extra_env=extra_env,
    )
    try:
        assert actual.returncode == 0 and not actual.stderr
        if denied_target is None and expected_reason is None:
            assert not actual.stdout
        else:
            output = json.loads(actual.stdout)["hookSpecificOutput"]
            assert output["hookEventName"] == "PreToolUse"
            assert output["permissionDecision"] == "deny"
            reason = expected_reason or f"odd-flow: Parent edit denied for {denied_target!r}. {DELEGATE}{suffix}"
            assert output["permissionDecisionReason"] == reason, (
                f"{output['permissionDecisionReason']!r} != {reason!r}"
            )
    except (AssertionError, ValueError, KeyError) as exc:
        failed += 1
        print(f"FAIL {label}: expected {'deny' if (denied_target or expected_reason) else 'silence'}, got {actual!r} ({exc})")
    else:
        print(f"PASS {label}")


def check_antigravity(
    label, target, cwd, denied=False, extra_env=None, suffix="", workspace_paths=None, omit_cwd=False
):
    global failed
    payload = {
        "hookEventName": "PreToolUse",
        "toolCall": {"id": "call-1", "name": "write_file", "args": {"Path": target}},
        "conversationId": "parent",
        "workspacePaths": [str(p) for p in (workspace_paths if workspace_paths is not None else [cwd])],
    }
    if not omit_cwd:
        payload["cwd"] = str(cwd)
    actual = run_hook(payload, runtime="antigravity", extra_env=extra_env)
    try:
        assert actual.returncode == 0 and not actual.stderr
        output = json.loads(actual.stdout)
        if not denied:
            assert output == {"decision": "allow"}
        else:
            expected_reason = f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}{suffix}"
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
check_claude("claude Edit: unmerged spaced path in subdir", "Edit", "d2/deep/space file.txt", multi_repo, None)

# Root-alias allowed cases (symlinked repo root and OS /var -> /private/var alias when present)
if symlink_skip:
    for label in (
        "claude Edit: unmerged file via root alias",
        "claude Edit: absolute unmerged file via root alias",
        "codex apply_patch: unmerged file via root alias",
        "antigravity write_file: unmerged file via root alias",
    ):
        print(f"SKIP {label}: {symlink_skip}")
else:
    check_claude("claude Edit: unmerged file via root alias", "Edit", "conflict.txt", alias_merge_repo, None)
    check_claude(
        "claude Edit: absolute unmerged file via root alias",
        "Edit",
        str(alias_merge_repo / "conflict.txt"),
        alias_merge_repo,
        None,
    )
    check_codex(
        "codex apply_patch: unmerged file via root alias",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        alias_merge_repo,
    )
    check_antigravity(
        "antigravity write_file: unmerged file via root alias",
        "conflict.txt",
        alias_merge_repo,
        denied=False,
    )

if raw_scratch != scratch:
    raw_merge_repo = raw_scratch / "merge_repo"
    check_claude("claude Edit: unmerged file via OS root alias", "Edit", "conflict.txt", raw_merge_repo, None)
    check_codex(
        "codex apply_patch: unmerged file via OS root alias",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        raw_merge_repo,
    )
    check_antigravity(
        "antigravity write_file: unmerged file via OS root alias",
        "conflict.txt",
        raw_merge_repo,
        denied=False,
    )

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
        print(f"SKIP claude {tool}: symlink inside repo: {symlink_skip}")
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
            f"claude {tool}: symlink inside repo to unmerged file",
            tool,
            "sub/link_conflict.txt",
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
check_claude("claude Edit: non-git workspace folder denied without suffix", "Edit", "plain.txt", ws_outer, "deny")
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
check_antigravity(
    "antigravity write_file: nested repo unmerged file via workspacePaths allowed",
    "nested_merge/conflict.txt",
    ws_outer,
    denied=False,
    workspace_paths=[ws_outer],
)
check_antigravity(
    "antigravity write_file: nested repo unmerged file via workspacePaths (no cwd) allowed",
    "nested_merge/conflict.txt",
    ws_outer,
    denied=False,
    workspace_paths=[ws_outer],
    omit_cwd=True,
)
for cfg in (".claude/settings.json", ".codex/hooks.json"):
    check_antigravity(
        f"antigravity write_file: nested repo {cfg} via workspacePaths denied",
        f"nested_merge/{cfg}",
        ws_outer,
        denied=True,
        workspace_paths=[ws_outer],
    )
    check_antigravity(
        f"antigravity write_file: nested repo {cfg} via workspacePaths (no cwd) denied",
        f"nested_merge/{cfg}",
        ws_outer,
        denied=True,
        workspace_paths=[ws_outer],
        omit_cwd=True,
    )

# Codex apply_patch allowed and denied (including nested repo, symlink, .. cases)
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
check_codex(
    "codex apply_patch: nested repo same relative name denied",
    "*** Update File: nested/conflict.txt\n@@\n-nested\n+resolved",
    merge_repo,
    denied_target="nested/conflict.txt",
)
if symlink_skip:
    print(f"SKIP codex apply_patch: symlink outside repo: {symlink_skip}")
    print(f"SKIP codex apply_patch: symlink inside repo: {symlink_skip}")
    print(f"SKIP codex apply_patch: .. through symlinked dir: {symlink_skip}")
else:
    ext_link = str(scratch / "outside_dir/link_conflict.txt")
    check_codex(
        "codex apply_patch: symlink outside repo to unmerged file denied",
        f"*** Update File: {ext_link}\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target=ext_link,
    )
    check_codex(
        "codex apply_patch: symlink inside repo to unmerged file denied",
        "*** Update File: sub/link_conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="sub/link_conflict.txt",
    )
    dotdot_target = "../outside_dir/dirlink/../conflict.txt"
    check_codex(
        "codex apply_patch: .. path through symlinked directory denied",
        f"*** Update File: {dotdot_target}\n@@\n-ours\n+resolved",
        merge_repo,
        expected_reason=(
            f"odd-flow: Parent edit to {dotdot_target!r} outside the workspace requires confirmation. "
            "The parent writes it only after the user named the file and confirmed the exact diff."
        ),
    )

# Antigravity write_file allowed and denied (including nested repo, symlink, .. cases)
check_antigravity("antigravity write_file: unmerged file during merge", "conflict.txt", merge_repo, denied=False)
check_antigravity("antigravity write_file: clean file during merge", "clean.txt", merge_repo, denied=True)
check_antigravity(
    "antigravity write_file: nested repo same relative name denied",
    "nested/conflict.txt",
    merge_repo,
    denied=True,
)
if symlink_skip:
    print(f"SKIP antigravity write_file: symlink outside repo: {symlink_skip}")
    print(f"SKIP antigravity write_file: symlink inside repo: {symlink_skip}")
    print(f"SKIP antigravity write_file: .. through symlinked dir: {symlink_skip}")
else:
    check_antigravity(
        "antigravity write_file: symlink outside repo to unmerged file denied",
        str(scratch / "outside_dir/link_conflict.txt"),
        merge_repo,
        denied=True,
    )
    check_antigravity(
        "antigravity write_file: symlink inside repo to unmerged file denied",
        "sub/link_conflict.txt",
        merge_repo,
        denied=True,
    )
    check_antigravity(
        "antigravity write_file: .. path through symlinked directory denied",
        "../outside_dir/dirlink/../conflict.txt",
        merge_repo,
        denied=True,
    )

# POSIX-only git shim cases (skipped on Windows)
shim_cases = (
    "claude Edit: git exits non-zero",
    "claude Write: git exits non-zero",
    "codex apply_patch: git exits non-zero",
    "antigravity write_file: git exits non-zero",
    "claude Edit: git ls-files exits non-zero",
    "claude Write: git ls-files exits non-zero",
    "codex apply_patch: git ls-files exits non-zero",
    "antigravity write_file: git ls-files exits non-zero",
    "claude Edit: git ls-files unexpected output",
    "claude Edit: git times out",
    "codex apply_patch: git times out",
    "antigravity write_file: git times out",
    "claude Edit: git ls-files times out",
    "codex apply_patch: git ls-files times out",
    "antigravity write_file: git ls-files times out",
    "claude Edit: index-only lookup avoids git diff",
    "codex apply_patch: index-only lookup avoids git diff",
    "antigravity write_file: index-only lookup avoids git diff",
    "claude Edit: core.fsmonitor=false blocks fsmonitor command",
    "codex apply_patch: core.fsmonitor=false blocks fsmonitor command",
    "antigravity write_file: core.fsmonitor=false blocks fsmonitor command",
    "claude Edit: GIT_CONFIG_PARAMETERS core.fsmonitor blocked",
    "codex apply_patch: multi-file patch memoizes git lookups",
    "codex apply_patch: multi-repo patch enforces shared deadline",
)
if shim_skip:
    for label in shim_cases:
        print(f"SKIP {label}: {shim_skip}")
else:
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
            f"claude {tool}: git ls-files exits non-zero",
            tool,
            "conflict.txt",
            merge_repo,
            "deny",
            extra_env={"PATH": f"{fail_ls_files_bin}:{env['PATH']}"},
            suffix=UNAVAILABLE_SUFFIX,
        )
    check_codex(
        "codex apply_patch: git exits non-zero",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": f"{fail_bin}:{env['PATH']}"},
    )
    check_antigravity(
        "antigravity write_file: git exits non-zero",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": f"{fail_bin}:{env['PATH']}"},
    )
    check_codex(
        "codex apply_patch: git ls-files exits non-zero",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": f"{fail_ls_files_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_antigravity(
        "antigravity write_file: git ls-files exits non-zero",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": f"{fail_ls_files_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_claude(
        "claude Edit: git ls-files unexpected output",
        "Edit",
        "conflict.txt",
        merge_repo,
        "deny",
        extra_env={"PATH": f"{bad_ls_files_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_claude(
        "claude Edit: git times out",
        "Edit",
        "conflict.txt",
        merge_repo,
        "deny",
        extra_env={"PATH": f"{slow_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_codex(
        "codex apply_patch: git times out",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": f"{slow_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_antigravity(
        "antigravity write_file: git times out",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": f"{slow_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_claude(
        "claude Edit: git ls-files times out",
        "Edit",
        "conflict.txt",
        merge_repo,
        "deny",
        extra_env={"PATH": f"{slow_diff_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_codex(
        "codex apply_patch: git ls-files times out",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": f"{slow_diff_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )
    check_antigravity(
        "antigravity write_file: git ls-files times out",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": f"{slow_diff_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )

    # Index-only lookup uses ls-files and never invokes git diff
    check_claude(
        "claude Edit: index-only lookup avoids git diff",
        "Edit",
        "conflict.txt",
        merge_repo,
        None,
        extra_env={"PATH": f"{no_diff_bin}:{env['PATH']}"},
    )
    check_codex(
        "codex apply_patch: index-only lookup avoids git diff",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        extra_env={"PATH": f"{no_diff_bin}:{env['PATH']}"},
    )
    check_antigravity(
        "antigravity write_file: index-only lookup avoids git diff",
        "conflict.txt",
        merge_repo,
        denied=False,
        extra_env={"PATH": f"{no_diff_bin}:{env['PATH']}"},
    )

    # core.fsmonitor=false stops repository config and env injection from running commands
    fsmon_marker.unlink(missing_ok=True)
    check_claude("claude Edit: core.fsmonitor=false blocks fsmonitor command", "Edit", "conflict.txt", fsmon_repo, None)
    check_codex(
        "codex apply_patch: core.fsmonitor=false blocks fsmonitor command",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        fsmon_repo,
    )
    check_antigravity(
        "antigravity write_file: core.fsmonitor=false blocks fsmonitor command",
        "conflict.txt",
        fsmon_repo,
        denied=False,
    )
    check_claude(
        "claude Edit: GIT_CONFIG_PARAMETERS core.fsmonitor blocked",
        "Edit",
        "conflict.txt",
        merge_repo,
        None,
        extra_env={"GIT_CONFIG_PARAMETERS": f"'core.fsmonitor={fsmon_hook}'"},
    )
    if fsmon_marker.exists():
        failed += 1
        print(f"FAIL core.fsmonitor command executed: {fsmon_marker.read_text(encoding='utf-8')!r}")
    else:
        print("PASS core.fsmonitor command never executed")

    # Memoization: 4-file Codex patch across multiple subdirectories runs <= 3 git calls total
    count_log.unlink(missing_ok=True)
    check_codex(
        "codex apply_patch: multi-file patch memoizes git lookups",
        "\n".join([
            "*** Update File: a.txt\n@@\n-ours\n+resolved",
            "*** Update File: d1/b.txt\n@@\n-ours\n+resolved",
            "*** Update File: d2/c.txt\n@@\n-ours\n+resolved",
            "*** Update File: d2/deep/space file.txt\n@@\n-ours\n+resolved",
        ]),
        multi_repo,
        extra_env={"PATH": f"{count_bin}:{env['PATH']}"},
    )
    calls = count_log.read_text(encoding="utf-8").splitlines() if count_log.exists() else []
    if len(calls) > 3 or not any(" ls-files " in f" {line} " for line in calls) or any(" diff " in f" {line} " for line in calls):
        failed += 1
        print(f"FAIL memoization git calls: expected <=3 calls using ls-files without diff, got {calls!r}")
    else:
        print(f"PASS memoization git calls ({len(calls)} calls)")

    # Shared deadline: two slow repos in one Codex patch hit the single hook deadline
    check_codex(
        "codex apply_patch: multi-repo patch enforces shared deadline",
        "\n".join([
            "*** Update File: merge_repo/conflict.txt\n@@\n-ours\n+resolved",
            "*** Update File: merge_repo_2/conflict.txt\n@@\n-ours\n+resolved",
        ]),
        scratch,
        denied_target="merge_repo_2/conflict.txt",
        extra_env={"PATH": f"{deadline_bin}:{env['PATH']}"},
        suffix=UNAVAILABLE_SUFFIX,
    )

# Everyday edits stay denied (for base vs candidate table)
check_claude("everyday: README.md denied", "Edit", "README.md", markers_repo, "deny")
check_claude("everyday: src/app.py denied", "Edit", "src/app.py", markers_repo, "deny")
check_claude("everyday: src/new.py denied", "Write", "src/new.py", markers_repo, "deny")
check_claude("everyday: odd/tasks/x.md allowed", "Write", "odd/tasks/x.md", markers_repo, None)

sys.exit(bool(failed))
PY
