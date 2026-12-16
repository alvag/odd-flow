#!/usr/bin/env bash
# Replay Antigravity 1.5.16 PreInvocation and PreToolUse hook stdin through the plugin's configured commands.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import unittest

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
scratch = scratch.resolve()
workspace = scratch / "repo"
temp = scratch / "temp"
profiles = scratch / "profiles"
for directory in (workspace / "odd/tasks", workspace / "src", temp, profiles):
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
    "PLUGIN_DATA": str(scratch / "data"), "ODD_FLOW_HOME": str(profiles),
    "PLUGIN_ROOT": str(scratch / "wrong-root"), "CLAUDE_PLUGIN_ROOT": str(scratch / "wrong-root"),
    "CLAUDE_CODE_SESSION_ID": "wrong-session", "CODEX_THREAD_ID": "wrong-session",
}
if os.name == "nt" and "SystemRoot" in os.environ:
    env["SystemRoot"] = os.environ["SystemRoot"]
(profiles / "profiles.json").write_text('{"default":"org","profiles":{"org":{}}}')
subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)
profile = root / "skills/odd-flow/scripts/profile.py"
for conversation in ("parent", "worker"):
    subprocess.run(
        [sys.executable, "-I", str(profile), "session-mode", "full-delegation"],
        env={k: v for k, v in env.items() if k in ("PATH", "HOME", "ODD_FLOW_HOME")}
        | {"ANTIGRAVITY_CONVERSATION_ID": conversation},
        check=True, capture_output=True,
    )
hooks, = json.loads((root / "hooks.json").read_text()).values()
writer = "# Role: write"
valid = writer + "\n\n## Allowed edit surfaces\nsrc/code.py\n"
invalid = writer + "\n\n## Allowed edit surfaces\n../bad\n"
(workspace / "src/valid.md").write_text(valid)
(workspace / "src/invalid.md").write_text(invalid)


def run_hook(command, payload, hook_env=env):
    result = subprocess.run(shlex.split(command), input=json.dumps(payload), cwd=root,
                            env=hook_env, capture_output=True, text=True, timeout=10)
    assert (result.returncode, result.stderr) == (0, ""), result
    return json.loads(result.stdout)


scratch_under_system_temp = any(
    scratch.is_relative_to(Path(path).resolve()) for path in ("/tmp", "/private/tmp") if Path(path).exists()
)
isolated_temp_fixture = """
import runpy, sys
from pathlib import Path

script, temp_dir = sys.argv[1:]
sys.argv = [script, "--runtime", "antigravity"]
ns = runpy.run_path(script)
ns["main"].__globals__["system_temp_roots"] = lambda: [Path(temp_dir).resolve()]
sys.exit(ns["main"]())
"""


def run_pretooluse_isolated_temp(payload, hook_env=env):
    if not scratch_under_system_temp:
        entry, = hooks["PreToolUse"]
        hook, = entry["hooks"]
        return run_hook(hook["command"], payload, hook_env=hook_env)
    result = subprocess.run(
        [sys.executable, "-I", "-c", isolated_temp_fixture,
         str(root / "scripts/pre-tool-use.py"), str(temp)],
        input=json.dumps(payload), cwd=root, env=hook_env,
        capture_output=True, text=True, timeout=10,
    )
    assert (result.returncode, result.stderr) == (0, ""), result
    return json.loads(result.stdout)


class PreInvocationCheck(unittest.TestCase):
    OMIT = object()

    def invoke(self, conversation, prompt, number=0, **extra):
        hook, = hooks["PreInvocation"]
        self.assertEqual(shlex.split(hook["command"]),
                         ["python3", "-I", "./scripts/prompt-submit.py", "--runtime", "antigravity"])
        payload = {"conversationId": conversation, "lastUserInput": prompt, "invocationNum": number,
                   "initialNumSteps": 0, "cwd": str(workspace), "workspacePaths": [str(workspace)],
                   "hookEventName": "PreInvocation"} | extra
        if number is self.OMIT:
            del payload["invocationNum"]
        output = run_hook(hook["command"], payload)
        self.assertEqual(set(output), {"injectSteps"})
        return output["injectSteps"]

    def text(self, steps):
        step, = steps
        return step["systemMessage"]["systemMessage"]

    def test_steady_parent_emits_nothing(self):
        for number in (0, self.OMIT, None, 1, 2, "0"):
            self.assertEqual(self.invoke("parent", "hello", number=number), [])

    def test_worker_marker_and_message(self):
        steps = self.invoke("worker", "You are working inside Orca, a multi-agent IDE.\n# Role: write")
        self.assertIn("You are a dispatched worker", self.text(steps))
        marker = scratch / "data/prompt-sessions" / hashlib.sha256(b"worker").hexdigest()
        self.assertEqual(marker.read_text(), "worker")
        self.assertIn("You are a dispatched worker", self.text(self.invoke("worker", "later prompt")))

    def test_organic_and_malformed_inputs_emit_nothing(self):
        self.assertEqual(self.invoke("organic-session", "hello"), [])
        hook, = hooks["PreInvocation"]
        for stdin in ("not json", "", "[]"):
            result = subprocess.run(shlex.split(hook["command"]), input=stdin, cwd=root, env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            self.assertEqual(json.loads(result.stdout), {"injectSteps": []})

    def test_empty_stdin_emits_nothing_under_full_delegation_default(self):
        fd_profiles = scratch / "fd-profiles"
        fd_profiles.mkdir(exist_ok=True)
        (fd_profiles / "profiles.json").write_text(json.dumps({
            "default": "fd",
            "profiles": {"fd": {}},
            "workflow": {"fd": {"orchestratorMode": "full-delegation"}},
        }))
        fd_env = dict(env, ODD_FLOW_HOME=str(fd_profiles))
        hook, = hooks["PreInvocation"]
        for stdin in ("", "not json", "[]", "null"):
            result = subprocess.run(
                shlex.split(hook["command"]), input=stdin, cwd=root, env=fd_env,
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            self.assertEqual(json.loads(result.stdout), {"injectSteps": []})


class PreToolUseCheck(unittest.TestCase):
    def require_symlinks(self):
        if symlink_skip:
            print(f"SKIP {self._testMethodName}: {symlink_skip}", flush=True)
            self.skipTest(symlink_skip)

    def check(self, name, args, decision="allow", *reason, conversation="parent", hook_env=env, **payload):
        entry, = hooks["PreToolUse"]
        self.assertIn("matcher", entry)
        hook, = entry["hooks"]
        self.assertEqual(shlex.split(hook["command"]),
                         ["python3", "-I", "./scripts/pre-tool-use.py", "--runtime", "antigravity"])
        output = run_hook(hook["command"], {
            "toolCall": {"id": "call-1", "name": name, "args": args}, "conversationId": conversation,
            "cwd": str(workspace / "src"), "workspacePaths": [str(workspace)],
            "hookEventName": "PreToolUse"} | payload, hook_env=hook_env)
        self.assertEqual(output["decision"], decision)
        if decision == "allow":
            self.assertNotIn("reason", output)
        else:
            self.assertTrue(output["reason"].startswith("odd-flow: "))
            for part in reason:
                self.assertIn(part, output["reason"])

    def test_tool_matcher_covers_guarded_tools(self):
        import re
        entry, = hooks["PreToolUse"]
        for tool in ("write_file", "edit_file", "write_to_file", "replace_file_content",
                     "multi_replace_file_content", "run_command", "invoke_subagent", "call_mcp_tool"):
            self.assertRegex(tool, entry["matcher"])

    def test_closed_parent_paths(self):
        outside = str(temp / "x.txt")
        edit_tools = (
            ("write_file", "Path", "TargetFile"),
            ("edit_file", "Path", "TargetFile"),
            ("write_to_file", "TargetFile", "Path"),
            ("replace_file_content", "TargetFile", "Path"),
            ("multi_replace_file_content", "TargetFile", "Path"),
        )
        for tool, field, other_field in edit_tools:
            with self.subTest(tool=tool):
                self.check(tool, {field: "../odd/tasks/new.md"})
                self.check(tool, {field: "code.py"}, "deny", "bounded writer")
                self.check(tool, {field: outside})
                self.check(tool, {field: "code.py", other_field: outside}, "deny", "bounded writer")
                self.check(tool, {other_field: "code.py"})
        self.check("edit_file", {"Path": "code.py"}, "deny", cwd=None)
        self.check("write_file", {})
        external = "/odd-flow-fixture-external/denied.txt"
        self.check("write_file", {"Path": external}, "force_ask", "named the file", "exact diff")

    def test_closed_parent_symlink_paths(self):
        self.require_symlinks()
        (workspace / "src/link.md").symlink_to(workspace / "src/code.py")
        (workspace / "odd/tasks/link.md").symlink_to(workspace / "src/code.py")
        self.check("write_file", {"Path": "link.md"}, "deny")
        self.check("write_file", {"Path": "../odd/tasks/link.md"}, "deny")

    def conversation_scratch(self):
        app = scratch / "app/.gemini"
        brain = app / "antigravity-cli/brain"
        covering = [Path(path).resolve() for path in (temp, "/tmp", "/private/tmp")]
        if any(brain.resolve().is_relative_to(path) for path in covering):
            self.skipTest("the fixture sits under a system temp root")
        artifact = brain / "parent"
        for directory in (artifact / "scratch", artifact / ".system_generated/logs",
                          brain / "other/scratch", app / "outside", app / "deep/a/b"):
            directory.mkdir(parents=True, exist_ok=True)
        return app, brain, artifact

    def test_conversation_scratch_allowed(self):
        _, _, artifact = self.conversation_scratch()
        for tool, field in (("write_file", "Path"), ("write_to_file", "TargetFile")):
            for target in ("new.txt", "nested/dir/new.txt"):
                with self.subTest(tool=tool, target=target):
                    self.check(tool, {field: str(artifact / "scratch" / target)},
                               artifactDirectoryPath=str(artifact))

    def test_outside_conversation_scratch_asks(self):
        app, brain, artifact = self.conversation_scratch()
        targets = (
            brain / "other/scratch/x.txt",
            artifact / "x.txt",
            artifact / ".system_generated/logs/transcript.jsonl",
            app / "settings.json",
            artifact / "scratch-other/x.txt",
            str(artifact / "scratch") + "/../x.txt",
        )
        for target in targets:
            for tool, field in (("write_file", "Path"), ("write_to_file", "TargetFile")):
                with self.subTest(tool=tool, target=str(target)):
                    self.check(tool, {field: str(target)}, "force_ask", "named the file",
                               artifactDirectoryPath=str(artifact))

    def test_scratch_links_that_leave_scratch_ask(self):
        self.require_symlinks()
        app, brain, artifact = self.conversation_scratch()
        scratch_dir = artifact / "scratch"
        (scratch_dir / "out").symlink_to(app / "outside")
        (scratch_dir / "sub").mkdir(exist_ok=True)
        (scratch_dir / "sub/d").mkdir(exist_ok=True)
        (scratch_dir / "lnk").symlink_to(scratch_dir / "sub/d")
        linked = brain / "linked/parent"
        linked.mkdir(parents=True, exist_ok=True)
        (linked / "scratch").symlink_to(app / "outside")
        cases = (
            (artifact, f"{scratch_dir}/out/x.txt"),
            (artifact, f"{scratch_dir}/lnk/../../x.txt"),
            (linked, f"{linked}/scratch/x.txt"),
        )
        for artifact_path, target in cases:
            with self.subTest(target=target):
                self.check("write_file", {"Path": target}, "force_ask", "named the file",
                           artifactDirectoryPath=str(artifact_path))

    def test_scratch_link_to_workspace_denied(self):
        self.require_symlinks()
        _, _, artifact = self.conversation_scratch()
        (artifact / "scratch/ws").symlink_to(workspace / "src/code.py")
        self.check("write_file", {"Path": str(artifact / "scratch/ws")}, "deny",
                   artifactDirectoryPath=str(artifact))

    def test_artifact_directory_must_name_the_conversation(self):
        _, brain, artifact = self.conversation_scratch()
        target = str(artifact / "scratch/new.txt")
        self.check("write_file", {"Path": target}, "force_ask", "named the file")
        self.check("write_file", {"Path": target}, "force_ask", "named the file",
                   artifactDirectoryPath=str(brain / "other"))
        self.check("write_file", {"Path": target}, "force_ask", "named the file", artifactDirectoryPath="")
        self.check("write_file", {"Path": str(brain / "other/scratch/new.txt")}, "force_ask", "named the file",
                   artifactDirectoryPath=str(brain / "other"))
        self.check("write_file", {"Path": target}, "force_ask", "named the file",
                   artifactDirectoryPath=os.path.relpath(artifact, root.resolve()))

    def test_malformed_artifact_directory_keeps_workspace_denial(self):
        for value in ("a\0b", "/a\0b", 7, ["x"], "relative/parent"):
            with self.subTest(value=value):
                self.check("write_file", {"Path": "code.py"}, "deny", "bounded writer",
                           artifactDirectoryPath=value)

    def test_git_workspace_path_without_cwd_uses_git_top_level(self):
        entry, = hooks["PreToolUse"]
        hook, = entry["hooks"]
        for path, decision in (("../README.md", "deny"), ("../odd/tasks/x.md", "allow")):
            with self.subTest(path=path):
                output = run_hook(hook["command"], {
                    "toolCall": {"name": "write_file", "args": {"Path": path}},
                    "conversationId": "parent", "workspacePaths": [str(workspace / "src")],
                    "hookEventName": "PreToolUse",
                })
                self.assertEqual(output["decision"], decision)

    def test_non_git_workspace_root_is_separate_from_relative_edit_base(self):
        project = scratch / "non-git"
        nested = project / "src"
        nested.mkdir(parents=True)
        for path, decision in (("../README.md", "deny"),
                               ("../odd/tasks/new.md", "allow"),
                               ("odd/tasks/new.md", "deny")):
            with self.subTest(path=path):
                self.check("write_file", {"Path": path}, decision, cwd=str(nested),
                           workspacePaths=[str(workspace), str(project)])
        self.check("write_file", {"Path": "../README.md"}, "deny",
                   cwd=str(workspace / "src"), workspacePaths=[str(project)])
        self.check("write_file", {"Path": "README.md"}, "deny",
                   cwd=None, workspacePaths=[str(project)])
        elsewhere = scratch / "elsewhere"
        elsewhere.mkdir()
        self.check("write_file", {"Path": str(project / "README.md")}, "deny",
                   cwd=str(elsewhere), workspacePaths=[str(project), str(workspace)])

    def test_edit_allowed_when_worker_classification_fails(self):
        isolated = scratch / "broken-hooks"
        isolated.mkdir()
        hook_copy = isolated / "pre-tool-use.py"
        shutil.copyfile(root / "scripts/pre-tool-use.py", hook_copy)
        command = shlex.join([sys.executable, "-I", str(hook_copy), "--runtime", "antigravity"])
        payload = {"conversationId": "parent", "cwd": str(workspace),
                   "toolCall": {"name": "write_file", "args": {"Path": "README.md"}}}
        for failure in ("missing helper", "worker marker exception"):
            with self.subTest(failure=failure):
                if failure == "worker marker exception":
                    (isolated / "prompt-submit.py").write_text(
                        "def is_worker_session(session):\n    raise OSError('broken marker')\n")
                output = run_hook(command, payload)
                self.assertEqual(output, {"decision": "allow"})
        unrelated = payload | {"toolCall": {"name": "run_command", "args": {"CommandLine": "printf x"}}}
        self.assertEqual(run_hook(command, unrelated), {"decision": "allow"})

    def test_workspace_symlink_to_external_and_temp_denied(self):
        self.require_symlinks()
        (workspace / "src/link_tmp.txt").symlink_to(temp / "x.txt")
        (workspace / "src/link_ext.txt").symlink_to("/odd-flow-fixture-external/denied.txt")
        (workspace / "odd/tasks/link_ext.md").symlink_to("/odd-flow-fixture-external/denied.txt")
        self.check("write_file", {"Path": "link_tmp.txt"}, "deny")
        self.check("write_file", {"Path": "link_ext.txt"}, "deny")
        self.check("write_file", {"Path": "../odd/tasks/link_ext.md"}, "force_ask", "named the file", "exact diff")

    def test_worker_organic_and_unresolved_mode(self):
        self.check("write_file", {"Path": "code.py"}, conversation="organic-session")
        marker_hook, = hooks["PreInvocation"]
        run_hook(marker_hook["command"], {"conversationId": "worker",
                 "lastUserInput": "# Role: write", "invocationNum": 0})
        self.check("write_file", {"Path": "code.py"}, conversation="worker")
        if os.name == "nt":
            broken_profiles = scratch / "invalid-profiles"
            broken_profiles.mkdir()
            (broken_profiles / "profiles.json").write_text("not JSON")
        else:
            broken_profiles = scratch / "missing" / "file"
            broken_profiles.parent.write_text("not a directory")
        broken = dict(env, ODD_FLOW_HOME=str(broken_profiles))
        entry, = hooks["PreToolUse"]
        hook, = entry["hooks"]
        output = run_hook(hook["command"], {
            "toolCall": {"id": "c", "name": "write_file", "args": {"Path": "code.py"}},
            "conversationId": "unresolved", "cwd": str(workspace)}, broken)
        self.assertEqual(output["decision"], "allow")

    def test_writer_launch_admission_in_both_modes(self):
        for conversation in ("parent", "organic-session"):
            with self.subTest(conversation=conversation):
                self.check("run_command", {"CommandLine": "orca orchestration task-create --spec-file invalid.md"},
                           "deny", "invalid.md", "../bad", conversation=conversation)
                self.check("run_command", {"CommandLine": "orca orchestration task-create --spec-file valid.md"},
                           conversation=conversation)
                self.check("run_command", {"CommandLine": f"orca orchestration worker-start --spec {shlex.quote(writer)}"},
                           conversation=conversation)
                self.check("invoke_subagent", {"Prompt": writer}, "deny", "Allowed edit surfaces",
                           conversation=conversation)
                self.check("invoke_subagent", {"Prompt": valid}, conversation=conversation)
        self.check("run_command", {"CommandLine": "printf x > code.py"})
        self.check("invoke_subagent", {"Prompt": "# Role: explore"})

    def test_delegated_writer_task_in_both_modes(self):
        def args(arguments, server="t3-code", tool="delegate_task"):
            return {"ServerName": server, "ToolName": tool, "Arguments": arguments}

        for conversation in ("parent", "organic-session"):
            with self.subTest(conversation=conversation):
                self.check("call_mcp_tool", args({"task": writer}), "deny", "missing ## Allowed edit surfaces",
                           conversation=conversation)
                self.check("call_mcp_tool", args({"task": invalid}), "deny", "../bad", conversation=conversation)
                self.check("call_mcp_tool", args({"task": valid}), conversation=conversation)
                self.check("call_mcp_tool", args({"task": "# Role: explore", "role": "write"}),
                           conversation=conversation)
                for arguments in ({}, {"task": [writer]}, None, writer):
                    self.check("call_mcp_tool", args(arguments), conversation=conversation)
                self.check("call_mcp_tool", args({"task": writer}, server="other"), conversation=conversation)
                self.check("call_mcp_tool", args({"task": writer}, tool="t3_thread_send"),
                           conversation=conversation)
                self.check("call_mcp_tool", {}, conversation=conversation)

    def test_agy_1522_native_subagent_and_main_session_edits(self):
        root_id = "d0591434-2bba-4119-986c-9fdebb40ca8d"
        sub_id = "3281d844-7be5-4622-a3f9-eda9fd68c4df"
        full_env = env | {"ODD_ORCHESTRATOR_MODE": "full-delegation"}
        multi_edit_args = {
            "Edits": [
                {"Replacement": "LINE ONE", "Target": "line one"},
                {"Replacement": "LINE THREE", "Target": "line three"},
            ],
            "Path": str(workspace / "sample.txt"),
        }
        extra = {"lastUserInput": "", "modelName": "gemini-4-hydrogen-low", "stepIdx": 4}

        # Recorded agy 1.5.22 main session (rootConversationId == conversationId, no agent_id).
        self.check("edit_file", multi_edit_args, "allow", conversation=root_id,
                   rootConversationId=root_id, cwd=str(workspace), **extra)
        self.check("edit_file", multi_edit_args, "deny", "bounded writer", conversation=root_id,
                   hook_env=full_env, rootConversationId=root_id, cwd=str(workspace), **extra)
        self.check("write_file", {"Path": ".agents/hooks.json"}, "allow", conversation=root_id,
                   rootConversationId=root_id, cwd=str(workspace))
        self.check("write_file", {"Path": ".agents/hooks.json"}, "deny", "bounded writer",
                   conversation=root_id, hook_env=full_env, rootConversationId=root_id, cwd=str(workspace))

        # Recorded agy 1.5.22 native subagent (rootConversationId != conversationId, no agent_id).
        for mode_env in (env, full_env):
            self.check("write_file", {"Path": str(workspace / "sub.txt"), "Content": "hello", "Overwrite": True},
                       "allow", conversation=sub_id, hook_env=mode_env,
                       rootConversationId=root_id, cwd=str(workspace), **extra)
            self.check("edit_file", multi_edit_args, "allow", conversation=sub_id, hook_env=mode_env,
                       rootConversationId=root_id, cwd=str(workspace), **extra)

        # Fallback and main-session-never-subagent invariants.
        self.check("write_file", {"Path": "code.py"}, "allow", conversation="agy-empty-root",
                   hook_env=full_env, rootConversationId="", agent_id="child")
        self.check("write_file", {"Path": "code.py"}, "deny", "bounded writer",
                   conversation=root_id, hook_env=full_env, rootConversationId=root_id, agent_id="child")

    def test_nul_byte_target_allows_before_path_resolution(self):
        fixture = scratch / "win-resolve-fixture.py"
        fixture.write_text(
            "import json, os, pathlib, runpy, sys\n"
            "from unittest.mock import patch\n\n"
            "script, log_path = sys.argv[1:]\n"
            "sys.argv[1:] = ['--runtime', 'antigravity']\n"
            "real_resolve = pathlib.Path.resolve\n"
            "calls = []\n\n"
            "def win_resolve(self, *args, **kwargs):\n"
            "    calls.append(str(self))\n"
            "    if '\\0' in str(self):\n"
            "        return pathlib.Path(os.path.abspath(self))\n"
            "    return real_resolve(self, *args, **kwargs)\n\n"
            "try:\n"
            "    with patch.object(pathlib.Path, 'resolve', win_resolve):\n"
            "        runpy.run_path(script, run_name='__main__')\n"
            "finally:\n"
            "    pathlib.Path(log_path).write_text(json.dumps(calls), encoding='utf-8')\n",
            encoding="utf-8",
        )

        def run_fixture(tool, field, target):
            resolve_log = scratch / f"resolve-{tool}.json"
            if resolve_log.exists():
                resolve_log.unlink()
            payload = {
                "toolCall": {"id": "call-1", "name": tool, "args": {field: target}},
                "conversationId": "parent",
                "cwd": str(workspace / "src"),
                "workspacePaths": [str(workspace)],
                "hookEventName": "PreToolUse",
            }
            result = subprocess.run(
                [sys.executable, "-I", str(fixture), str(root / "scripts/pre-tool-use.py"), str(resolve_log)],
                input=json.dumps(payload),
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual((result.returncode, result.stderr), (0, ""), result)
            return json.loads(result.stdout), json.loads(resolve_log.read_text(encoding="utf-8"))

        for tool, field in (("write_file", "Path"), ("replace_file_content", "TargetFile")):
            with self.subTest(unpatched=tool):
                self.check(tool, {field: "bad\0path"})
            with self.subTest(windows_semantics=tool):
                output, calls = run_fixture(tool, field, "bad\0path")
                self.assertEqual(output, {"decision": "allow"})
                self.assertTrue(any("\0" not in call for call in calls), calls)
                self.assertEqual([call for call in calls if "\0" in call], [])
            with self.subTest(deny_control=tool):
                output, calls = run_fixture(tool, field, "code.py")
                self.assertEqual(output["decision"], "deny", output)
                self.assertIn(str(workspace / "src/code.py"), calls)

    def check_isolated(self, name, args, decision="allow", *reason, hook_env=env, omit_cwd=False, **payload):
        full_payload = {
            "toolCall": {"id": "call-1", "name": name, "args": args},
            "conversationId": "parent",
            "workspacePaths": [str(workspace)],
            "hookEventName": "PreToolUse",
            **payload,
        }
        if not omit_cwd and "cwd" not in full_payload:
            full_payload["cwd"] = str(workspace / "src")
        output = run_pretooluse_isolated_temp(full_payload, hook_env=hook_env)
        self.assertEqual(output["decision"], decision, output)
        if decision == "allow":
            self.assertNotIn("reason", output)
        else:
            self.assertTrue(output["reason"].startswith("odd-flow: "), output)
            for part in reason:
                self.assertIn(part, output["reason"])

    def test_multiroot_with_orca_scratch_without_cwd(self):
        orca_scratch = scratch / "orca-scratch-ag"
        orca_scratch.mkdir(exist_ok=True)
        repo2 = scratch / "repo2"
        (repo2 / "src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(repo2)], env=env, check=True)
        scratch_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_scratch))
        ws_paths = [str(orca_scratch), str(workspace), str(repo2)]
        self.check_isolated("write_file", {"Path": str(workspace / "src/x.py")}, "deny",
                            "bounded writer", hook_env=scratch_env, omit_cwd=True, workspacePaths=ws_paths)
        self.check_isolated("write_file", {"Path": str(workspace / "odd/tasks/t.md")}, "allow",
                            hook_env=scratch_env, omit_cwd=True, workspacePaths=ws_paths)
        self.check_isolated("write_file", {"Path": str(repo2 / "src/y.py")}, "deny",
                            "bounded writer", hook_env=scratch_env, omit_cwd=True, workspacePaths=ws_paths)
        self.check_isolated("write_file", {"Path": "src/x.py"}, "deny",
                            "bounded writer", hook_env=scratch_env, omit_cwd=True, workspacePaths=ws_paths)
        self.check_isolated("write_file", {"Path": str(orca_scratch / "notes.md")}, "allow",
                            hook_env=scratch_env, omit_cwd=True, workspacePaths=ws_paths)

    def test_orca_chat_scratch_dir(self):
        orca_scratch = scratch / "orca-scratch-ag2"
        (orca_scratch / "sub").mkdir(parents=True, exist_ok=True)
        scratch_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_scratch))
        self.check_isolated("write_file", {"Path": str(orca_scratch / "notes.md")}, "allow",
                            hook_env=scratch_env)
        self.check_isolated("write_file", {"Path": str(orca_scratch / "sub/../notes.md")}, "force_ask",
                            "named the file", "exact diff", hook_env=scratch_env)
        self.check_isolated("write_file", {"Path": str(orca_scratch / "notes.md")}, "force_ask",
                            "named the file", "exact diff",
                            hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR="orca-scratch-ag2"))
        self.check_isolated("write_file", {"Path": str(orca_scratch / "notes.md")}, "force_ask",
                            "named the file", "exact diff",
                            hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=f"{orca_scratch}/../{orca_scratch.name}"))
        self.check_isolated("write_file", {"Path": str(workspace / "src/x.py")}, "deny",
                            "bounded writer", hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(scratch)))
        cloned = orca_scratch / "cloned-repo"
        (cloned / "src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(cloned)], env=env, check=True)
        self.check_isolated("write_file", {"Path": str(cloned / "src/a.py")}, "deny",
                            "bounded writer", hook_env=scratch_env, cwd=str(cloned),
                            workspacePaths=[str(cloned)])
        if not symlink_skip:
            orca_link = scratch / "orca-scratch-ag-link"
            orca_link.symlink_to(orca_scratch, target_is_directory=True)
            (orca_scratch / "repo_link.py").symlink_to(workspace / "src/code.py")
            self.check_isolated("write_file", {"Path": str(orca_link / "notes.md")}, "force_ask",
                                "named the file", "exact diff",
                                hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_link)))
            self.check_isolated("write_file", {"Path": str(orca_scratch / "repo_link.py")}, "deny",
                                "bounded writer", hook_env=scratch_env)

    def test_nested_roots_and_bad_workspace_entries(self):
        parent_dir = scratch / "parent-folder"
        inner_repo = parent_dir / "inner-repo"
        (inner_repo / "odd/tasks").mkdir(parents=True, exist_ok=True)
        (inner_repo / "src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(inner_repo)], env=env, check=True)
        ws_paths = [str(parent_dir), str(inner_repo)]
        self.check("write_file", {"Path": str(inner_repo / "odd/tasks/t.md")}, "allow",
                   workspacePaths=ws_paths)
        self.check("write_file", {"Path": str(inner_repo / "src/x.py")}, "deny",
                   "bounded writer", workspacePaths=ws_paths)
        self.check("write_file", {"Path": str(parent_dir / "outer.py")}, "deny",
                   "bounded writer", workspacePaths=ws_paths)
        self.check_isolated("write_file", {"Path": str(workspace / "src/x.py")}, "deny",
                            "bounded writer", omit_cwd=True,
                            workspacePaths=[123, "relative/path", str(scratch / "missing"), str(workspace)])
        if os.name != "nt" and os.geteuid() != 0:
            locked = scratch / "locked-root"
            locked.mkdir(exist_ok=True)
            locked.chmod(0o000)
            try:
                self.check_isolated("write_file", {"Path": str(workspace / "src/x.py")}, "deny",
                                    "bounded writer", omit_cwd=True,
                                    workspacePaths=[str(locked), str(workspace)])
            finally:
                locked.chmod(0o700)

    def fake_git_env(self, name, body=None, base_env=env):
        bin_dir = scratch / name; bin_dir.mkdir(exist_ok=True)
        if body is None:
            py3 = bin_dir / ("python3.exe" if os.name == "nt" else "python3")
            if not py3.exists(): (shutil.copy2 if symlink_skip else os.symlink)(sys.executable, py3)
            return dict(base_env, PATH=str(bin_dir))
        script = bin_dir / "git"; script.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8"); script.chmod(0o755)
        return dict(base_env, PATH=f"{bin_dir}{os.pathsep}{base_env['PATH']}")

    def test_multiroot_denied_target_survives_later_resolution_error(self):
        other_ws = scratch / "other-ws"; other_ws.mkdir(exist_ok=True)
        runner = ("import pathlib, runpy, sys; from unittest.mock import patch\n"
                  "s, d = sys.argv[1:]; sys.argv = [s, '--runtime', 'antigravity']; orig = pathlib.Path.resolve\n"
                  "def flaky(p, *a, **kw):\n"
                  "    if pathlib.Path(d) in p.parents: raise RuntimeError('boom')\n"
                  "    return orig(p, *a, **kw)\n"
                  "with patch.object(pathlib.Path, 'resolve', flaky): runpy.run_path(s, run_name='__main__')\n")
        def run_flaky(path_arg):
            p = {"toolCall": {"id": "call-1", "name": "write_file", "args": {"Path": path_arg}},
                 "conversationId": "parent", "workspacePaths": [str(workspace), str(other_ws)], "hookEventName": "PreToolUse"}
            res = subprocess.run([sys.executable, "-I", "-c", runner, str(root / "scripts/pre-tool-use.py"), str(other_ws)],
                                 input=json.dumps(p), cwd=root, env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual((res.returncode, res.stderr), (0, ""), res)
            return json.loads(res.stdout)
        denied = run_flaky("src/x.py")
        self.assertEqual((denied["decision"], "bounded writer" in denied["reason"]), ("deny", True))
        self.assertEqual(run_flaky("odd/tasks/t.md"), {"decision": "allow"})
        if not symlink_skip:
            ext_link = workspace / "odd/tasks/err_ext.md"
            if not ext_link.is_symlink(): ext_link.symlink_to("/odd-flow-fixture-external/denied.txt")
            self.assertEqual(run_flaky("odd/tasks/err_ext.md"), {"decision": "allow"})

    def test_scratch_clone_stays_guarded_on_git_lookup_failures(self):
        orca_scratch = scratch / "orca-scratch-git-fail"; cloned, plain = orca_scratch / "cloned", orca_scratch / "plain"
        (cloned / "src").mkdir(parents=True, exist_ok=True); plain.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(cloned)], env=env, check=True)
        s_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(orca_scratch))
        exit_128_env = self.fake_git_env("git-128", "exit 128", s_env)
        for label, h_env in (("missing", self.fake_git_env("empty-bin", None, s_env)), ("exit128", exit_128_env),
                             ("bad_utf8", self.fake_git_env("git-bad-utf8", "printf '\\377\\n'", s_env)),
                             ("timeout", self.fake_git_env("git-timeout", "exec sleep 3", s_env))):
            with self.subTest(failure=label):
                self.check_isolated("write_file", {"Path": "src/a.py"}, "deny", "bounded writer",
                                    hook_env=h_env, cwd=str(cloned), workspacePaths=[str(cloned)])
        self.check_isolated("write_file", {"Path": str(plain / "notes.md")}, "allow",
                            hook_env=exit_128_env, omit_cwd=True, workspacePaths=[str(plain), str(workspace)])
        d1, d2 = scratch / "slow-d1", scratch / "slow-d2"; d1.mkdir(exist_ok=True); d2.mkdir(exist_ok=True)
        exhaust_env = self.fake_git_env(
            "git-exhaust", f'if [ "$2" = "{d1}" ] || [ "$2" = "{d2}" ]; then exec sleep 3; fi\nexec "{shutil.which("git", path=env["PATH"])}" "$@"', s_env)
        self.check_isolated("write_file", {"Path": str(cloned / "src/a.py")}, "deny", "bounded writer",
                            hook_env=exhaust_env, cwd=str(d1), workspacePaths=[str(d2), str(cloned)])

    def test_timed_out_nested_folder_does_not_create_tasks_exemption(self):
        module = workspace / "module"; (module / "odd/tasks").mkdir(parents=True, exist_ok=True)
        for label, action in (("exit128", "exit 128"), ("timeout", "exec sleep 3")):
            with self.subTest(failure=label):
                h_env = self.fake_git_env(f"git-mod-{label}", f'if [ "$2" = "{module}" ]; then {action}; fi\nexec "{shutil.which("git", path=env["PATH"])}" "$@"')
                self.check("write_file", {"Path": "module/odd/tasks/x.md"}, "deny", "bounded writer",
                           hook_env=h_env, cwd=str(workspace), workspacePaths=[str(module)])

    def test_non_string_or_empty_cwd_still_enforces_workspace_paths(self):
        external = "/odd-flow-fixture-external/denied.txt"
        for bad_cwd in (False, 0, True, 123, [], {}, ""):
            with self.subTest(cwd=bad_cwd):
                self.check("write_file", {"Path": str(workspace / "src/code.py")}, "deny",
                           "bounded writer", cwd=bad_cwd)
                self.check("write_file", {"Path": "src/code.py"}, "deny",
                           "bounded writer", cwd=bad_cwd)
                self.check("write_file", {"Path": "odd/tasks/new.md"}, "allow", cwd=bad_cwd)
                self.check("write_file", {"Path": external}, "force_ask",
                           "named the file", "exact diff", cwd=bad_cwd)
        self.check("write_file", {"Path": str(workspace / "src/code.py")}, "allow", cwd="bad\0cwd")

    def test_scratch_at_or_above_repo_root_is_rejected(self):
        self.check_isolated("write_file", {"Path": str(workspace / "src/code.py")}, "deny",
                            "bounded writer", hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(workspace)),
                            cwd=str(workspace))
        parent_dir = scratch / "ag-scratch-parent"
        (parent_dir / "inner-repo/src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(parent_dir / "inner-repo")], env=env, check=True)
        self.check_isolated("write_file", {"Path": str(parent_dir / "notes.md")}, "force_ask",
                            "named the file", "exact diff",
                            hook_env=dict(env, ORCA_CHAT_SCRATCH_DIR=str(parent_dir)),
                            omit_cwd=True, workspacePaths=[str(parent_dir / "inner-repo")])

        artifact = scratch / "ag-scratch-repo/brain/parent"
        ag_scratch = artifact / "scratch"
        (ag_scratch / "src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(ag_scratch)], env=env, check=True)
        self.check_isolated("write_file", {"Path": str(ag_scratch / "src/code.py")}, "deny",
                            "bounded writer", cwd=str(ag_scratch), workspacePaths=[str(ag_scratch)],
                            artifactDirectoryPath=str(artifact))

        repo_with_scratch = scratch / "repo-containing-scratch"
        nested_ag = repo_with_scratch / "brain/parent"
        (nested_ag / "scratch/sub").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(repo_with_scratch)], env=env, check=True)
        self.check_isolated("write_file", {"Path": str(nested_ag / "scratch/sub/notes.md")}, "allow",
                            cwd=str(nested_ag / "scratch/sub"), workspacePaths=[str(nested_ag / "scratch")],
                            artifactDirectoryPath=str(nested_ag))

    def test_large_workspace_paths_avoids_quadratic_samefile(self):
        import importlib.util
        from unittest.mock import patch

        spec = importlib.util.spec_from_file_location("pre_tool_use_ag", root / "scripts/pre-tool-use.py")
        mod = importlib.util.module_from_spec(spec)
        orig_argv = sys.argv[:]
        sys.argv = [str(root / "scripts/pre-tool-use.py"), "--runtime", "antigravity"]
        try:
            spec.loader.exec_module(mod)
        finally:
            sys.argv = orig_argv

        many_dir = scratch / "many-ws"
        many_dir.mkdir(exist_ok=True)
        subdirs = []
        for idx in range(150):
            sub = many_dir / f"s{idx}"
            sub.mkdir(exist_ok=True)
            subdirs.append(str(sub))
        ws_paths = [str(workspace)] * 150 + subdirs

        calls = 0
        real_samefile = Path.samefile

        def count_samefile(self, other, *args, **kwargs):
            nonlocal calls
            calls += 1
            return real_samefile(self, other, *args, **kwargs)

        with patch.object(Path, "samefile", count_samefile):
            roots, _scratch = mod.workspace_roots(workspace, ws_paths, ())
        self.assertEqual(len(roots), 151)
        self.assertLess(calls, 200)

    def test_equal_depth_conversation_scratch_symlink_asks(self):
        self.require_symlinks()
        brain = scratch / "symlink-brain"
        parent_art = brain / "parent"
        other_scratch = brain / "other/scratch"
        parent_art.mkdir(parents=True, exist_ok=True)
        other_scratch.mkdir(parents=True, exist_ok=True)
        (parent_art / "scratch").symlink_to(other_scratch, target_is_directory=True)
        for target in (other_scratch / "x.txt", parent_art / "scratch/x.txt"):
            with self.subTest(target=str(target)):
                self.check_isolated("write_file", {"Path": str(target)}, "force_ask",
                                    "named the file", "exact diff",
                                    artifactDirectoryPath=str(parent_art))

    def test_scratch_repo_cwd_keeps_guard_when_sibling_repo_discards_scratch(self):
        s_dir = scratch / "orca-scratch-partial-fail"
        repo_a, repo_b = s_dir / "repo-a", s_dir / "repo-b"
        (repo_a / "src").mkdir(parents=True, exist_ok=True)
        (repo_b / "src").mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", str(repo_a)], env=env, check=True)
        subprocess.run(["git", "init", "-q", str(repo_b)], env=env, check=True)
        s_env = dict(env, ORCA_CHAT_SCRATCH_DIR=str(s_dir))
        real_git = shutil.which("git", path=env["PATH"])
        for label, action in (("exit128", "exit 128"), ("timeout", "exec sleep 3")):
            with self.subTest(failure=label):
                h_env = self.fake_git_env(
                    f"git-partial-{label}",
                    f'if [ "$2" = "{repo_a}" ]; then {action}; fi\nexec "{real_git}" "$@"',
                    s_env,
                )
                self.check_isolated("write_file", {"Path": str(repo_a / "src/a.py")}, "deny",
                                    "bounded writer", hook_env=h_env,
                                    cwd=str(repo_a), workspacePaths=[str(repo_b)])


unittest.main(verbosity=2)
PY
