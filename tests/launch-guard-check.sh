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
marker = f"# Role: write\n\nodd-flow-worker: write {'0' * 32}\n\n"

(scratch / "valid.md").write_text(valid, encoding="utf-8")
(scratch / "valid spec.md").write_text(valid, encoding="utf-8")
(scratch / "bad.md").write_text(bad, encoding="utf-8")
(scratch / "bad spec.md").write_text(bad, encoding="utf-8")
(scratch / "missing-heading.md").write_text(missing_heading, encoding="utf-8")
(scratch / "explore.md").write_text(explore, encoding="utf-8")
(scratch / "spec.md").write_text(bad, encoding="utf-8")
(scratch / "dir").mkdir()
(scratch / "x").mkdir()
(scratch / "x" / "spec.md").write_text(valid, encoding="utf-8")

SHELL_RUNTIMES = (
    {"runtime": "claude", "tool": "Bash"},
    {"runtime": "claude", "tool": "PowerShell"},
    {"runtime": "codex", "tool": "Bash"},
    {"runtime": "antigravity", "tool": "run_command"},
)

DELEGATE_RUNTIMES = (
    {"runtime": "claude", "tool": "mcp__t3-code__delegate_task"},
    {"runtime": "codex", "tool": "mcp__t3_code__delegate_task"},
    {"runtime": "codex", "tool": "mcp__t3_code_direct__delegate_task"},
    {"runtime": "antigravity", "tool": "call_mcp_tool"},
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
            elif tool == "call_mcp_tool":
                payload["toolCall"] = {"name": tool, "args": {
                    "ServerName": "t3-code", "ToolName": "delegate_task", "Arguments": {"task": prompt}}}
            else:
                payload["toolCall"] = {"name": "run_command", "args": {"CommandLine": command}}
        elif tool == "spawn_agent":
            payload.update(tool_name="spawn_agent", tool_input={"message": prompt})
        elif tool.endswith("__delegate_task"):
            payload.update(tool_name=tool, tool_input={"task": prompt, "role": "worker"})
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
            "cd sub && orca orchestration task-create --spec-file bad.md",
            "pushd sub && orca orchestration task-create --spec-file bad.md",
            "popd && orca orchestration task-create --spec-file bad.md",
            "Set-Location sub; orca orchestration task-create --spec-file bad.md",
            "orca orchestration task-create --spec-file bad.md && cd sub",
            "orca orchestration task-create --spec-file 'unclosed",
            "git status",
            "orca orchestration check",
        )
        for cmd in commands:
            for opts in SHELL_RUNTIMES:
                with self.subTest(cmd=cmd, **opts):
                    self.allow(command=cmd, **opts)

    def test_multi_command_and_batch_launch_checks(self):
        batch_bad = (
            "( pane.py open --spec-file valid.md --title 'T1' --json && "
            "orca orchestration task-create --spec-file valid.md --task-title 'T1' ) &\n"
            "( pane.py open --spec-file bad.md --title 'T2' --json && "
            "orca orchestration task-create --spec-file bad.md --task-title 'T2' ) &\n"
            "wait"
        )
        batch_good = (
            "( pane.py open --spec-file valid.md --title 'T1' --json && "
            "orca orchestration task-create --spec-file valid.md --task-title 'T1' ) &\n"
            "( pane.py open --spec-file 'valid spec.md' --title 'T2' --json && "
            "orca orchestration task-create --spec-file 'valid spec.md' --task-title 'T2' ) &\n"
            "wait"
        )
        multiline_bad = (
            "orca orchestration worker-start \\\n"
            "  --environment local \\\n"
            "  --spec-file bad.md \\\n"
            "  --task-title 'T1'"
        )
        deny_cases = (
            ("semicolon", "echo ok; orca orchestration task-create --spec-file bad.md", "bad.md"),
            ("or_chain", "false || orca orchestration task-create --spec-file bad.md", "bad.md"),
            ("pipe", "orca orchestration task-create --spec-file bad.md | cat", "bad.md"),
            ("two_spec_files", "orca orchestration task-create --spec-file valid.md --spec-file bad.md", "bad.md"),
            ("batch_second_bad", batch_bad, "bad.md"),
            ("multiline_continuation", multiline_bad, "bad.md"),
            ("unreadable_then_bad", "orca orchestration task-create --spec-file missing.md && orca orchestration task-create --spec-file bad.md", "bad.md"),
            ("quoted_operators", 'orca orchestration task-create --task-title "a & b; c" --spec-file bad.md', "bad.md"),
            ("non_launch_then_launch_bad", "pane.py open --spec-file bad.md --title T1 && orca orchestration task-create --spec-file bad.md", "bad.md"),
        )
        allow_cases = (
            ("batch_good", batch_good),
            ("pane_only_bad", "pane.py open --spec-file bad.md --title 'T1' --json"),
            ("pane_bad_then_launch_good", "pane.py open --spec-file bad.md --title 'T1' && orca orchestration task-create --spec-file valid.md"),
            ("pane_bad_then_task_id", "pane.py open --spec-file bad.md --title 'T1' && orca orchestration worker-start --task task_1 --terminal term_1"),
            ("batch_explore_and_valid", "orca orchestration task-create --spec-file explore.md & orca orchestration task-create --spec-file valid.md & wait"),
        )
        for label, cmd, hint in deny_cases:
            for opts in SHELL_RUNTIMES:
                with self.subTest(label=label, **opts):
                    self.deny(f"spec file {hint!r}:", "../bad", command=cmd, **opts)
        for label, cmd in allow_cases:
            for opts in SHELL_RUNTIMES:
                with self.subTest(label=label, **opts):
                    self.allow(command=cmd, **opts)

    def test_agent_prompt_checks_writer_briefs(self):
        tools = (
            {"runtime": "claude", "tool": "Agent"},
            {"runtime": "claude", "tool": "Task"},
            {"runtime": "codex", "tool": "spawn_agent"},
            {"runtime": "antigravity", "tool": "invoke_subagent"},
            *DELEGATE_RUNTIMES,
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

    def test_delegated_brief_with_worker_marker(self):
        surfaces = "## Allowed edit surfaces\n"
        for opts in DELEGATE_RUNTIMES:
            with self.subTest(**opts):
                self.allow(prompt=f"{marker}{surfaces}src/code.py\n", **opts)
                self.deny("../bad", prompt=f"{marker}{surfaces}../bad\n", **opts)
                self.deny(f"missing {surfaces.strip()}", prompt=marker, **opts)

    def test_delegated_brief_gets_native_denial_text(self):
        for brief in (bad, missing_heading):
            native = self.decision(prompt=brief, tool="Agent")
            for opts in DELEGATE_RUNTIMES:
                with self.subTest(brief=brief, **opts):
                    self.assertEqual(self.decision(prompt=brief, **opts), native)

    def test_delegated_task_that_is_not_text_allows(self):
        for task in (None, 7, [bad], {"task": bad}):
            for opts in DELEGATE_RUNTIMES:
                with self.subTest(task=task, **opts):
                    self.allow(prompt=task, **opts)

    def test_claude_delegated_brief_is_checked_in_both_modes(self):
        for mode in ("organic", "full-delegation"):
            with self.subTest(mode=mode):
                opts = {
                    "tool": "mcp__t3-code__delegate_task", "session_id": "parent",
                    "hook_env": dict(env, CLAUDE_CODE_SESSION_ID="parent", ODD_ORCHESTRATOR_MODE=mode),
                }
                self.deny("../bad", prompt=bad, **opts)
                self.allow(prompt=valid, **opts)

    def test_claude_matcher_selects_launch_tools(self):
        # Claude Code compares a matcher made of names, hyphens and pipes as a list of exact names.
        entry, = json.loads((root / "hooks/hooks.json").read_text(encoding="utf-8"))["hooks"]["PreToolUse"]
        self.assertRegex(entry["matcher"], r"\A[\w|-]+\Z")
        self.assertLessEqual({"Agent", "Task", "mcp__t3-code__delegate_task"}, set(entry["matcher"].split("|")))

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

    def test_escaped_and_quoted_launch_guard_cases(self):
        active_runtimes = tuple(
            opts for opts in SHELL_RUNTIMES
            if not (sys.platform == "win32" and opts["runtime"] in ("codex", "antigravity"))
        )
        bash_runtimes = tuple(
            opts for opts in active_runtimes
            if not (opts["runtime"] == "claude" and opts["tool"] == "PowerShell")
        )
        ps_runtime = {"runtime": "claude", "tool": "PowerShell"}
        all_deny_cases = (
            ("bash_c_double_quoted_launch", 'bash -c "orca orchestration worker-start --spec-file bad.md --json"'),
            ("sh_c_single_quoted_launch", "sh -c 'orca orchestration task-create --spec-file bad.md --json'"),
            ("eval_double_quoted_launch", 'eval "orca orchestration worker-start --spec-file bad.md --json"'),
            ("bad_spec_before_quoted_valid_spec", 'orca orchestration worker-start --spec-file bad.md --title "has --spec-file valid.md"'),
            ("echo_pipe_sh", 'echo "orca orchestration worker-start --spec-file bad.md --json" | sh'),
            ("printf_pipe_bash", r'''printf '%s\n' "orca orchestration task-create --spec-file bad.md --json" | bash'''),
            ("echo_pipe_iex", 'echo "orca orchestration worker-start --spec-file bad.md --json" | iex'),
            ("echo_pipe_amp_bash", 'echo "orca orchestration worker-start --spec-file bad.md --json" |& bash'),
            ("echo_redirect_then_sh", 'echo "orca orchestration worker-start --spec-file bad.md --json" > run.sh && sh run.sh'),
            ("adjacent_quotes_double_single", 'bash -c "orca orchestration worker-start "\' --spec-file bad.md --json\''),
            ("adjacent_quotes_single_double", '''bash -c 'orca orchestration worker-start '" --spec-file bad.md "'''),
            ("brace_echo_quoted_launch", '{ echo "orca orchestration worker-start --spec-file bad.md --json"; }'),
            ("subshell_echo_pipe_sh", '(echo "orca orchestration worker-start --spec-file bad.md --json") | sh'),
            ("brace_echo_pipe_sh", '{ echo "orca orchestration worker-start --spec-file bad.md --json"; } | sh'),
            ("process_sub_sh_echo", 'sh <(echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("process_sub_bash_printf", 'bash <(printf "%s" "orca orchestration worker-start --spec-file bad.md --json")'),
            ("iex_subexpr_echo", 'iex (echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("invoke_expr_subexpr_echo", 'Invoke-Expression (echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("invoke_expr_lowercase_subexpr_echo", 'invoke-expression (echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("printf_v_eval", 'printf -v c "orca orchestration worker-start --spec-file bad.md --json"; eval "$c"'),
            ("printf_v_attached_eval", 'printf -vc "orca orchestration worker-start --spec-file bad.md --json"; eval "$c"'),
            ("echo_then_source", 'echo "orca orchestration worker-start --spec-file bad.md --json"; source run.sh'),
            ("echo_then_dot", 'echo "orca orchestration worker-start --spec-file bad.md --json"; . run.sh'),
            ("eval_joined_launch_args", 'eval "orca orchestration worker-start --title x" --spec-file bad.md --json'),
            ("printf_ansic_v_launch", r'''printf $'-v' c "orca orchestration worker-start --spec-file bad.md --json"; $c'''),
            ("echo_outvariable_launch", 'echo "orca orchestration worker-start --spec-file bad.md --json" -OutVariable c; bash -c "$c"'),
            ("double_quoted_spec_file_eq_value", 'orca orchestration worker-start --spec-file="bad.md" --json'),
            ("env_prefixed_launch", "env FOO=1 orca orchestration worker-start --spec-file bad.md"),
            ("orca_exe_bad_spec", "orca.exe orchestration task-create --spec-file bad.md --json"),
            ("orca_exe_single_quoted_title_spec_file", "orca.exe orchestration task-create --spec-file valid.md --title 'x --spec-file bad.md y'"),
            ("double_quoted_title_spec_file", 'orca orchestration worker-start --spec-file valid.md --title "fix --spec-file bad.md now"'),
            ("single_quoted_title_spec_file", "orca orchestration worker-start --spec-file valid.md --title 'fix --spec-file bad.md now'"),
            ("env_prefixed_direct_orca_title_spec_file", 'FOO="1 2" orca orchestration worker-start --spec-file valid.md --title "fix --spec-file bad.md now"'),
            ("echo_escaped_quote_then_launch", r"echo don\'t && orca orchestration worker-start --spec-file bad.md"),
            ("echo_double_quoted_launch", 'echo "orca orchestration worker-start --spec-file bad.md --json"; ls'),
            ("echo_single_quoted_launch", "echo 'orca orchestration worker-start --spec-file bad.md --json'; ls"),
            ("echo_or_true", 'echo "orca orchestration worker-start --spec-file bad.md --json" || true'),
            ("negated_echo_quoted_launch", '! echo "orca orchestration worker-start --spec-file bad.md --json"'),
            ("env_prefixed_echo_quoted_launch", 'FOO="1 2" echo "orca orchestration worker-start --spec-file bad.md --json"'),
            ("printf_double_quoted_launch", r'''printf '%s\n' "orca orchestration task-create --spec-file bad.md --json"'''),
            ("printf_ddash_before_v", r'''printf -- -v "orca orchestration worker-start --spec-file bad.md --json"'''),
            ("echo_quoted_specials", 'echo "orca orchestration worker-start --spec-file bad.md --json" "< ( ) { }"'),
            ("batch_echo_bad_then_valid_launch", 'echo "orca orchestration worker-start --spec-file bad.md --json" && orca orchestration worker-start --spec-file valid.md --json'),
            ("escaped_single_quote", r"orca orchestration worker-start --title it\'s --spec-file bad.md"),
            ("powershell_trailing_backslash_in_quotes", r'orca orchestration worker-start --title "C:\dir\" --spec-file bad.md --json'),
            ("bash_ansi_c_quote_launch", r"""orca orchestration worker-start --title $'don\'t' --spec-file bad.md --json"""),
            ("bash_comment_apostrophe_newline_launch", "orca --version # don't wait\norca orchestration worker-start --spec-file bad.md --json"),
            ("bash_locale_quote_launch", 'orca orchestration worker-start --title $"x" --spec-file bad.md --json'),
            ("bash_locale_quote_hiding_spec_file", 'orca orchestration worker-start --spec-file valid.md --title $"fix --spec-file bad.md now"'),
            ("multiline_comments_single_quotes", "orca orchestration worker-start --spec-file valid.md --json # writer A, it's fine\norca orchestration worker-start --spec-file bad.md --json # writer B, don't wait"),
            ("multiline_comments_double_quotes", 'orca orchestration worker-start --spec-file valid.md --json # "a\norca orchestration worker-start --spec-file bad.md --json # b"'),
            ("version_comment_then_launch_comment", "orca --version # it's fine\norca orchestration worker-start --spec-file bad.md --json # that's all"),
            ("ps_curly_quotes_single_apostrophe", "orca orchestration worker-start --title \u201cit's\u201d --spec-file bad.md --json --note \u201cthat's\u201d"),
            ("ps_block_comment_apostrophes", "orca orchestration worker-start <# ' #> --spec-file bad.md --json <# ' #>"),
            ("ps_stop_parsing_bad_spec", "orca orchestration worker-start --% '--title x --spec-file bad.md --json'"),
            ("ps_comma_array_bad_spec", "orca orchestration worker-start --title 'a',' --spec-file bad.md --json"),
        )
        bash_only_deny_cases = (
            ("escaped_parens_worker_start", r"orca orchestration worker-start --title A\(B\) --spec-file bad.md"),
            ("escaped_parens_task_create", r"orca orchestration task-create --title A\(B\) --spec-file bad.md"),
            ("escaped_semicolon", r"orca orchestration worker-start --title x\;y --spec-file bad.md"),
            ("powershell_escaped_semicolon_before_set_location", r"Write-Output C:\out\; Set-Location x; orca orchestration worker-start --spec-file spec.md --json"),
        )
        all_allow_cases = (
            ("orca_exe_valid_spec", "orca.exe orchestration task-create --spec-file valid.md --json"),
            ("bash_comment_quoted_spec_file", 'orca orchestration worker-start --spec-file valid.md --json # try "--spec-file" bad.md'),
        )
        bash_only_allow_cases = (
            ("bash_escaped_quote_then_cd_semicolon", r'git commit -m "Add 5\" display"; cd x; orca orchestration worker-start --spec-file spec.md --json'),
            ("bash_escaped_quote_then_cd_and", r'git commit -m "Add 5\" display" && cd x && orca orchestration worker-start --spec-file spec.md --json'),
            ("bash_escaped_quote_then_launch_no_spec", r'git commit -m "Add 5\" display"; orca orchestration worker-start --title y; ls --spec-file bad.md --json'),
        )
        for label, cmd in all_deny_cases:
            for opts in SHELL_RUNTIMES:
                with self.subTest(label=label, **opts):
                    self.deny("bad.md", "../bad", command=cmd, **opts)
        for opts in SHELL_RUNTIMES:
            with self.subTest(label="single_quoted_spec_file_eq_spaces", **opts):
                self.deny("bad spec.md", "../bad", command="orca orchestration worker-start --spec-file='bad spec.md' --json", **opts)
        for label, cmd in bash_only_deny_cases:
            hint = "spec.md" if label == "powershell_escaped_semicolon_before_set_location" else "bad.md"
            for opts in bash_runtimes:
                with self.subTest(label=label, **opts):
                    self.deny(hint, "../bad", command=cmd, **opts)
            with self.subTest(label=label, **ps_runtime):
                self.allow(command=cmd, **ps_runtime)
        for label, cmd in all_allow_cases:
            for opts in SHELL_RUNTIMES:
                with self.subTest(label=label, **opts):
                    self.allow(command=cmd, **opts)
        for label, cmd in bash_only_allow_cases:
            for opts in bash_runtimes:
                with self.subTest(label=label, **opts):
                    self.allow(command=cmd, **opts)
            with self.subTest(label=label, **ps_runtime):
                self.deny("../bad", command=cmd, **ps_runtime)

    def test_everyday_non_launch_commands_allow(self):
        commands = (
            "git status",
            "ls -la",
            'grep -rn "spec-file" scripts',
            "python3 -m pytest -q",
            'git commit -m "fix (scope): x; y"',
            r"echo a\(b\)",
            "cd 'dir' && ls",
            r"printf 'x\n'",
        )
        for cmd in commands:
            for opts in SHELL_RUNTIMES:
                with self.subTest(cmd=cmd, **opts):
                    self.allow(command=cmd, **opts)

    # Inside $'...' bash reads \' and \" as escapes, so the escape-pair scan leaves the string early
    # and splits on a ; or & that bash keeps in the title.
    def test_ansi_c_title_does_not_split_a_launch(self):
        for cmd in (
            "orca orchestration worker-start --title $'Don\\'t say \\\"x; y\\\"' --spec-file bad.md --json",
            "orca orchestration worker-start --title $'it\\'s \\\"done\\\" & more' --spec-file bad.md --json",
        ):
            for opts in SHELL_RUNTIMES:
                if opts["tool"] == "PowerShell":
                    continue
                with self.subTest(cmd=cmd, **opts):
                    self.deny("bad.md", "../bad", command=cmd, **opts)

    # The launch runs in the current directory before the cd; base kept the cd inside its open quote.
    def test_trailing_directory_change_after_escaped_quote_still_denies(self):
        for cmd in (
            "orca orchestration worker-start --title it\\'s --spec-file bad.md --json; cd x",
            "orca orchestration worker-start --spec-file bad.md --title don\\'t-wait --json && cd ..",
            'orca orchestration worker-start --title 5\\" --spec-file bad.md --json; cd x',
        ):
            for opts in SHELL_RUNTIMES:
                if opts["tool"] == "PowerShell":
                    continue
                with self.subTest(cmd=cmd, **opts):
                    self.deny("bad.md", "../bad", command=cmd, **opts)

    # pwsh hides the ; in a block comment, after --%, or in a curly-quoted string, while the
    # literal-backslash scan closes the double quote at \" and splits there.
    def test_powershell_hidden_separator_does_not_split_a_launch(self):
        opts = {"runtime": "claude", "tool": "PowerShell"}
        for cmd in (
            'orca orchestration worker-start <# "x\\" ; #> --spec-file bad.md --json',
            'orca orchestration worker-start --% "x\\" ; " --spec-file bad.md --json',
            'orca orchestration worker-start --title \u201c"\\" ; \u201d --spec-file bad.md --json',
        ):
            with self.subTest(cmd=cmd):
                self.deny("bad.md", "../bad", command=cmd, **opts)


unittest.main(verbosity=2)
PY
