#!/usr/bin/env bash
# Replay Codex 0.171.0 hook stdin through the plugin's configured command.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
printf 'Codex PreToolUse check scratch: %s\n' "$scratch"
python3 -I - "$root" "$scratch" <<'PY'
import itertools
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import unittest

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
scratch = scratch.resolve()
workspace = scratch / "repo"
folder = scratch / "folder"
temp = scratch / "temp"
profiles = scratch / "profiles"
for directory in (workspace / "odd/tasks/nested", workspace / "src", folder, temp, profiles):
    directory.mkdir(parents=True)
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
env = {
    "PATH": os.environ["PATH"], "HOME": str(scratch), "TMPDIR": str(temp),
    "PLUGIN_ROOT": str(root), "PLUGIN_DATA": str(scratch / "codex-data"),
    "CLAUDE_PLUGIN_ROOT": str(scratch / "wrong-root"),
    "CLAUDE_PLUGIN_DATA": str(scratch / "wrong-data"),
    "CLAUDE_CODE_SESSION_ID": "wrong-session", "CLAUDE_PROJECT_DIR": str(temp),
    "CODEX_THREAD_ID": "wrong-session", "ODD_FLOW_HOME": str(profiles),
}
(profiles / "profiles.json").write_text('{"default":"org","profiles":{"org":{}}}')
subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)
for session in ("parent", "worker"):
    subprocess.run(
        [sys.executable, "-I", str(root / "skills/odd-flow/scripts/profile.py"),
         "session-mode", "full-delegation"],
        env={**env, "CLAUDE_CODE_SESSION_ID": "", "CODEX_THREAD_ID": session},
        check=True, capture_output=True,
    )
manifest = json.loads((root / ".codex-plugin/plugin.json").read_text())
hooks = json.loads((root / manifest["hooks"]).read_text())["hooks"]


def run_hook(command, payload, hook_env=env):
    argv = [arg.replace("${PLUGIN_ROOT}", hook_env["PLUGIN_ROOT"]) for arg in shlex.split(command)]
    return subprocess.run(argv, input=json.dumps(payload), cwd=scratch, env=hook_env,
                          capture_output=True, text=True, timeout=10)


scratch_under_system_temp = any(
    scratch.is_relative_to(Path(path).resolve()) for path in ("/tmp", "/private/tmp") if Path(path).exists()
)
isolated_temp_fixture = """
import runpy, sys
from pathlib import Path

script, temp_dir = sys.argv[1:]
sys.argv = [script, "--runtime", "codex"]
ns = runpy.run_path(script)
ns["main"].__globals__["system_temp_roots"] = lambda: [Path(temp_dir).resolve()]
sys.exit(ns["main"]())
"""


def run_pretooluse_isolated_temp(payload, hook_env):
    if not scratch_under_system_temp:
        entry, = [item for item in hooks["PreToolUse"] if re.search(item["matcher"], payload["tool_name"])]
        hook, = entry["hooks"]
        return run_hook(hook["command"], payload, hook_env=hook_env)
    return subprocess.run(
        [sys.executable, "-I", "-c", isolated_temp_fixture,
         str(root / "scripts/pre-tool-use.py"), str(temp)],
        input=json.dumps(payload), cwd=scratch, env=hook_env,
        capture_output=True, text=True, timeout=10,
    )


prompt, = hooks["UserPromptSubmit"][0]["hooks"]
result = run_hook(prompt["command"], {
    "hook_event_name": "UserPromptSubmit", "session_id": "worker",
    "prompt": "You are working inside Orca, a multi-agent IDE.\n# Role: write",
})
assert result.returncode == 0 and not result.stderr
assert "You are a dispatched worker" in result.stdout

writer = "# Role: write"
valid = writer + "\n\n## Allowed edit surfaces\nsrc/code.py\n"
invalid = writer + "\n\n## Allowed edit surfaces\n../bad\n"
(workspace / "src/valid spec.md").write_text(valid)
(workspace / "src/invalid.md").write_text(invalid)


class CodexPreToolUseCheck(unittest.TestCase):
    def require_symlinks(self):
        if symlink_skip:
            print(f"SKIP {self._testMethodName}: {symlink_skip}", flush=True)
            self.skipTest(symlink_skip)

    def check(self, tool, args, *reason, session="parent", cwd=workspace / "src",
              hook_env=env, isolated_temp=False, **identity):
        payload = {
            "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": args,
            "session_id": session, "cwd": str(cwd), **identity,
        }
        if isolated_temp:
            result = run_pretooluse_isolated_temp(payload, hook_env)
        else:
            entry, = [item for item in hooks["PreToolUse"] if re.search(item["matcher"], tool)]
            hook, = entry["hooks"]
            result = run_hook(hook["command"], payload, hook_env=hook_env)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        if not reason:
            self.assertEqual(result.stdout, "")
        else:
            self.assertTrue(result.stdout, f"expected denial containing {reason}")
            output = json.loads(result.stdout)["hookSpecificOutput"]
            self.assertEqual(output["hookEventName"], "PreToolUse")
            self.assertEqual(output["permissionDecision"], "deny")
            for part in reason:
                self.assertIn(part, output["permissionDecisionReason"])

    def patch(self, body, *reason, **payload):
        self.check("apply_patch", {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"},
                   *reason, **payload)

    def test_closed_parent_paths_and_atomic_mixed_patch(self):
        allowed = "*** Add File: ../odd/tasks/new.md\n+new"
        self.patch(allowed)
        self.patch(allowed + "\n*** Delete File: code.py", "code.py", "bounded writer")
        self.patch("*** Add File: ../odd/tasks/nested/new.md\n+new", "nested/new.md")
        case_alias = workspace.with_name(workspace.name.upper())
        if case_alias.exists() and case_alias.samefile(workspace):
            self.patch(f"*** Add File: {case_alias}/src/code.py\n+new", "code.py")

    def test_closed_parent_symlink_paths(self):
        self.require_symlinks()
        (workspace / "odd/tasks/link.md").symlink_to(workspace / "src/code.py")
        (workspace / "src/link").symlink_to(workspace / "odd/tasks", target_is_directory=True)
        self.patch("*** Add File: ../odd/tasks/link.md\n+new", "link.md")
        self.patch("*** Add File: link/../tasks/new.md\n+new", "tasks/new.md")

    def test_both_move_targets(self):
        self.patch("*** Update File: code.py\n*** Move to: ../odd/tasks/new.md", "code.py")
        self.patch("*** Update File: ../odd/tasks/old.md\n*** Move to: code.py", "code.py")
        self.patch("*** Update File: ../odd/tasks/old.md\n*** Move to: ../odd/tasks/new.md")

    def test_external_before_workspace_denies_with_workspace_reason(self):
        external = "/odd-flow-fixture-external/denied.txt"
        self.patch(
            f"*** Add File: {external}\n+x\n*** Add File: code.py\n+y",
            "code.py", "bounded writer",
        )

    def test_workspace_symlink_to_external_prefers_workspace_deny(self):
        self.require_symlinks()
        (workspace / "src/link_ext.txt").symlink_to("/odd-flow-fixture-external/denied.txt")
        self.patch("*** Add File: link_ext.txt\n+x", "link_ext.txt", "bounded writer")

    def test_orca_chat_scratch_dir(self):
        orca_scratch = scratch / "orca-scratch"
        (orca_scratch / "sub").mkdir(parents=True, exist_ok=True)
        valid_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_scratch))
        self.patch(f"*** Add File: {orca_scratch}/notes.md\n+x",
                   hook_env=valid_env, isolated_temp=True)
        self.patch(f"*** Add File: {orca_scratch}/notes.md\n+x\n*** Add File: code.py\n+y",
                   "code.py", "bounded writer", hook_env=valid_env, isolated_temp=True)
        self.patch(f"*** Add File: {orca_scratch}/sub/../notes.md\n+x",
                   "named the file", "exact diff", hook_env=valid_env, isolated_temp=True)
        self.patch(f"*** Add File: {orca_scratch}/notes.md\n+x",
                   "named the file", "exact diff",
                   hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR="orca-scratch"), isolated_temp=True)
        self.patch(f"*** Add File: {orca_scratch}/notes.md\n+x",
                   "named the file", "exact diff",
                   hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=f"{orca_scratch}/../{orca_scratch.name}"),
                   isolated_temp=True)
        if not symlink_skip:
            orca_link = scratch / "orca-scratch-link"
            if not orca_link.exists():
                orca_link.symlink_to(orca_scratch, target_is_directory=True)
            (orca_scratch / "repo_link.py").symlink_to(workspace / "src/code.py")
            self.patch(f"*** Add File: {orca_link}/notes.md\n+x",
                       "named the file", "exact diff",
                       hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_link)), isolated_temp=True)
            self.patch(f"*** Add File: {orca_scratch}/repo_link.py\n+x",
                       "bounded writer", hook_env=valid_env, isolated_temp=True)
            ext_to_scratch = scratch / "ext-to-orca-scratch"
            if not ext_to_scratch.exists() and not ext_to_scratch.is_symlink():
                ext_to_scratch.symlink_to(orca_scratch, target_is_directory=True)
            self.patch(f"*** Delete File: {ext_to_scratch}",
                       "named the file", "exact diff", hook_env=valid_env, isolated_temp=True)

    def test_delete_task_symlink(self):
        self.require_symlinks()
        (workspace / "odd/tasks/link-target.md").write_text("task")
        (workspace / "src/task-link.md").symlink_to(workspace / "odd/tasks/link-target.md")
        self.patch("*** Delete File: task-link.md", "task-link.md")

    def test_outside_gate_and_non_git_cwd(self):
        self.patch(f"*** Add File: {temp}/allowed.txt\n+x")
        external = "/odd-flow-fixture-external/denied.txt"  # Classified only; never written.
        self.patch(f"*** Add File: {external}\n+x", external, "named the file", "exact diff")
        self.patch("*** Add File: new.py\n+x", "new.py", "bounded writer", cwd=folder)

    def test_malformed_or_unclassifiable(self):
        for args in ({}, {"command": "not a patch"}, {"command": []}, {
            "command": "*** Begin Patch\n*** Add File: ../odd/tasks/new.md\ninvalid\n*** End Patch",
        }):
            with self.subTest(args=args):
                self.check("apply_patch", args)
        self.patch("*** Environment ID: remote\n*** Add File: ../odd/tasks/new.md\n+x")

    def test_unresolved_mode_allows(self):
        self.patch("*** Add File: code.py\n+x", session="unresolved",
                   cwd=workspace / "src")
        broken_profiles = scratch / "broken-profiles"
        broken_profiles.mkdir(exist_ok=True)
        (broken_profiles / "profiles.json").write_text("not JSON")
        entry, = hooks["PreToolUse"]
        hook, = entry["hooks"]
        argv = [arg.replace("${PLUGIN_ROOT}", env["PLUGIN_ROOT"]) for arg in shlex.split(hook["command"])]
        result = subprocess.run(
            argv,
            input=json.dumps({
                "hook_event_name": "PreToolUse", "tool_name": "apply_patch",
                "tool_input": {"command": "*** Begin Patch\n*** Add File: code.py\n+x\n*** End Patch\n"},
                "session_id": "unresolved", "cwd": str(workspace / "src"),
            }),
            cwd=scratch, env=dict(env, ODD_FLOW_HOME=str(broken_profiles)),
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual((result.returncode, result.stderr, result.stdout), (0, "", ""))

    def test_recognized_worker_and_organic_exemptions(self):
        body = "*** Add File: code.py\n+x"
        self.patch(body, session="organic")
        self.patch(body, session="worker")
        self.patch(body, agent_id="native-child", agent_type="default")
        self.patch(body, "code.py", agent_type="write", model="worker-model")

    def test_literal_orca_writer_launches_in_both_modes(self):
        inline_launch = f"orca orchestration worker-start --spec={shlex.quote(valid)}"
        for session in ("parent", "organic"):
            with self.subTest(session=session):
                self.check("Bash", {"command": "orca orchestration task-create --spec-file invalid.md"},
                           "invalid.md", "../bad", session=session)
                self.check("Bash", {"command": "orca orchestration task-create --spec-file 'valid spec.md'"},
                           session=session)
                self.check("Bash", {"command": f"orca orchestration worker-start --spec {shlex.quote(writer)}"},
                           session=session)
                self.check("Bash", {"command": inline_launch}, session=session)
        self.check("Bash", {"command": "orca orchestration worker-start --task existing"})
        self.check("Bash", {"command": "printf x > code.py"})

    def test_native_writer_message_and_text_items(self):
        self.check("spawn_agent", {"message": writer}, "Allowed edit surfaces")
        self.check("spawn_agent", {"message": valid})
        self.check("spawn_agent", {"items": [{"type": "text", "text": invalid}]},
                   "../bad", session="organic")
        self.check("spawn_agent", {"items": [{"type": "text", "text": writer},
                                           {"type": "text", "text": valid[len(writer):]}]},
                   session="organic")
        self.check("spawn_agent", {"message": "# Role: explore", "agent_type": "write"})

    def test_delegated_writer_task_in_both_modes(self):
        servers = ("t3_code", "t3_code_direct")
        for server, session in itertools.product(servers, ("parent", "organic")):
            tool = f"mcp__{server}__delegate_task"
            with self.subTest(tool=tool, session=session):
                self.check(tool, {"task": writer}, "missing ## Allowed edit surfaces", session=session)
                self.check(tool, {"task": invalid}, "../bad", session=session)
                self.check(tool, {"task": valid}, session=session)
                self.check(tool, {"task": "# Role: explore", "role": "write"}, session=session)
                self.check(tool, {"role": "write"}, session=session)
                self.check(tool, {"task": [writer]}, session=session)

    def test_denied_hunk_survives_later_resolution_error(self):
        runner = ("import pathlib, runpy, sys; from unittest.mock import patch\n"
                  "s, f = sys.argv[1:]; sys.argv = [s, '--runtime', 'codex']; orig = pathlib.Path.resolve\n"
                  "def flaky(p, *a, **kw):\n"
                  "    if p.name == f: raise RuntimeError('boom')\n"
                  "    return orig(p, *a, **kw)\n"
                  "with patch.object(pathlib.Path, 'resolve', flaky): sys.exit(runpy.run_path(s, run_name='__main__')['main']())\n")
        def run_flaky(body):
            p = {"hook_event_name": "PreToolUse", "tool_name": "apply_patch", "session_id": "parent",
                 "cwd": str(workspace / "src"), "tool_input": {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"}}
            return subprocess.run([sys.executable, "-I", "-c", runner, str(root / "scripts/pre-tool-use.py"), "broken.py"],
                                  input=json.dumps(p), cwd=scratch, env=env, capture_output=True, text=True, timeout=10)
        for body in ("*** Add File: code.py\n+x\n*** Update File: broken.py\n@@\n-a\n+b",
                     "*** Update File: broken.py\n@@\n-a\n+b\n*** Add File: code.py\n+x"):
            res = run_flaky(body)
            self.assertEqual((res.returncode, res.stderr), (0, ""))
            out = json.loads(res.stdout)["hookSpecificOutput"]
            self.assertEqual((out["permissionDecision"], "code.py" in out["permissionDecisionReason"]), ("deny", True))
        allowed = run_flaky("*** Add File: ../odd/tasks/new.md\n+x\n*** Update File: broken.py\n@@\n-a\n+b")
        self.assertEqual((allowed.returncode, allowed.stderr, allowed.stdout), (0, "", ""))

    def test_external_hunk_survives_resolution_error(self):
        runner = ("import pathlib, runpy, sys; from unittest.mock import patch\n"
                  "s, f = sys.argv[1:]; sys.argv = [s, '--runtime', 'codex']; orig = pathlib.Path.resolve\n"
                  "def flaky(p, *a, **kw):\n"
                  "    if p.name == f: raise RuntimeError('boom')\n"
                  "    return orig(p, *a, **kw)\n"
                  "with patch.object(pathlib.Path, 'resolve', flaky): sys.exit(runpy.run_path(s, run_name='__main__')['main']())\n")
        external = "/odd-flow-fixture-external/denied.txt"

        def run_flaky(body):
            p = {"hook_event_name": "PreToolUse", "tool_name": "apply_patch", "session_id": "parent",
                 "cwd": str(workspace / "src"), "tool_input": {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"}}
            return subprocess.run([sys.executable, "-I", "-c", runner, str(root / "scripts/pre-tool-use.py"), "broken.py"],
                                  input=json.dumps(p), cwd=scratch, env=env, capture_output=True, text=True, timeout=10)

        for body in (f"*** Add File: {external}\n+x\n*** Update File: broken.py\n@@\n-a\n+b",
                     f"*** Update File: broken.py\n@@\n-a\n+b\n*** Add File: {external}\n+x"):
            res = run_flaky(body)
            self.assertEqual((res.returncode, res.stderr), (0, ""))
            out = json.loads(res.stdout)["hookSpecificOutput"]
            self.assertEqual(out["permissionDecision"], "deny")
            self.assertIn("named the file", out["permissionDecisionReason"])
            self.assertIn("exact diff", out["permissionDecisionReason"])
        mixed = run_flaky(f"*** Add File: {external}\n+x\n*** Update File: broken.py\n@@\n-a\n+b\n*** Add File: code.py\n+y")
        self.assertEqual((mixed.returncode, mixed.stderr), (0, ""))
        mixed_out = json.loads(mixed.stdout)["hookSpecificOutput"]
        self.assertEqual(mixed_out["permissionDecision"], "deny")
        self.assertIn("bounded writer", mixed_out["permissionDecisionReason"])

    def test_scratch_at_or_above_repo_root_is_rejected(self):
        self.patch("*** Add File: code.py\n+x", "code.py", "bounded writer",
                   hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(workspace)), isolated_temp=True)
        parent_repo_dir = scratch / "codex-scratch-parent"
        (parent_repo_dir / "inner-repo/src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(parent_repo_dir / "inner-repo")], env=env, check=True)
        parent_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(parent_repo_dir))
        self.patch(f"*** Add File: {parent_repo_dir}/notes.md\n+x",
                   "named the file", "exact diff",
                   cwd=parent_repo_dir / "inner-repo", hook_env=parent_env, isolated_temp=True)


unittest.main(verbosity=2)
PY
