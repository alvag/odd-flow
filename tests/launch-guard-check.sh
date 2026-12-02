#!/usr/bin/env bash
set -eu
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$ROOT" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

root, scratch = (Path(value).resolve() for value in sys.argv[1:])
sys.argv[1:] = []
script = root / "scripts/pre-tool-use.py"
env = dict(
    os.environ,
    HOME=str(scratch),
    USERPROFILE=str(scratch),
    XDG_CONFIG_HOME=str(scratch),
    ODD_FLOW_HOME=str(scratch),
    CLAUDE_PLUGIN_ROOT=str(root),
    PLUGIN_ROOT=str(root),
)

valid = "# Role: write\n\n## Allowed edit surfaces\nsrc/code.py\n"
bad = "# Role: write\n\n## Allowed edit surfaces\n../bad\n"
missing_heading = "# Role: write\n\nDo the work.\n"
explore = "# Role: explore\n\nInspect the repo.\n"

(scratch / "valid.md").write_text(valid, encoding="utf-8")
(scratch / "valid spec.md").write_text(valid, encoding="utf-8")
(scratch / "bad.md").write_text(bad, encoding="utf-8")
(scratch / "bad spec.md").write_text(bad, encoding="utf-8")
(scratch / "missing-heading.md").write_text(missing_heading, encoding="utf-8")
(scratch / "explore.md").write_text(explore, encoding="utf-8")
(scratch / "dir").mkdir()

SHELL_RUNTIMES = (
    {"runtime": "claude", "tool": "Bash"},
    {"runtime": "claude", "tool": "PowerShell"},
    {"runtime": "codex", "tool": "Bash"},
    {"runtime": "antigravity", "tool": "run_command"},
)


class LaunchGuardCheck(unittest.TestCase):
    def decision(
        self,
        command=None,
        *,
        prompt=None,
        runtime="claude",
        tool="Bash",
        hook_env=env,
        cwd=scratch,
        session_id=None,
    ):
        payload = {"cwd": str(cwd)}
        if session_id is not None and runtime != "antigravity":
            payload["session_id"] = session_id
        if runtime == "antigravity":
            if tool == "invoke_subagent":
                payload["toolCall"] = {"name": "invoke_subagent", "args": {"Prompt": prompt}}
            else:
                payload["toolCall"] = {"name": "run_command", "args": {"CommandLine": command}}
        elif tool == "spawn_agent":
            payload.update(tool_name="spawn_agent", tool_input={"message": prompt})
        elif tool in ("Agent", "Task"):
            payload.update(tool_name=tool, tool_input={"prompt": prompt})
        else:
            payload.update(tool_name=tool, tool_input={"command": command})
        runtime_args = [] if runtime == "claude" else ["--runtime", runtime]
        result = subprocess.run(
            [sys.executable, "-I", str(script), *runtime_args],
            input=json.dumps(payload),
            cwd=scratch,
            env=hook_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual((result.returncode, result.stderr), (0, ""), result)
        if runtime == "antigravity":
            return json.loads(result.stdout)
        if not result.stdout:
            return {"decision": "allow"}
        output = json.loads(result.stdout)["hookSpecificOutput"]
        return {"decision": output["permissionDecision"], "reason": output["permissionDecisionReason"]}

    def deny(self, *hints, **kwargs):
        output = self.decision(**kwargs)
        self.assertEqual(output["decision"], "deny", output)
        for hint in hints:
            self.assertIn(hint, output["reason"])

    def allow(self, **kwargs):
        self.assertEqual(self.decision(**kwargs), {"decision": "allow"})

    def test_literal_bad_writer_spec_file_denies(self):
        for target, name in (
            ("bad.md", "bad.md"),
            ("'bad spec.md'", "bad spec.md"),
            ('"bad spec.md"', "bad spec.md"),
            ("missing-heading.md", "missing-heading.md"),
        ):
            for verb in ("task-create", "worker-start"):
                for sep in (" ", "="):
                    cmd = f"orca orchestration {verb} --environment local --spec-file{sep}{target}"
                    for opts in SHELL_RUNTIMES:
                        with self.subTest(cmd=cmd, **opts):
                            self.deny(name, command=cmd, **opts)
        for opts in SHELL_RUNTIMES:
            with self.subTest(prefix="path", **opts):
                self.deny("bad.md", "../bad", command="/usr/local/bin/orca orchestration worker-start --spec-file bad.md", **opts)

    def test_literal_good_and_non_writer_spec_files_allow(self):
        for target in ("valid.md", "'valid spec.md'", '"valid spec.md"', "explore.md"):
            for verb in ("task-create", "worker-start"):
                for sep in (" ", "="):
                    cmd = f"orca orchestration {verb} --spec-file{sep}{target} --json"
                    for opts in SHELL_RUNTIMES:
                        with self.subTest(cmd=cmd, **opts):
                            self.allow(command=cmd, **opts)

    def test_non_literal_or_unclear_commands_allow(self):
        commands = (
            "orca orchestration task-create --spec-file $SPEC",
            'orca orchestration task-create --spec-file "$SPEC"',
            "orca orchestration task-create --spec-file ${SPEC}",
            "orca orchestration task-create --spec-file *.md",
            "orca orchestration task-create --spec-file 'specs/*.md'",
            "orca orchestration task-create --spec-file spec?.md",
            "orca orchestration task-create --spec-file ~/bad.md",
            "orca orchestration task-create --spec-file '%TEMP%\\bad.md'",
            'orca orchestration task-create --spec-file "$(echo bad.md)"',
            "orca orchestration task-create --spec-file `echo bad.md`",
            "ID=$(orca orchestration task-create --spec-file bad.md)",
            "ID=`orca orchestration task-create --spec-file bad.md`",
            "cat <<'EOF'\norca orchestration task-create --spec-file bad.md\nEOF",
            "bash <<EOF\norca orchestration worker-start --spec-file bad.md\nEOF",
            "orca orchestration task-create --spec-file missing.md",
            "orca orchestration task-create --spec-file dir",
            f"orca orchestration worker-start --spec '{bad.strip()}'",
            "orca orchestration worker-start --task task_123 --terminal term_1",
            "echo ok; orca orchestration task-create --spec-file bad.md",
            "cd sub && orca orchestration task-create --spec-file bad.md",
            "orca orchestration task-create --spec-file valid.md --spec-file bad.md",
            "orca orchestration task-create --spec-file 'unclosed",
            "git status",
            "orca orchestration check",
        )
        for cmd in commands:
            for opts in SHELL_RUNTIMES:
                with self.subTest(cmd=cmd, **opts):
                    self.allow(command=cmd, **opts)

    def test_agent_prompt_checks_writer_briefs(self):
        tools = (
            {"runtime": "claude", "tool": "Agent"},
            {"runtime": "claude", "tool": "Task"},
            {"runtime": "codex", "tool": "spawn_agent"},
            {"runtime": "antigravity", "tool": "invoke_subagent"},
        )
        for opts in tools:
            with self.subTest(case="bad", **opts):
                self.deny("../bad", prompt=bad, **opts)
            with self.subTest(case="missing-heading", **opts):
                self.deny("## Allowed edit surfaces", prompt=missing_heading, **opts)
            with self.subTest(case="good", **opts):
                self.allow(prompt=valid, **opts)
            with self.subTest(case="explore", **opts):
                self.allow(prompt=explore, **opts)

    def test_internal_error_fails_open(self):
        broken = dict(env, CLAUDE_PLUGIN_ROOT=str(scratch / "missing"), PLUGIN_ROOT=str(scratch / "missing"))
        self.allow(prompt=bad, runtime="claude", tool="Agent", hook_env=broken)
        self.allow(command="orca orchestration task-create --spec-file bad.md", runtime="claude", tool="Bash", hook_env=broken)

    def test_three_writer_launches_do_not_block_parent_commit(self):
        repo = scratch / "workspace"
        repo.mkdir(exist_ok=True)
        subprocess.run(["git", "init", "-q", str(repo)], env=env, check=True)
        parent_env = dict(
            env,
            CLAUDE_PLUGIN_DATA=str(scratch / "data"),
            CLAUDE_CODE_SESSION_ID="parent",
            ODD_ORCHESTRATOR_MODE="full-delegation",
        )
        for _ in range(3):
            self.allow(prompt=valid, runtime="claude", tool="Agent", cwd=repo, session_id="parent", hook_env=parent_env)
        self.allow(
            command="git commit -m x",
            runtime="claude",
            tool="Bash",
            cwd=repo,
            session_id="parent",
            hook_env=parent_env,
        )


unittest.main(verbosity=2)
PY
