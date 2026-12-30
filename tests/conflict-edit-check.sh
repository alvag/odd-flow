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
sys_temp_skip = (
    "scratch resolves under /tmp (system temp root)"
    if any(scratch.is_relative_to(Path(p).resolve()) for p in ("/tmp", "/private/tmp") if Path(p).exists())
    else None
)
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

# 1e. #194 stray GIT_WORK_TREE / tmp repo / bare-repo dotfiles fixtures
other_repo = scratch / "other_repo"
init_repo(other_repo)
(other_repo / "odd/tasks").mkdir(parents=True)
(other_repo / "other.txt").write_text("other\n", encoding="utf-8")

tmp_repo = temp / "tmp_repo"
init_repo(tmp_repo)
(tmp_repo / "src").mkdir()
(tmp_repo / "odd/tasks").mkdir(parents=True)
(tmp_repo / "src/app.py").write_text("x = 1\n", encoding="utf-8")

tmp_other_repo = temp / "tmp_other_repo"
init_repo(tmp_other_repo)
(tmp_other_repo / "other.txt").write_text("other\n", encoding="utf-8")

dotfiles_home = scratch / "dotfiles_home"
dotfiles_git = dotfiles_home / ".dotfiles"
dotfiles_sub = dotfiles_home / "sub"
(dotfiles_home / ".claude").mkdir(parents=True)
(dotfiles_sub / ".claude").mkdir(parents=True)
(dotfiles_home / "odd/tasks").mkdir(parents=True)
(dotfiles_sub / "odd/tasks").mkdir(parents=True)
(dotfiles_home / ".bashrc").write_text("export PATH=/usr/bin\n", encoding="utf-8")
(dotfiles_home / ".claude/settings.json").write_text('{"home":true}\n', encoding="utf-8")
(dotfiles_sub / ".claude/settings.json").write_text('{"sub":true}\n', encoding="utf-8")
(dotfiles_sub / "note.txt").write_text("note\n", encoding="utf-8")
subprocess.run(["git", "init", "--bare", "-q", "-b", "main", str(dotfiles_git)], env=git_env, check=True)
dotfiles_env = {"GIT_DIR": str(dotfiles_git), "GIT_WORK_TREE": str(dotfiles_home)}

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

# 6. Failing, slow, and diagnostic git shims. POSIX uses #!/bin/sh scripts; Windows cannot run
# those through CreateProcess, so a compiled git.exe launcher runs the Python shim body next to it.
import shutil

real_git = shutil.which("git")
assert real_git, "git not found on PATH"

GIT_SHIM_CS = r"""
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;

class GitShim {
    static string Quote(string arg) {
        if (arg.Length > 0 && arg.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0) return arg;
        var sb = new StringBuilder("\"");
        int backslashes = 0;
        foreach (char c in arg) {
            if (c == '\\') { backslashes++; continue; }
            if (c == '"') { sb.Append('\\', backslashes * 2 + 1).Append('"'); }
            else { sb.Append('\\', backslashes).Append(c); }
            backslashes = 0;
        }
        return sb.Append('\\', backslashes * 2).Append('"').ToString();
    }

    static int Main(string[] args) {
        string dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        var line = new StringBuilder("-I ").Append(Quote(Path.Combine(dir, "git.py")));
        foreach (string arg in args) line.Append(' ').Append(Quote(arg));
        var psi = new ProcessStartInfo(@"PYTHON_EXE", line.ToString());
        psi.UseShellExecute = false;
        using (Process p = Process.Start(psi)) {
            p.WaitForExit();
            return p.ExitCode;
        }
    }
}
"""

shim_skip = None
shim_exe = None
if os.name == "nt":
    windir = os.environ.get("SystemRoot") or os.environ.get("WINDIR") or ""
    csc = next(
        (
            candidate
            for candidate in (
                Path(windir) / "Microsoft.NET" / framework / "v4.0.30319" / "csc.exe"
                for framework in ("Framework64", "Framework")
            )
            if candidate.is_file()
        ),
        None,
    )
    if csc is None:
        shim_skip = "csc.exe (.NET Framework 4) not found to build the git.exe shim launcher"
    else:
        build_dir = scratch / "git_shim_build"
        build_dir.mkdir()
        (build_dir / "GitShim.cs").write_text(GIT_SHIM_CS.replace("PYTHON_EXE", sys.executable), encoding="utf-8")
        shim_exe = build_dir / "git.exe"
        build = subprocess.run(
            [str(csc), "/nologo", "/target:exe", f"/out:{shim_exe}", str(build_dir / "GitShim.cs")],
            env={**env, "TEMP": str(temp), "TMP": str(temp)},
            capture_output=True,
            text=True,
        )
        assert build.returncode == 0 and shim_exe.is_file(), f"csc failed: {build.stdout}{build.stderr}"

if not shim_skip:
    PY_SHIM_PRELUDE = (
        "import os, subprocess, sys, time\n"
        f"REAL_GIT = {real_git!r}\n"
        "args = sys.argv[1:]\n"
        'joined = " " + " ".join(args) + " "\n'
        "def run_real_git():\n"
        "    sys.exit(subprocess.run([REAL_GIT, *args], stdout=sys.stdout, stderr=sys.stderr).returncode)\n"
    )

    def make_shim(name, posix_body, py_body):
        shim_dir = scratch / name
        shim_dir.mkdir()
        if os.name == "nt":
            shutil.copy2(shim_exe, shim_dir / "git.exe")
            (shim_dir / "git.py").write_text(PY_SHIM_PRELUDE + py_body, encoding="utf-8")
        else:
            shim = shim_dir / "git"
            shim.write_text(posix_body, encoding="utf-8")
            shim.chmod(0o755)
        return shim_dir

    def shim_path(shim_dir):
        return f"{shim_dir}{os.pathsep}{env['PATH']}"

    fail_bin = make_shim("fail_bin", "#!/bin/sh\nexit 1\n", "sys.exit(1)\n")
    fail_ls_files_bin = make_shim(
        "fail_ls_files_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*|*" ls-files "*) exit 1 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if " diff " in joined or " ls-files " in joined:\n    sys.exit(1)\nrun_real_git()\n',
    )
    bad_ls_files_bin = make_shim(
        "bad_ls_files_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" ls-files "*) printf "malformed\\0"; exit 0 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if " ls-files " in joined:\n    sys.stdout.buffer.write(b"malformed\\0")\n    sys.stdout.flush()\n    sys.exit(0)\nrun_real_git()\n',
    )
    no_diff_bin = make_shim(
        "no_diff_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*) exit 99 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if " diff " in joined:\n    sys.exit(99)\nrun_real_git()\n',
    )
    slow_bin = make_shim(
        "slow_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" --absolute-git-dir "*|*" diff "*|*" ls-files "*) exec sleep 3.5 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if any(token in joined for token in (" --absolute-git-dir ", " diff ", " ls-files ")):\n    time.sleep(3.5)\n    sys.exit(0)\nrun_real_git()\n',
    )
    slow_diff_bin = make_shim(
        "slow_diff_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" diff "*|*" ls-files "*) exec sleep 3.5 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if " diff " in joined or " ls-files " in joined:\n    time.sleep(3.5)\n    sys.exit(0)\nrun_real_git()\n',
    )
    deadline_bin = make_shim(
        "deadline_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" --absolute-git-dir "*|*" diff "*|*" ls-files "*) sleep 1.1 ;;\nesac\nexec "{real_git}" "$@"\n',
        'if any(token in joined for token in (" --absolute-git-dir ", " diff ", " ls-files ")):\n    time.sleep(1.1)\nrun_real_git()\n',
    )
    count_log = scratch / "git_calls.log"
    count_bin = make_shim(
        "count_bin",
        f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{count_log}"\nexec "{real_git}" "$@"\n',
        f'with open({str(count_log)!r}, "a", encoding="utf-8") as log:\n    log.write(" ".join(args) + "\\n")\nrun_real_git()\n',
    )
    fail_env_toplevel_bin = make_shim(
        "fail_env_toplevel_bin",
        f'#!/bin/sh\nif [ -n "${{GIT_WORK_TREE:-}}" ]; then\n  case " $* " in\n    *" --show-toplevel "*) exit 1 ;;\n  esac\nfi\nexec "{real_git}" "$@"\n',
        'if os.environ.get("GIT_WORK_TREE") and " --show-toplevel " in joined:\n    sys.exit(1)\nrun_real_git()\n',
    )
    slow_env_bin = make_shim(
        "slow_env_bin",
        f'#!/bin/sh\nif [ -n "${{GIT_DIR:-}}${{GIT_WORK_TREE:-}}" ]; then\n  case " $* " in\n    *" rev-parse --show-toplevel "*)\n      case " $* " in\n        *--absolute-git-dir*) ;;\n        *) exec sleep 3 ;;\n      esac\n      ;;\n  esac\nfi\nexec "{real_git}" "$@"\n',
        'if (os.environ.get("GIT_DIR") or os.environ.get("GIT_WORK_TREE")) and " rev-parse --show-toplevel " in joined and "--absolute-git-dir" not in joined:\n    time.sleep(3)\n    sys.exit(0)\nrun_real_git()\n',
    )
    slow_toplevel_bin = make_shim(
        "slow_toplevel_bin",
        f'#!/bin/sh\ncase " $* " in\n  *" rev-parse --show-toplevel "*)\n    case " $* " in\n      *--absolute-git-dir*) ;;\n      *) exec sleep 3 ;;\n    esac\n    ;;\nesac\nexec "{real_git}" "$@"\n',
        'if " rev-parse --show-toplevel " in joined and "--absolute-git-dir" not in joined:\n    time.sleep(3)\n    sys.exit(0)\nrun_real_git()\n',
    )
    if os.name == "nt":
        holder_pid_log = scratch / "holder_pids.log"
        holder_bin = make_shim(
            "holder_bin",
            "",
            'if any(token in joined for token in (" --absolute-git-dir ", " diff ", " ls-files ")):\n'
            '    child = subprocess.Popen(\n'
            '        [sys.executable, "-c", "import time; time.sleep(30)"], stdout=sys.stdout, stderr=sys.stderr\n'
            '    )\n'
            f'    with open({str(holder_pid_log)!r}, "a", encoding="utf-8") as log:\n'
            '        log.write(f"{os.getpid()} {child.pid}\\n")\n'
            '    child.wait()\n'
            '    sys.exit(0)\n'
            'run_real_git()\n',
        )
    fsmon_marker = scratch / "fsmon_ran.txt"
    fsmon_hook = scratch / "fsmon_hook.sh"
    fsmon_hook.write_text(f'#!/bin/sh\nprintf "ran\\n" >> "{fsmon_marker.as_posix()}"\n', encoding="utf-8")
    fsmon_hook.chmod(0o755)
    git(fsmon_repo, "config", "core.fsmonitor", fsmon_hook.as_posix())

import threading

failed = 0
failed_lock = threading.Lock()
DELEGATE = "Full delegation sends workspace changes to a bounded writer."


def record_result(label, error=None):
    global failed
    with failed_lock:
        if error is not None:
            failed += 1
            print(f"FAIL {label}: {error}")
        else:
            print(f"PASS {label}")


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


def check_claude(label, tool, target, cwd, expected, extra_env=None, suffix="", expected_reason=None):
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
            reason = expected_reason or f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}{suffix}"
            assert output["permissionDecisionReason"] == reason, (
                f"{output['permissionDecisionReason']!r} != {reason!r}"
            )
    except (AssertionError, ValueError, KeyError) as exc:
        record_result(label, f"expected {expected or 'silence'}, got {actual!r} ({exc})")
    else:
        record_result(label)


def check_codex(label, body, cwd, denied_target=None, extra_env=None, suffix="", expected_reason=None):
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
        record_result(
            label,
            f"expected {'deny' if (denied_target or expected_reason) else 'silence'}, got {actual!r} ({exc})",
        )
    else:
        record_result(label)


def check_antigravity(
    label, target, cwd, denied=False, extra_env=None, suffix="", workspace_paths=None, omit_cwd=False,
    decision=None, expected_reason=None,
):
    payload = {
        "hookEventName": "PreToolUse",
        "toolCall": {"id": "call-1", "name": "write_file", "args": {"Path": target}},
        "conversationId": "parent",
        "workspacePaths": [str(p) for p in (workspace_paths if workspace_paths is not None else [cwd])],
    }
    if not omit_cwd:
        payload["cwd"] = str(cwd)
    actual = run_hook(payload, runtime="antigravity", extra_env=extra_env)
    expected_decision = decision or ("deny" if denied else "allow")
    try:
        assert actual.returncode == 0 and not actual.stderr
        output = json.loads(actual.stdout)
        if expected_decision == "allow":
            assert output == {"decision": "allow"}
        else:
            reason = expected_reason or f"odd-flow: Parent edit denied for {target!r}. {DELEGATE}{suffix}"
            assert output == {"decision": expected_decision, "reason": reason}, output
    except (AssertionError, ValueError, KeyError) as exc:
        record_result(label, f"expected {expected_decision}, got {actual!r} ({exc})")
    else:
        record_result(label)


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
    if sys_temp_skip:
        print(f"SKIP codex apply_patch: .. path through symlinked directory denied: {sys_temp_skip}")
    else:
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

# #194: stray GIT_WORK_TREE / GIT_DIR must not move primary workspace root across runtimes
stray_wt_env = {"GIT_WORK_TREE": str(other_repo)}
stray_both_env = {"GIT_DIR": str(other_repo / ".git"), "GIT_WORK_TREE": str(other_repo)}
for env_name, env_val in (("GIT_WORK_TREE", stray_wt_env), ("GIT_DIR+GIT_WORK_TREE", stray_both_env)):
    for tool in ("Edit", "Write"):
        check_claude(
            f"claude {tool}: stray {env_name} keeps workspace edit denied",
            tool, "src/app.py", markers_repo, "deny", extra_env=env_val,
        )
    check_codex(
        f"codex apply_patch: stray {env_name} keeps workspace edit denied",
        "*** Update File: src/app.py\n@@\n-x = 1\n+x = 2",
        markers_repo, denied_target="src/app.py", extra_env=env_val,
    )
    check_antigravity(
        f"antigravity write_file: stray {env_name} keeps workspace edit denied",
        "src/app.py", markers_repo, denied=True, extra_env=env_val,
    )

# Repo inside system temp must stay denied (not silently allowed) with stray GIT_WORK_TREE
check_claude(
    "claude Edit: repo inside TMPDIR denied despite stray GIT_WORK_TREE",
    "Edit", "src/app.py", tmp_repo, "deny", extra_env=stray_wt_env,
)
check_codex(
    "codex apply_patch: repo inside TMPDIR denied despite stray GIT_WORK_TREE",
    "*** Update File: src/app.py\n@@\n-x = 1\n+x = 2",
    tmp_repo, denied_target="src/app.py", extra_env=stray_wt_env,
)
check_antigravity(
    "antigravity write_file: repo inside TMPDIR denied despite stray GIT_WORK_TREE",
    "src/app.py", tmp_repo, denied=True, extra_env=stray_wt_env,
)

# Stripped-root allowances (odd/tasks/*.md, temp, conflict exception) keep working with stray GIT_WORK_TREE
check_claude(
    "claude Write: odd/tasks/*.md in stripped root allowed with stray GIT_WORK_TREE",
    "Write", "odd/tasks/x.md", markers_repo, None, extra_env=stray_wt_env,
)
check_codex(
    "codex apply_patch: odd/tasks/*.md in stripped root allowed with stray GIT_WORK_TREE",
    "*** Add File: odd/tasks/x.md\n+task", markers_repo, extra_env=stray_wt_env,
)
check_antigravity(
    "antigravity write_file: odd/tasks/*.md in stripped root allowed with stray GIT_WORK_TREE",
    "odd/tasks/x.md", markers_repo, denied=False, extra_env=stray_wt_env,
)
check_claude(
    "claude Edit: conflict exception works with stray GIT_WORK_TREE",
    "Edit", "conflict.txt", merge_repo, None, extra_env=stray_wt_env,
)
check_codex(
    "codex apply_patch: conflict exception works with stray GIT_WORK_TREE",
    "*** Update File: conflict.txt\n@@\n-ours\n+resolved", merge_repo, extra_env=stray_wt_env,
)
check_antigravity(
    "antigravity write_file: conflict exception works with stray GIT_WORK_TREE",
    "conflict.txt", merge_repo, denied=False, extra_env=stray_wt_env,
)

# Target inside env-derived root: non-task files (even under system temp) stay denied; env_root/odd/tasks/*.md falls back to stripped decision
abs_other = str(other_repo / "other.txt")
check_claude(
    "claude Edit: target other.txt in stray GIT_WORK_TREE denied",
    "Edit", abs_other, markers_repo, "deny", extra_env=stray_wt_env,
)
check_codex(
    "codex apply_patch: target other.txt in stray GIT_WORK_TREE denied",
    f"*** Update File: {abs_other}\n@@\n-other\n+edited",
    markers_repo, denied_target=abs_other, extra_env=stray_wt_env,
)
check_antigravity(
    "antigravity write_file: target other.txt in stray GIT_WORK_TREE denied",
    abs_other, markers_repo, denied=True, extra_env=stray_wt_env,
)

abs_other_task = str(other_repo / "odd/tasks/x.md")
other_task_reason = (
    f"odd-flow: Parent edit to {abs_other_task!r} outside the workspace requires confirmation. "
    "The parent writes it only after the user named the file and confirmed the exact diff."
)
if sys_temp_skip:
    for label in (
        "claude Edit: target odd/tasks/x.md in stray GIT_WORK_TREE asks",
        "codex apply_patch: target odd/tasks/x.md in stray GIT_WORK_TREE external reason",
        "antigravity write_file: target odd/tasks/x.md in stray GIT_WORK_TREE force_ask",
    ):
        print(f"SKIP {label}: {sys_temp_skip}")
else:
    check_claude(
        "claude Edit: target odd/tasks/x.md in stray GIT_WORK_TREE asks",
        "Edit", abs_other_task, markers_repo, "ask", extra_env=stray_wt_env, expected_reason=other_task_reason,
    )
    check_codex(
        "codex apply_patch: target odd/tasks/x.md in stray GIT_WORK_TREE external reason",
        f"*** Update File: {abs_other_task}\n@@\n-other\n+edited",
        markers_repo, extra_env=stray_wt_env, expected_reason=other_task_reason,
    )
    check_antigravity(
        "antigravity write_file: target odd/tasks/x.md in stray GIT_WORK_TREE force_ask",
        abs_other_task, markers_repo, decision="force_ask", extra_env=stray_wt_env, expected_reason=other_task_reason,
    )

tmp_other_file = str(tmp_other_repo / "other.txt")
tmp_wt_env = {"GIT_WORK_TREE": str(tmp_other_repo)}
check_claude(
    "claude Edit: target inside temp-located env root denied",
    "Edit", tmp_other_file, markers_repo, "deny", extra_env=tmp_wt_env,
)
check_codex(
    "codex apply_patch: target inside temp-located env root denied",
    f"*** Update File: {tmp_other_file}\n@@\n-other\n+edited",
    markers_repo, denied_target=tmp_other_file, extra_env=tmp_wt_env,
)
check_antigravity(
    "antigravity write_file: target inside temp-located env root denied",
    tmp_other_file, markers_repo, denied=True, extra_env=tmp_wt_env,
)

# Exported-env bare-repo dotfiles: env root contributes its own deny; env_root/odd/tasks/*.md uses stripped decision
external_target = "/odd-flow-parent-guard-external.md"
external_reason = (
    f"odd-flow: Parent edit to {external_target!r} outside the workspace requires confirmation. "
    "The parent writes it only after the user named the file and confirmed the exact diff."
)
for target, label in (
    ("../.bashrc", "elsewhere in dotfiles work tree"),
    ("note.txt", "stripped subfolder"),
    ("odd/tasks/x.md", "odd/tasks under stripped subfolder"),
):
    check_claude(
        f"claude Edit: dotfiles {label} denied",
        "Edit", target, dotfiles_sub, "deny", extra_env=dotfiles_env,
    )
    check_codex(
        f"codex apply_patch: dotfiles {label} denied",
        f"*** Update File: {target}\n@@\n-old\n+new",
        dotfiles_sub, denied_target=target, extra_env=dotfiles_env,
    )
    check_antigravity(
        f"antigravity write_file: dotfiles {label} denied",
        target, dotfiles_sub, denied=True, extra_env=dotfiles_env,
    )

dotfiles_env_task = "../odd/tasks/x.md"
dotfiles_env_task_reason = (
    f"odd-flow: Parent edit to {dotfiles_env_task!r} outside the workspace requires confirmation. "
    "The parent writes it only after the user named the file and confirmed the exact diff."
)
if sys_temp_skip:
    for label in (
        "claude Edit: dotfiles env_root odd/tasks/x.md asks",
        "codex apply_patch: dotfiles env_root odd/tasks/x.md external reason",
        "antigravity write_file: dotfiles env_root odd/tasks/x.md force_ask",
    ):
        print(f"SKIP {label}: {sys_temp_skip}")
else:
    check_claude(
        "claude Edit: dotfiles env_root odd/tasks/x.md asks",
        "Edit", dotfiles_env_task, dotfiles_sub, "ask", extra_env=dotfiles_env, expected_reason=dotfiles_env_task_reason,
    )
    check_codex(
        "codex apply_patch: dotfiles env_root odd/tasks/x.md external reason",
        f"*** Add File: {dotfiles_env_task}\n+task",
        dotfiles_sub, extra_env=dotfiles_env, expected_reason=dotfiles_env_task_reason,
    )
    check_antigravity(
        "antigravity write_file: dotfiles env_root odd/tasks/x.md force_ask",
        dotfiles_env_task, dotfiles_sub, decision="force_ask", extra_env=dotfiles_env, expected_reason=dotfiles_env_task_reason,
    )
check_claude(
    "claude Write: dotfiles temp target allowed",
    "Write", str(temp / "scratch.md"), dotfiles_sub, None, extra_env=dotfiles_env,
)
check_codex(
    "codex apply_patch: dotfiles temp target allowed",
    f"*** Add File: {temp / 'scratch.md'}\n+x", dotfiles_sub, extra_env=dotfiles_env,
)
check_antigravity(
    "antigravity write_file: dotfiles temp target allowed",
    str(temp / "scratch.md"), dotfiles_sub, denied=False, extra_env=dotfiles_env,
)
check_claude(
    "claude Edit: dotfiles external target asks",
    "Edit", external_target, dotfiles_sub, "ask", extra_env=dotfiles_env, expected_reason=external_reason,
)
check_codex(
    "codex apply_patch: dotfiles external target external reason",
    f"*** Add File: {external_target}\n+x", dotfiles_sub, extra_env=dotfiles_env, expected_reason=external_reason,
)
check_antigravity(
    "antigravity write_file: dotfiles external target force_ask",
    external_target, dotfiles_sub, decision="force_ask", extra_env=dotfiles_env, expected_reason=external_reason,
)

# Git shim cases (skipped only when the Windows shim launcher cannot be built)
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
    "claude Edit: git child holding the pipes times out within the bound",
    "claude Edit: index-only lookup avoids git diff",
    "codex apply_patch: index-only lookup avoids git diff",
    "antigravity write_file: index-only lookup avoids git diff",
    "claude Edit: core.fsmonitor=false blocks fsmonitor command",
    "codex apply_patch: core.fsmonitor=false blocks fsmonitor command",
    "antigravity write_file: core.fsmonitor=false blocks fsmonitor command",
    "claude Edit: GIT_CONFIG_PARAMETERS core.fsmonitor blocked",
    "codex apply_patch: multi-file patch memoizes git lookups",
    "codex apply_patch: multi-repo patch enforces shared deadline",
    "claude Edit: core.fsmonitor=false blocks fsmonitor on rev-parse",
    "claude Edit: empty GIT_WORK_TREE skips env rev-parse",
    "claude Edit: failing env rev-parse preserves stripped-root deny",
    "claude Write: failing env rev-parse preserves stripped-root odd/tasks allow",
    "codex apply_patch: failing env rev-parse preserves stripped-root deny",
    "antigravity write_file: failing env rev-parse preserves stripped-root deny",
    "claude Edit: slow env rev-parse falls back to path rules",
    "codex apply_patch: slow env rev-parse falls back to path rules",
    "antigravity write_file: slow env rev-parse falls back to path rules",
    "claude Edit: slow workspace rev-parse keeps clean file denied",
    "codex apply_patch: slow workspace rev-parse keeps clean file denied",
    "antigravity write_file: slow workspace rev-parse keeps clean file denied",
    "claude Edit: slow workspace rev-parse allows unmerged file",
    "codex apply_patch: slow workspace rev-parse allows unmerged file",
    "antigravity write_file: slow workspace rev-parse allows unmerged file",
    "claude Edit: slow workspace rev-parse subdir cwd keeps inner file denied",
    "codex apply_patch: slow workspace rev-parse subdir cwd keeps inner file denied",
    "antigravity write_file: slow workspace rev-parse subdir cwd keeps inner file denied",
    "claude Edit: slow workspace rev-parse subdir cwd parent file asks",
    "codex apply_patch: slow workspace rev-parse subdir cwd parent file external reason",
    "antigravity write_file: slow workspace rev-parse subdir cwd parent file force_ask",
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
            extra_env={"PATH": shim_path(fail_bin)},
        )
        check_claude(
            f"claude {tool}: git ls-files exits non-zero",
            tool,
            "conflict.txt",
            merge_repo,
            "deny",
            extra_env={"PATH": shim_path(fail_ls_files_bin)},
        )
    check_codex(
        "codex apply_patch: git exits non-zero",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": shim_path(fail_bin)},
    )
    check_antigravity(
        "antigravity write_file: git exits non-zero",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": shim_path(fail_bin)},
    )
    check_codex(
        "codex apply_patch: git ls-files exits non-zero",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        denied_target="conflict.txt",
        extra_env={"PATH": shim_path(fail_ls_files_bin)},
    )
    check_antigravity(
        "antigravity write_file: git ls-files exits non-zero",
        "conflict.txt",
        merge_repo,
        denied=True,
        extra_env={"PATH": shim_path(fail_ls_files_bin)},
    )
    check_claude(
        "claude Edit: git ls-files unexpected output",
        "Edit",
        "conflict.txt",
        merge_repo,
        "deny",
        extra_env={"PATH": shim_path(bad_ls_files_bin)},
    )

    # A launcher-style git whose child keeps the pipes open must not stretch the hook past the 3 s deadline
    if os.name == "nt":
        import time

        label = "claude Edit: git child holding the pipes times out within the bound"
        started = time.monotonic()
        try:
            held = run_hook(
                {
                    "tool_name": "Edit",
                    "tool_input": {"file_path": "conflict.txt"},
                    "session_id": "parent",
                    "cwd": str(merge_repo),
                    "agent_id": "",
                },
                extra_env={"PATH": shim_path(holder_bin)},
            )
        except subprocess.TimeoutExpired:
            held = None
        elapsed = time.monotonic() - started
        for line in holder_pid_log.read_text(encoding="utf-8").splitlines() if holder_pid_log.exists() else []:
            for pid in line.split():
                subprocess.run(["taskkill", "/F", "/T", "/PID", pid], capture_output=True)
        try:
            assert held is not None, "hook still running after 12 s"
            assert elapsed < 10, f"hook took {elapsed:.1f}s"
            assert held.returncode == 0 and not held.stderr
            output = json.loads(held.stdout)["hookSpecificOutput"]
            assert output["hookEventName"] == "PreToolUse"
            assert output["permissionDecision"] == "deny"
            assert output["permissionDecisionReason"] == f"odd-flow: Parent edit denied for 'conflict.txt'. {DELEGATE}"
        except (AssertionError, ValueError, KeyError) as exc:
            failed += 1
            print(f"FAIL {label}: {exc} after {elapsed:.1f}s")
        else:
            print(f"PASS {label} ({elapsed:.1f}s)")

    # Index-only lookup uses ls-files and never invokes git diff
    check_claude(
        "claude Edit: index-only lookup avoids git diff",
        "Edit",
        "conflict.txt",
        merge_repo,
        None,
        extra_env={"PATH": shim_path(no_diff_bin)},
    )
    check_codex(
        "codex apply_patch: index-only lookup avoids git diff",
        "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
        merge_repo,
        extra_env={"PATH": shim_path(no_diff_bin)},
    )
    check_antigravity(
        "antigravity write_file: index-only lookup avoids git diff",
        "conflict.txt",
        merge_repo,
        denied=False,
        extra_env={"PATH": shim_path(no_diff_bin)},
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
        extra_env={"PATH": shim_path(count_bin)},
    )
    calls = count_log.read_text(encoding="utf-8").splitlines() if count_log.exists() else []
    if len(calls) > 3 or not any(" ls-files " in f" {line} " for line in calls) or any(" diff " in f" {line} " for line in calls):
        failed += 1
        print(f"FAIL memoization git calls: expected <=3 calls using ls-files without diff, got {calls!r}")
    else:
        print(f"PASS memoization git calls ({len(calls)} calls)")

    # Shared deadline: two slow repos in one Codex patch hit the single hook deadline and deny
    check_codex(
        "codex apply_patch: multi-repo patch enforces shared deadline",
        "\n".join([
            "*** Update File: merge_repo/conflict.txt\n@@\n-ours\n+resolved",
            "*** Update File: merge_repo_2/conflict.txt\n@@\n-ours\n+resolved",
        ]),
        scratch,
        denied_target="merge_repo_2/conflict.txt",
        extra_env={"PATH": shim_path(deadline_bin)},
    )

    # core.fsmonitor=false blocks fsmonitor on both stripped and env-derived rev-parse calls
    fsmon_marker.unlink(missing_ok=True)
    check_claude(
        "claude Edit: core.fsmonitor=false blocks fsmonitor on rev-parse",
        "Edit",
        "src/app.py",
        markers_repo,
        "deny",
        extra_env={"GIT_WORK_TREE": str(fsmon_repo), "GIT_CONFIG_PARAMETERS": f"'core.fsmonitor={fsmon_hook}'"},
    )
    if fsmon_marker.exists():
        failed += 1
        print(f"FAIL rev-parse fsmonitor command executed: {fsmon_marker.read_text(encoding='utf-8')!r}")
    else:
        print("PASS rev-parse fsmonitor command never executed")

    # Empty GIT_WORK_TREE does not trigger the env-derived rev-parse lookup
    count_log.unlink(missing_ok=True)
    check_claude(
        "claude Edit: empty GIT_WORK_TREE skips env rev-parse",
        "Edit",
        "src/app.py",
        markers_repo,
        "deny",
        extra_env={"PATH": shim_path(count_bin), "GIT_WORK_TREE": ""},
    )
    empty_calls = count_log.read_text(encoding="utf-8").splitlines() if count_log.exists() else []
    toplevel_calls = [line for line in empty_calls if line.endswith(" rev-parse --show-toplevel")]
    if len(toplevel_calls) != 1:
        failed += 1
        print(f"FAIL empty GIT_WORK_TREE rev-parse --show-toplevel calls: expected 1, got {toplevel_calls!r}")
    else:
        print("PASS empty GIT_WORK_TREE made 1 rev-parse --show-toplevel call")

    # Failing or slow env-derived rev-parse falls back to stripped root without weakening decisions
    check_claude(
        "claude Edit: failing env rev-parse preserves stripped-root deny",
        "Edit",
        "../README.md",
        markers_repo / "src",
        "deny",
        extra_env={"PATH": shim_path(fail_env_toplevel_bin), "GIT_WORK_TREE": str(other_repo)},
    )
    check_claude(
        "claude Write: failing env rev-parse preserves stripped-root odd/tasks allow",
        "Write",
        "../odd/tasks/x.md",
        markers_repo / "src",
        None,
        extra_env={"PATH": shim_path(fail_env_toplevel_bin), "GIT_WORK_TREE": str(other_repo)},
    )
    check_codex(
        "codex apply_patch: failing env rev-parse preserves stripped-root deny",
        "*** Update File: ../README.md\n@@\n-# readme\n+# edited",
        markers_repo / "src",
        denied_target="../README.md",
        extra_env={"PATH": shim_path(fail_env_toplevel_bin), "GIT_WORK_TREE": str(other_repo)},
    )
    check_antigravity(
        "antigravity write_file: failing env rev-parse preserves stripped-root deny",
        "../README.md",
        markers_repo / "src",
        denied=True,
        extra_env={"PATH": shim_path(fail_env_toplevel_bin), "GIT_WORK_TREE": str(other_repo)},
    )
    # Timeout on env-derived rev-parse falls back to path rules
    slow_dotfiles_env = {**dotfiles_env, "PATH": shim_path(slow_env_bin)}
    bashrc_target = "../.bashrc"
    bashrc_reason = (
        f"odd-flow: Parent edit to {bashrc_target!r} outside the workspace requires confirmation. "
        "The parent writes it only after the user named the file and confirmed the exact diff."
    )
    # Timeout on workspace_root() rev-parse falls back to workspace_paths / CLAUDE_PROJECT_DIR / cwd
    slow_toplevel_env = {"PATH": shim_path(slow_toplevel_bin)}
    parent_readme = "../README.md"
    parent_readme_reason = (
        f"odd-flow: Parent edit to {parent_readme!r} outside the workspace requires confirmation. "
        "The parent writes it only after the user named the file and confirmed the exact diff."
    )
    if sys_temp_skip:
        for label in (
            "claude Edit: slow env rev-parse falls back to path rules",
            "codex apply_patch: slow env rev-parse falls back to path rules",
            "antigravity write_file: slow env rev-parse falls back to path rules",
            "claude Edit: slow workspace rev-parse subdir cwd parent file asks",
            "codex apply_patch: slow workspace rev-parse subdir cwd parent file external reason",
            "antigravity write_file: slow workspace rev-parse subdir cwd parent file force_ask",
        ):
            print(f"SKIP {label}: {sys_temp_skip}")

    # Pool the sleep-bound git-timeout cases while idle; the shared-deadline case has tight margin and stays serial.
    import concurrent.futures

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        futures = [
            pool.submit(
                check_claude,
                "claude Edit: git times out",
                "Edit",
                "conflict.txt",
                merge_repo,
                "deny",
                extra_env={"PATH": shim_path(slow_bin)},
            ),
            pool.submit(
                check_codex,
                "codex apply_patch: git times out",
                "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
                merge_repo,
                denied_target="conflict.txt",
                extra_env={"PATH": shim_path(slow_bin)},
            ),
            pool.submit(
                check_antigravity,
                "antigravity write_file: git times out",
                "conflict.txt",
                merge_repo,
                denied=True,
                extra_env={"PATH": shim_path(slow_bin)},
            ),
            pool.submit(
                check_claude,
                "claude Edit: git ls-files times out",
                "Edit",
                "conflict.txt",
                merge_repo,
                "deny",
                extra_env={"PATH": shim_path(slow_diff_bin)},
            ),
            pool.submit(
                check_codex,
                "codex apply_patch: git ls-files times out",
                "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
                merge_repo,
                denied_target="conflict.txt",
                extra_env={"PATH": shim_path(slow_diff_bin)},
            ),
            pool.submit(
                check_antigravity,
                "antigravity write_file: git ls-files times out",
                "conflict.txt",
                merge_repo,
                denied=True,
                extra_env={"PATH": shim_path(slow_diff_bin)},
            ),
            pool.submit(
                check_claude,
                "claude Edit: slow workspace rev-parse keeps clean file denied",
                "Edit",
                "clean.txt",
                merge_repo,
                "deny",
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_codex,
                "codex apply_patch: slow workspace rev-parse keeps clean file denied",
                "*** Update File: clean.txt\n@@\n-clean\n+edited",
                merge_repo,
                denied_target="clean.txt",
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_antigravity,
                "antigravity write_file: slow workspace rev-parse keeps clean file denied",
                "clean.txt",
                merge_repo,
                denied=True,
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_claude,
                "claude Edit: slow workspace rev-parse allows unmerged file",
                "Edit",
                "conflict.txt",
                merge_repo,
                None,
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_codex,
                "codex apply_patch: slow workspace rev-parse allows unmerged file",
                "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
                merge_repo,
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_antigravity,
                "antigravity write_file: slow workspace rev-parse allows unmerged file",
                "conflict.txt",
                merge_repo,
                denied=False,
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_claude,
                "claude Edit: slow workspace rev-parse subdir cwd keeps inner file denied",
                "Edit",
                "app.py",
                markers_repo / "src",
                "deny",
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_codex,
                "codex apply_patch: slow workspace rev-parse subdir cwd keeps inner file denied",
                "*** Update File: app.py\n@@\n-x = 1\n+x = 2",
                markers_repo / "src",
                denied_target="app.py",
                extra_env=slow_toplevel_env,
            ),
            pool.submit(
                check_antigravity,
                "antigravity write_file: slow workspace rev-parse subdir cwd keeps inner file denied",
                "app.py",
                markers_repo / "src",
                denied=True,
                extra_env=slow_toplevel_env,
            ),
        ]
        if not sys_temp_skip:
            futures.extend([
                pool.submit(
                    check_claude,
                    "claude Edit: slow env rev-parse falls back to path rules",
                    "Edit",
                    bashrc_target,
                    dotfiles_sub,
                    "ask",
                    extra_env=slow_dotfiles_env,
                    expected_reason=bashrc_reason,
                ),
                pool.submit(
                    check_codex,
                    "codex apply_patch: slow env rev-parse falls back to path rules",
                    f"*** Update File: {bashrc_target}\n@@\n-export PATH=/usr/bin\n+export PATH=/bin",
                    dotfiles_sub,
                    extra_env=slow_dotfiles_env,
                    expected_reason=bashrc_reason,
                ),
                pool.submit(
                    check_antigravity,
                    "antigravity write_file: slow env rev-parse falls back to path rules",
                    bashrc_target,
                    dotfiles_sub,
                    decision="force_ask",
                    extra_env=slow_dotfiles_env,
                    expected_reason=bashrc_reason,
                ),
                pool.submit(
                    check_claude,
                    "claude Edit: slow workspace rev-parse subdir cwd parent file asks",
                    "Edit",
                    parent_readme,
                    markers_repo / "src",
                    "ask",
                    extra_env=slow_toplevel_env,
                    expected_reason=parent_readme_reason,
                ),
                pool.submit(
                    check_codex,
                    "codex apply_patch: slow workspace rev-parse subdir cwd parent file external reason",
                    f"*** Update File: {parent_readme}\n@@\n-# readme\n+# edited",
                    markers_repo / "src",
                    extra_env=slow_toplevel_env,
                    expected_reason=parent_readme_reason,
                ),
                pool.submit(
                    check_antigravity,
                    "antigravity write_file: slow workspace rev-parse subdir cwd parent file force_ask",
                    parent_readme,
                    markers_repo / "src",
                    decision="force_ask",
                    extra_env=slow_toplevel_env,
                    expected_reason=parent_readme_reason,
                ),
            ])
        for future in futures:
            future.result()

# Missing git binary keeps the normal workspace deny across runtimes
empty_bin = scratch / "empty_bin"
empty_bin.mkdir()
check_claude(
    "claude Edit: git missing denied",
    "Edit",
    "conflict.txt",
    merge_repo,
    "deny",
    extra_env={"PATH": str(empty_bin)},
)
check_codex(
    "codex apply_patch: git missing denied",
    "*** Update File: conflict.txt\n@@\n-ours\n+resolved",
    merge_repo,
    denied_target="conflict.txt",
    extra_env={"PATH": str(empty_bin)},
)
check_antigravity(
    "antigravity write_file: git missing denied",
    "conflict.txt",
    merge_repo,
    denied=True,
    extra_env={"PATH": str(empty_bin)},
)

# Everyday edits stay denied (for base vs candidate table)
check_claude("everyday: README.md denied", "Edit", "README.md", markers_repo, "deny")
check_claude("everyday: src/app.py denied", "Edit", "src/app.py", markers_repo, "deny")
check_claude("everyday: src/new.py denied", "Write", "src/new.py", markers_repo, "deny")
check_claude("everyday: odd/tasks/x.md allowed", "Write", "odd/tasks/x.md", markers_repo, None)

# In-process mode_state() regression checks (never calls subprocess.run and restores os.environ)
import importlib.util
from unittest.mock import patch

SESSION_KEYS = (
    "CLAUDE_CODE_SESSION_ID",
    "CODEX_THREAD_ID",
    "CODEX_SESSION_ID",
    "ANTIGRAVITY_CONVERSATION_ID",
)


def load_prompt_submit_inproc(runtime=None):
    argv = ["prompt-submit.py", "--runtime", runtime] if runtime else ["prompt-submit.py"]
    name = f"odd_flow_prompt_submit_inproc_{runtime or 'claude'}"
    spec = importlib.util.spec_from_file_location(name, root / "scripts/prompt-submit.py")
    module = importlib.util.module_from_spec(spec)
    with patch.object(sys, "argv", argv):
        spec.loader.exec_module(module)
    return module


def check_mode_state_inproc(label, fn):
    global failed
    try:
        fn()
    except Exception as exc:
        failed += 1
        print(f"FAIL {label}: {exc!r}")
    else:
        print(f"PASS {label}")


def run_mode_state_case(runtime, prior_keys, expected_mode, extra_env=None, profile_path=None):
    module = load_prompt_submit_inproc(runtime)
    if profile_path is not None:
        module.PROFILE_SCRIPT = str(profile_path)
    test_env = {**env, **(extra_env or {}), **prior_keys}
    expected_after = {key: prior_keys.get(key) for key in SESSION_KEYS}
    with patch.dict(os.environ, test_env, clear=True), patch.object(
        subprocess, "run", side_effect=AssertionError("subprocess.run must not be called")
    ):
        state = module.mode_state("parent")
        actual_after = {key: os.environ.get(key) for key in SESSION_KEYS}
    if expected_mode is None:
        assert state == {}, f"expected empty dict, got {state!r}"
    else:
        assert state.get("mode") == expected_mode, f"expected mode {expected_mode!r}, got {state!r}"
    assert actual_after == expected_after, f"os.environ mutated: {actual_after!r} != {expected_after!r}"


check_mode_state_inproc(
    "in-process mode_state claude returns full-delegation and restores absent keys",
    lambda: run_mode_state_case(None, {}, "full-delegation"),
)
check_mode_state_inproc(
    "in-process mode_state claude restores empty/foreign session keys",
    lambda: run_mode_state_case(
        None,
        {
            "CLAUDE_CODE_SESSION_ID": "",
            "CODEX_THREAD_ID": "keep-thread",
            "CODEX_SESSION_ID": "keep-session",
            "ANTIGRAVITY_CONVERSATION_ID": "keep-agy",
        },
        "full-delegation",
    ),
)
check_mode_state_inproc(
    "in-process mode_state codex returns full-delegation and restores keys",
    lambda: run_mode_state_case(
        "codex",
        {
            "CLAUDE_CODE_SESSION_ID": "keep-claude",
            "CODEX_SESSION_ID": "keep-session",
            "ANTIGRAVITY_CONVERSATION_ID": "keep-agy",
        },
        "full-delegation",
    ),
)
check_mode_state_inproc(
    "in-process mode_state codex restores existing CODEX_THREAD_ID",
    lambda: run_mode_state_case(
        "codex",
        {"CLAUDE_CODE_SESSION_ID": "keep-claude", "CODEX_THREAD_ID": "keep-thread"},
        "full-delegation",
    ),
)
check_mode_state_inproc(
    "in-process mode_state antigravity returns full-delegation and restores keys",
    lambda: run_mode_state_case(
        "antigravity",
        {
            "CLAUDE_CODE_SESSION_ID": "keep-claude",
            "CODEX_THREAD_ID": "keep-thread",
            "CODEX_SESSION_ID": "keep-session",
        },
        "full-delegation",
    ),
)
check_mode_state_inproc(
    "in-process mode_state antigravity restores existing ANTIGRAVITY_CONVERSATION_ID",
    lambda: run_mode_state_case(
        "antigravity",
        {"CLAUDE_CODE_SESSION_ID": "keep-claude", "ANTIGRAVITY_CONVERSATION_ID": "keep-agy"},
        "full-delegation",
    ),
)

bad_profiles = scratch / "bad_profiles"
bad_profiles.mkdir()
(bad_profiles / "profiles.json").write_text("{not json", encoding="utf-8")
check_mode_state_inproc(
    "in-process mode_state malformed profiles.json fails open and restores env",
    lambda: run_mode_state_case(
        None,
        {"CODEX_THREAD_ID": "keep-thread"},
        None,
        extra_env={"ODD_FLOW_HOME": str(bad_profiles)},
    ),
)
check_mode_state_inproc(
    "in-process mode_state missing PROFILE_SCRIPT fails open and restores env",
    lambda: run_mode_state_case(
        "antigravity",
        {"CLAUDE_CODE_SESSION_ID": "keep-claude"},
        None,
        profile_path=scratch / "missing_profile.py",
    ),
)

sys.exit(bool(failed))
PY
