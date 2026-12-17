#!/usr/bin/env bash
set -eu
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
python3 -I - "$root" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

root, scratch = (Path(value).resolve() for value in sys.argv[1:])
sys.argv[1:] = []
script = root / "scripts/pre-tool-use.py"
native = [sys.executable, "-I", str(script)]
wrapped = [sys.executable, "-I", "-c", """
import pathlib
import runpy
import sys

sys.platform = sys.argv[1]
sys.argv = sys.argv[2:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""]
env = dict(os.environ, CLAUDE_PLUGIN_ROOT=str(root))
valid = "# Role: write\n\n## Allowed edit surfaces\nsrc/code.py\n"
invalid = "# Role: write\n\n## Allowed edit surfaces\n../bad\n"

# Only the shell reader is emulated; the hook uses the host filesystem.
for name, spec in (
    (r"specs\valid.md", valid), (r"specs\with spaces.md", valid),
    (r"specs\invalid.md", invalid), ("bad.md", invalid), ("valid.md", valid),
    ("spec.md", invalid), ("x/spec.md", valid), ("it's.md", valid), ("its.md", valid),
    ("~tilde.md", valid), ("bad/it's.md", invalid), ("bad/its.md", valid),
    ("a^b.md", valid), ("ab.md", valid), ("x%OS%y.md", valid), ("-its.md", valid),
):
    path = scratch / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(spec, encoding="utf-8")

launch = "orca orchestration task-create --spec-file "
relative = launch + r"specs\valid.md"


def run_hook(argv, payload):
    result = subprocess.run(argv, input=json.dumps({"cwd": str(scratch)} | payload),
                            cwd=root, env=env, capture_output=True, text=True, timeout=10)
    assert (result.returncode, result.stderr) == (0, ""), result
    return json.loads(result.stdout) if result.stdout else {}


class WindowsGuardCheck(unittest.TestCase):
    def check(self, command, decision="allow", *reason, platform="win32"):
        argv = native if sys.platform == platform else [*wrapped, platform, str(script)]
        output = run_hook([*argv, "--runtime", "antigravity"], {
            "toolCall": {"name": "run_command", "args": {"CommandLine": command}},
        })
        self.assertEqual(output["decision"], decision, output)
        if decision == "allow":
            self.assertNotIn("reason", output)
        else:
            self.assertTrue(output["reason"].startswith("odd-flow: "), output)
            for part in reason:
                self.assertIn(part, output["reason"])

    def test_literal_spec_paths(self):
        for name, path in (
            ("absolute", str(scratch / r"specs\valid.md")),
            ("relative", r"specs\valid.md"),
            ("single-quoted with spaces", r"'specs\with spaces.md'"),
            ("double-quoted", r'"specs\valid.md"'),
            ("doubled single quote", "'it''s.md'"),
            ("quoted tilde", "'~tilde.md'"),
        ):
            with self.subTest(name=name):
                self.check(launch + path)

    def test_invalid_spec_paths(self):
        self.check(launch + r"specs\invalid.md", "deny", "invalid.md", "../bad")

    def test_multi_command_denies(self):
        for separator in (";", "|", "&&", "||", "\n", "\r\n"):
            with self.subTest(separator=separator):
                self.check(relative + separator + launch + r"specs\invalid.md", "deny", "invalid.md", "../bad")

    def test_directory_change_allows(self):
        self.check(r"Set-Location sub; " + launch + r"specs\invalid.md")

    def test_unsupported_syntax_allows(self):
        base = launch + "its.md"
        for name, command in (
            ("backtick", base + " --comment a`b"),
            ("dollar before launch recognition", "orca orchestration $v --spec-file its.md"),
            ("at sign", base + " --comment @v"),
            ("braces", base + " --comment {v}"),
            ("parentheses", base + " --comment (v)"),
            ("line comment", base + " # note"),
            ("block comment", base + " <# note #>"),
            ("stop parsing", base + " --% note"),
            ("quoted stop parsing", base + " '--%' note"),
            ("redirection", base + " > out.txt"),
            ("call operator", "& " + base),
            ("comma", base + " --comment a,b"),
            ("adjacent quotes", launch + "it''s.md"),
            ("empty quote", base + " --comment ''"),
            ("double quote inside single quotes", base + """ --comment 'a"b'"""),
            ("double quote inside double quotes", base + ' --comment "a""b"'),
            ("interpolation inside double quotes", base + ' --comment "$v"'),
            ("backtick inside double quotes", base + ' --comment "a`b"'),
            ("space and trailing backslash", base + r""" --comment 'a b\'"""),
            ("lone CR", base + "\r"),
            ("non-ASCII space", base + "\u00a0"),
            ("typographic quotes", launch + "\u2018its.md\u2019"),
            ("unterminated quote", base + " --comment 'a"),
            ("bare tilde", launch + r"~\x.md"),
            ("batch caret", "orca.cmd orchestration task-create --spec-file a^b.md"),
            ("batch percent expansion", "orca.cmd orchestration task-create --spec-file 'x%OS%y.md'"),
            ("single-quoted ampersand", base + " --comment 'a&b'"),
            ("double-quoted pipe", base + ' --comment "a|b"'),
            ("quoted redirection", base + " --comment 'a>b'"),
            ("multiline inline spec", f"orca orchestration task-create --spec '{valid.rstrip()}'"),
            ("bare dotted single-dash word", launch + "-its.md"),
        ):
            with self.subTest(name=name):
                self.check(command)

    def test_nested_raw_launch_allows(self):
        self.check(f'powershell -Command "{launch}its.md"')

    def test_unrelated_command_is_not_parsed(self):
        self.check("& $unrelated")

    def test_missing_file_allows_on_all_platforms(self):
        platform = "linux" if sys.platform == "win32" else sys.platform
        self.check(launch + r"specs\missing.md", platform=platform)
        output = run_hook(native, {"tool_name": "Bash", "tool_input": {"command": launch + r"specs\missing.md"}})
        self.assertEqual(output, {})

    def test_windows_base_mode_and_powershell_expression_checks(self):
        for name, command in (
            ("powershell_trailing_backslash", r'orca orchestration worker-start --title "C:\dir\" --spec-file bad.md --json'),
            ("iex_subexpr_echo", 'iex (echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("invoke_expr_subexpr_echo", 'Invoke-Expression (echo "orca orchestration worker-start --spec-file bad.md --json")'),
            ("orca_exe_bad_spec", "orca.exe orchestration task-create --spec-file bad.md --json"),
            ("orca_exe_quoted_title_raw_spec", "orca.exe orchestration task-create --spec-file valid.md --title 'x --spec-file bad.md y'"),
            ("bash_escaped_quote_cd_in_quotes", r'git commit -m "Add 5\" display; cd x"; orca orchestration worker-start --spec-file bad.md --json'),
        ):
            with self.subTest(name=name):
                self.check(command, "deny", "bad.md", "../bad")

        argv = native if sys.platform == "win32" else [*wrapped, "win32", str(script)]
        codex_deny = run_hook([*argv, "--runtime", "codex"], {
            "tool_name": "Bash",
            "tool_input": {"command": r'git commit -m "Add 5\" display; cd x"; orca orchestration worker-start --spec-file bad.md --json'},
        })
        self.assertEqual(codex_deny["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertIn("bad.md", codex_deny["hookSpecificOutput"]["permissionDecisionReason"])

        for name, command in (
            ("bash_escaped_parens", r"orca orchestration worker-start --title A\(B\) --spec-file bad.md"),
            ("write_output_set_location", r'Write-Output C:\out\; Set-Location x; orca orchestration worker-start --spec-file spec.md --json'),
            ("orca_exe_valid_spec", "orca.exe orchestration task-create --spec-file valid.md --json"),
        ):
            with self.subTest(name=name):
                self.check(command)

        codex_allow = run_hook([*argv, "--runtime", "codex"], {
            "tool_name": "Bash",
            "tool_input": {"command": r'Write-Output C:\out\; Set-Location x; orca orchestration worker-start --spec-file spec.md --json'},
        })
        self.assertEqual(codex_allow, {})


unittest.main(verbosity=2)
PY
