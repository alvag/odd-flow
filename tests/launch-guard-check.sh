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
import runpy
import subprocess
import sys
import unittest
from unittest.mock import Mock, patch

root, scratch = (Path(value).resolve() for value in sys.argv[1:])
sys.argv[1:] = []
script = root / "scripts/pre-tool-use.py"
wrapper = """
import runpy
import sys
sys.platform = sys.argv[1]
sys.argv = sys.argv[2:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
env = dict(os.environ, HOME=str(scratch), USERPROFILE=str(scratch),
           XDG_CONFIG_HOME=str(scratch), ODD_FLOW_HOME=str(scratch),
           CLAUDE_PLUGIN_ROOT=str(root), PLUGIN_ROOT=str(root))
spec = scratch / "valid.md"
spec.write_text("# Role: write\n\n## Allowed edit surfaces\nsrc/code.py\n", encoding="utf-8")
for name in ("its!.md", "its^.md", "its%NAME%.md", "\u2013its.md", "\u2014its.md", "\u2015its.md"):
    (scratch / name).write_bytes(spec.read_bytes())
backslash_spec = r"folder\valid.md"
(scratch / backslash_spec).parent.mkdir(exist_ok=True)
(scratch / backslash_spec).write_bytes(spec.read_bytes())
bad_backslash_spec = r"folder\bad.md"
(scratch / bad_backslash_spec).write_text("# Role: write\n", encoding="utf-8")

launch = "orca orchestration task-create --spec-file "
relative = launch + "valid.md"
absolute = launch + f"'{spec}'"
readers = ("linux", "win32")
nested_hint = "run orca orchestration directly without a nested shell"
cwd_hint = "pass an absolute --spec-file path or run the launch without changing directory"
verb_hint = "write the literal orchestration verb"
plain_hint = "on its own line with literal arguments"
launch_text_hint = "keep launch verbs out of the line"
carrier_hint = "without a nested shell, alias, script block or Invoke-Expression"
file_tool_hint = ("write files with the file tool instead of a heredoc or Set-Content, "
                  "and run the orca command on its own")
powershell_runtimes = ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"})
all_runtimes = (
    *((reader, {"runtime": "claude"}) for reader in readers),
    *(("win32", options) for options in powershell_runtimes),
    ("linux", {"runtime": "codex"}),
    ("linux", {"runtime": "antigravity"}),
)
linux_runtimes = tuple((reader, options) for reader, options in all_runtimes if reader == "linux")
windows_runtimes = tuple(("win32", options) for options in powershell_runtimes)


class LaunchGuardCheck(unittest.TestCase):
    def decision(self, reader, command, *, runtime="antigravity", tool="Bash"):
        # Send the command as data to the hook; never execute it in a shell.
        payload = {"cwd": str(scratch)}
        if runtime == "antigravity":
            payload["toolCall"] = {"name": "run_command", "args": {"CommandLine": command}}
        else:
            payload.update(tool_name=tool, tool_input={"command": command})
        runtime_args = [] if runtime == "claude" else ["--runtime", runtime]
        result = subprocess.run(
            [sys.executable, "-I", "-c", wrapper, reader, str(script), *runtime_args],
            input=json.dumps(payload), cwd=scratch, env=env, capture_output=True, text=True, timeout=10,
        )
        self.assertEqual((result.returncode, result.stderr), (0, ""), result)
        if runtime == "antigravity":
            return json.loads(result.stdout)
        if not result.stdout:
            return {"decision": "allow"}
        output = json.loads(result.stdout)["hookSpecificOutput"]
        return {"decision": output["permissionDecision"], "reason": output["permissionDecisionReason"]}

    def deny(self, reader, command, hint, **runtime_options):
        output = self.decision(reader, command, **runtime_options)
        self.assertEqual(output["decision"], "deny", output)
        self.assertIn(hint, output["reason"])

    def allow(self, reader, command, **runtime_options):
        self.assertEqual(self.decision(reader, command, **runtime_options), {"decision": "allow"})

    def test_powershell_command_prefixes_106(self):
        for dash in ("-", "\u2013", "\u2014", "\u2015"):
            for end in range(1, len("Command") + 1):
                for separator in (" ", ":", "="):
                    with self.subTest(issue="#106", dash=dash, end=end, separator=separator):
                        option = dash + "Command"[:end] + separator
                        payload = "'-1'" if separator == " " else "-1"
                        self.deny("win32", f"echo orchestration; pwsh -NoProfile {option}{payload}", nested_hint)
            with self.subTest(issue="#106", dash=dash):
                self.deny("win32", f"echo orchestration; pwsh {dash}File:s.ps1", nested_hint)
                self.allow("win32", f"pwsh {dash}WindowStyle Hidden; {relative}")
        options = runpy.run_path(str(script))
        command_option = options["POWERSHELL_COMMAND_OPTION"]
        file_option = options["POWERSHELL_FILE_OPTION"]
        for option in ("-cwa", *("-CommandWithArgs"[:end] for end in range(9, 17))):
            with self.subTest(issue="#106", option=option):
                self.assertIsNotNone(command_option.fullmatch(option))
        for option, pattern in (("-c", command_option), ("-File", file_option)):
            for separator in (":", "="):
                with self.subTest(issue="#106", option=option, separator=separator):
                    self.assertIsNotNone(pattern.fullmatch(f"{option}{separator}\nsample"))

    def test_powershell_slash_path_after_directory_change_99(self):
        with self.subTest(issue="#99"):
            self.deny("win32", "Set-Location folder; " + launch + "/valid.md", cwd_hint)

    def test_powershell_unsafe_arguments_91(self):
        for command, hint in (
            ("cmd /v:on /c " + launch + "its!.md", "run the launch without !"),
            (launch + "its!.md", "run the launch without !"),
            *((launch + dash + "its.md", "quote dotted arguments")
              for dash in ("\u2013", "\u2014", "\u2015", "\u2013-")),
        ):
            with self.subTest(issue="#91", command=command):
                self.deny("win32", command, hint)
        self.allow("win32", relative + ' --task-title "T1 \u2014 fix" --flag.name value')

    def test_claude_powershell_tool_78(self):
        options = {"runtime": "claude", "tool": "PowerShell"}
        with self.subTest(issue="#78", tool="PowerShell"):
            self.deny("win32", launch + bad_backslash_spec, "Allowed edit surfaces", **options)
            for command in (
                relative, "Get-ChildItem", "git status", "python -m pytest",
                "Set-Location sub; Get-ChildItem", "Get-ChildItem | Select-Object Name",
                "powershell -Command 'Get-ChildItem'", "cmd /v:on /c echo hi!",
                *(f"orca orchestration {verb}" for verb in ("check", "send", "worker-release")),
            ):
                self.allow("win32", command, **options)

    def test_claude_git_bash_arguments_78(self):
        for name in ("its^.md", "its%NAME%.md", "its!.md"):
            with self.subTest(issue="#78", name=name):
                command = "orca.cmd orchestration task-create --spec-file " + name
                self.deny("win32", command, "run the launch without", runtime="claude")
                self.allow("linux", command, runtime="claude")
        for command in ('orca.cmd --help "usage"', "./OrCa.BaT --help 'usage!'",
                        'O=orca.cmd; $O --help "usage"'):
            with self.subTest(issue="#78", command=command):
                self.deny("win32", command, "invoke orca directly", runtime="claude")
                self.allow("linux", command, runtime="claude")
        for command in ("git log --format=%h", "echo hi!", "git show HEAD^", relative,
                        "orca.cmd orchestration check",
                        'orca orchestration send --subject "done!"',
                        f"git log --format=%h; {relative}"):
            self.allow("win32", command, runtime="claude")

    def test_codex_bash_reader_79(self):
        with self.subTest(issue="#79", platform="win32"):
            self.deny("win32", launch + bad_backslash_spec, "Allowed edit surfaces", runtime="codex")
            self.allow("win32", launch + backslash_spec, runtime="codex")
        for platform in ("darwin", "linux"):
            with self.subTest(issue="#79", platform=platform):
                self.allow(platform, f"TASK_ID=$({relative})", runtime="codex")

    def test_powershell_launch_carriers_125(self):
        bad = f"--spec-file '{bad_backslash_spec}'"
        quoted = f"orchestration 'worker-start' {bad}"
        script = f"$s = 'orca orchestration --json worker-start --spec-file {bad_backslash_spec}'; "
        for command in (
            f"Set-Alias o orca; o {quoted}", f"New-Alias o orca; o {quoted}", f"o {quoted}",
            f'Set-Alias o orca; o orchestration "worker-start" {bad}',
            f"Set-Alias o orca; o orchestration 'task-create' {bad}",
            f"orca.ps1 {quoted}", f"& orca.ps1 {quoted}", f"npx orca {quoted}", f"wsl orca {quoted}",
            f"$o='orchestration'; Set-Alias o orca; o $o worker-start {bad}",
            f"$w='worker-start'; Set-Alias o orca; o orchestration $w {bad}",
            f"$o='orchestration'; return orca $o worker-start {bad}",
            f"$o='orchestration'; [string]$x = orca $o worker-start {bad}",
            f"$o='orchestration'; $x = $y = orca $o worker-start {bad}",
            f"$o='orchestration'; $x ??= orca $o worker-start {bad}",
            f"$o='orchestration'; $x[0] = orca $o worker-start {bad}",
            f"$o='orchestration'; @{{a = orca $o worker-start {bad}}}",
            script + "[scriptblock]::Create($s).Invoke()",
            script + "$ExecutionContext.InvokeCommand.InvokeScript($s)",
            script + "Invoke-Command -ScriptBlock ([scriptblock]::Create($s))",
            script + "Start-Job -ScriptBlock ([scriptblock]::Create($s))",
            f"Start-Process orca -ArgumentList 'orchestration worker-start --spec-file {bad_backslash_spec}'",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)
        for command in ("Set-Alias o orca; o orchestration worker-start --spec-file valid.md",
                        "orca.ps1 orchestration worker-start --spec-file valid.md"):
            with self.subTest(allow=command):
                self.allow("win32", command, runtime="claude", tool="PowerShell")

    def test_powershell_parse_allowance_obfuscation_125(self):
        bad = f"--spec-file {bad_backslash_spec}"
        split = "('orches'+'tration') ('worker'+'-start')"
        built = f"$x = 'orca orches'+'tration worker'+'-start {bad}'; orca orchestration check; "
        for command in (
            f"or`ca orchestration worker`-start {bad}",
            f"or`ca orchestration --json worker`-start {bad}",
            f"or'ca' orchestration worker-sta'rt' {bad}",
            f"$null = & ('or'+'ca') orchestration ('worker'+'-start') {bad}",
            f"(& ('or'+'ca') orchestration ('worker'+'-start') {bad})",
            f"orca orchestration check; orca {split} {bad}",
            f"orca orchestration check; $o = 'orches'+'tration'; $v = 'worker'+'-start'; orca $o $v {bad}",
            "orca orchestration check; $a = ('orches'+'tration'), ('worker'+'-start'), '--spec-file', "
            f"'{bad_backslash_spec}'; orca @a",
            f"orca skills get orchestration; orca {split} {bad}",
            f"$o = 'orches'+'tration'; $v = 'worker'+'-start'; orca $o $v {bad} # orca orchestration check",
            built + "ie`x $x",
            built + "Invoke-Ex`pression $x",
            built + "$null = & ('ie'+'x') $x",
            f"orca orchestration check; p`wsh -c ('orca orches'+'tration worker'+'-start {bad}')",
            "orca orchestration check; Start-Pro`cess orca -ArgumentList ('orches'+'tration'), ('worker'+'-start'), "
            f"'--spec-file', '{bad_backslash_spec}'",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_parse_allowance_grammar_125(self):
        bad = f"--spec-file {bad_backslash_spec}"
        split = "('worker'+'-start')"
        variables = "$o = 'orches'+'tration'; $v = 'worker'+'-start'; "
        built = f"$x = 'orca orches'+'tration worker'+'-start {bad}'; orca orchestration check; "
        for command in (
            f"or`ca orchestration task`-create {bad}",
            "or`ca orchestration worker`-start --spec-file valid.md",
            f"$x = & ('or'+'ca') orchestration ('task'+'-create') {bad}",
            f"$(& ('or'+'ca') orchestration {split} {bad})",
            f"@(. ('or'+'ca') orchestration {split} {bad})",
            f"$o = 'or'+'ca'; $r = & $o orchestration {split} {bad}",
            "[Diagnostics.Process].InvokeMember('St'+'art', 'InvokeMethod,Public,Static', $null, $null, "
            f"@('or'+'ca', 'orchestration worker' + '-start {bad}'))",
            f"$o = 'orches'+'tration'; $v = 'task'+'-create'; orca $o $v {bad}; orca orchestration task-list",
            variables + f"orca $o $v orchestration check {bad}",
            variables + f'"orca orchestration check $(orca $o $v {bad})"',
            f"orca orchestration --json check; $v = 'worker'+'-start'; orca --json ('orches'+'tration') $v {bad}",
            built + "$sb = $ExecutionContext.InvokeCommand.NewScriptBlock($x); $sb.InvokeReturnAsIs()",
            f"orca orchestration check; c`md /c ('orca orches'+'tration worker'+'-start {bad}')",
            f"orca orchestration check; wsl ('orca') ('orches'+'tration') {split} {bad}",
            f"orca skills get orchestration; $o = 'orches'+'tration'; orca $o {split} {bad}",
            f"orca orchestration check; $o='orchestration'; $a='worker'; $b='-start'; orca $o \"$a$b\" {bad}",
            f"orca orchestration check; $a='worker'; $b='-start'; orca orchestration \"$a$b\" {bad}",
            "orca orchestration check # $x",
            "$s = @'\norca orchestration check\n'@",
            "orca orchestration che'ck' $x",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_parse_allowance_dynamic_125(self):
        bad = f"--spec-file {bad_backslash_spec}"
        join = ("Write-Output orches tration | Join-String | Set-Variable o; "
                "Write-Output worker '-start' | Join-String | Set-Variable v; ")
        for command in (
            f"orca orchestration check; {join}orca $o $v {bad}",
            f"{join}orca $o $v {bad} --name orchestration check",
            f"orca $o $v orchestration check {bad}",
            f"orca $o $v {bad}; orca orchestration check",
            f"orca orchestration check; orca $env:ODD_SCOPE $env:ODD_VERB {bad}",
            "orca orchestration check; Get-Content o.txt | Set-Variable o; "
            f"Get-Content v.txt | Set-Variable v; orca $o $v {bad}",
            f"orca orchestration check; return orca $o $v {bad}",
            f"orca orchestration --json check; orca --json $o $v {bad}",
            f"orca skills get orchestration; orca $o $v {bad}",
            f"orca orchestration check; wsl orca $o $v {bad}",
            f"orca orchestration check; wsl 'orca' $o $v {bad}",
            f"o orchestration $env:V {bad}",
            "orca orchestration check; $PSNativeCommandArgumentPassing = 'Legacy'; "
            f"orca 'orches\"\"tration' 'worker\"\"-start' {bad}",
            f"orca orchestration check; orca 'orches\"\"tration' 'worker\"\"-start' {bad}",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_parse_allowance_native_argv_125(self):
        bad = f"--spec-file {bad_backslash_spec}"
        verb = "Write-Output worker '-start' | Join-String | Set-Variable v; "
        payload = (f"Write-Output 'x'' worker' '-start {bad} --name ''' | Join-String | Set-Item env:ODDV; ")
        cmd_target = "Write-Output .C MD | Join-String | Set-Item env:PATHEXT; "
        for command in (
            f"{payload}orca orchestration --name '--%' check --name '%ODDV%'",
            "orca orchestration --name '--%' check --name '%ODDV%'",
            "orca orchestration --name '--%' check --name \"%ODDV%\"",
            "orca orchestration --json --agent '--%' check --name '%ODDV%'",
            f"$PSNativeCommandArgumentPassing = 'Legacy'; {verb}orca orchestration --name '' check $v {bad}",
            f"orca orchestration --name '' check $env:ODDVERB {bad}",
            f"{cmd_target}orca orchestration --name '' check $env:ODDVERB {bad}",
            f"orca orchestration --name 'a b\\' check 'c --name x\\' $env:ODDVERB {bad}",
            f"{cmd_target}orca orchestration '--name=%ODDW%' check",
            f"{cmd_target}orca orchestration --name '%ODDW%' check",
            "orca orchestration --name '%ODDW%' check",
            "orca orchestration --name '--%' check",
            "orca orchestration --name '' check",
            f"$PSNativeCommandArgumentPassing = 'Legacy'; orca orchestration --name '' check $env:ODDVERB {bad}",
            f"$PSNativeCommandArgumentPassing = 'Legacy'; orca orchestration --name \"\" check $env:ODDVERB {bad}",
            f"orca orchestration check --name \"\" $env:ODDVERB {bad}",
            "$PSNativeCommandArgumentPassing = 'Standard'; orca orchestration check",
            "$psnativecommandargumentpassing = 'Standard'; orca orchestration check",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_parse_allowance_redirects_125(self):
        bad = f"--spec-file {bad_backslash_spec}"
        for command in (
            f"Write-Output worker '-start' | Join-String | Set-Variable v; orca orchestration > check $v {bad}",
            f"orca orchestration >check $env:ODDVERB {bad}",
            f"orca orchestration 2> check $env:ODDVERB {bad}",
            f"orca orchestration *> check $env:ODDVERB {bad}",
            f"orca orchestration --name > x check $env:ODDVERB {bad}",
            "orca orchestration check < in.txt $x",
            "orca orchestration check 3>> log.txt $x",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_parse_allowance_carriers_125(self):
        for command in (
            "orca orchestration check; Start-ThreadJob -FilePath $f",
            "sal o orca; orca orchestration check $x",
            "nal o orca; orca orchestration check $x",
            "orca orchestration check $x; . ./o.ps1",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    self.deny("win32", command, carrier_hint, **options)

    def test_powershell_nonlaunches_125(self):
        claude = {"runtime": "claude", "tool": "PowerShell"}
        codex = {"runtime": "codex"}
        self.allow("win32", f"$p = '{spec}'; Get-Content -Raw $p", **codex)
        for allowed, denied, hint, options in (
            (f"$p = '{spec}'; Get-Content $p | Select-String 'orchestration'",
             f"$p = '{bad_backslash_spec}'; orca orchestration worker-start --spec-file $p",
             launch_text_hint, codex),
            (f"orca skills get orchestration > '{scratch / 'o.md'}'",
             f"orca orchestration worker-start --spec-file '{bad_backslash_spec}' > '{scratch / 'o.md'}'",
             launch_text_hint, claude),
            (f"$f = '{scratch / 'b.md'}'; Set-Content -Path $f -Value \"Then run orca orchestration send --to x\"",
             f"$f = '{scratch / 'b.md'}'; Set-Content -Path $f -Value "
             f"\"Then run orca orchestration worker-start --spec-file {bad_backslash_spec}\"",
             launch_text_hint, claude),
            (f"$b = '{scratch / 'b.md'}'; orca orchestration send --to bot:x --type status --subject s --body-file $b --json",
             "$s = 'valid.md'; orca orchestration worker-start --spec-file $s",
             launch_text_hint, claude),
        ):
            with self.subTest(allow=allowed):
                self.allow("win32", allowed, **options)
            with self.subTest(deny=denied):
                self.deny("win32", denied, hint, **options)

    def test_quoted_launch_text_guidance_125(self):
        command = "Write-Output 'Example: orca orchestration worker-start'"
        for reader in readers:
            with self.subTest(reader=reader):
                self.deny(reader, command, "keep launch verbs out of quoted text in the same command")

    def test_powershell_launch_checks_125(self):
        for command, hint in (
            (f"orca --json orchestration worker-start --spec-file '{bad_backslash_spec}'", "Allowed edit surfaces"),
            ("$v='worker-start'; orca orchestration $v --spec-file valid.md", launch_text_hint),
            ("orca orchestration $('worker'+'-start') --spec-file valid.md", plain_hint),
            ("$a = @('orchestration','worker-start','--spec-file','valid.md'); orca @a", launch_text_hint),
            (f"& orca orchestration worker-start --spec-file '{bad_backslash_spec}'", carrier_hint),
            (f"& 'orca' orchestration worker-start --spec-file '{bad_backslash_spec}'", carrier_hint),
            ("Start-Process orca -ArgumentList 'orchestration worker-start --spec-file valid.md'",
             "Write the launch as a plain command"),
            ("$o='orchestration'; orca $o worker-start --spec-file valid.md", launch_text_hint),
            ("orca orchestration --environment $e check", plain_hint),
        ):
            with self.subTest(command=command):
                self.deny("win32", command, hint, runtime="claude", tool="PowerShell")

    def test_powershell_status_commands_125(self):
        options = {"runtime": "claude", "tool": "PowerShell"}
        worker = f"orca orchestration worker-start --spec-file '{bad_backslash_spec}'"
        prefix = "(Get-Date).ToString(); "
        pipeline = " | Out-String | Select-Object -First 5"
        with self.subTest(expression_prefix=True):
            self.deny("win32", prefix + "orca orchestration check --wait --timeout-ms 1000 --json", plain_hint, **options)
        with self.subTest(deny=prefix + worker):
            self.deny("win32", prefix + worker, launch_text_hint, **options)
        allowed = "orca orchestration worker-read ctx_1 --json" + pipeline
        with self.subTest(allow=allowed):
            self.allow("win32", allowed, **options)
        with self.subTest(deny=worker + pipeline):
            self.deny("win32", worker + pipeline, "Allowed edit surfaces", **options)

    def test_powershell_statement_forms_125(self):
        worker = f"orca orchestration --json worker-start --spec-file '{bad_backslash_spec}'"
        quoted = f"orca orchestration 'worker-start' --spec-file '{bad_backslash_spec}'"
        array = f"@('orchestration','worker-start','--spec-file','{bad_backslash_spec}')"
        for command in (
            f"[string]$x = {worker}", f"[string]$x = {quoted}", f"$x[0] = {worker}", f"$x.y = {worker}",
            f"$x = $y = {worker}", f"$x ??= {worker}", f"return {quoted}", f"throw {quoted}",
            f"@{{a = {worker}}}", f"$h = @{{a = 1; b = {worker}}}", f"if ($true) {{ [string]$r = {worker} }}",
            f"Start-Process orca -ArgumentList {array}", f"$a = {array}; Start-Process orca -ArgumentList $a",
            f"[pscustomobject]@{{a = {worker}}}", f"@(@{{a = {worker}}})", f"$x.b = {worker}",
            f"if ($true) {{ return {worker} }}", f"$a = {array}; Start-Process orca $a",
        ):
            for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
                with self.subTest(command=command, runtime=options["runtime"]):
                    output = self.decision("win32", command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_powershell_statement_form_hint_125(self):
        self.deny("win32", f"return orca orchestration worker-start --spec-file '{bad_backslash_spec}'",
                  "Allowed edit surfaces")

    def test_powershell_parse_allowance_boundaries_125(self):
        for options in ({"runtime": "claude", "tool": "PowerShell"}, {"runtime": "codex"}, {"runtime": "antigravity"}):
            for prefix in ("", "--json "):
                with self.subTest(runtime=options["runtime"], nested_prefix=prefix):
                    self.deny("win32", f"orca orchestration {prefix}check; iex $x", carrier_hint, **options)
            with self.subTest(runtime=options["runtime"], single_quoted_verb=True):
                self.allow("win32", "orca orchestration --environment 'local' 'check' > $log", **options)
            for command in (
                'orca orchestration "check" > $log',
                "orca orchestration --unknown local check > $log",
                'Write-Output "orca orchestration"; Write-Output check > $log',
                "Write-Output orca orchestration | check > $log",
            ):
                with self.subTest(runtime=options["runtime"], command=command):
                    self.deny("win32", command, plain_hint, **options)

    def test_powershell_start_process_aliases_125(self):
        array = f"@('orchestration','worker-start','--spec-file','{bad_backslash_spec}')"
        for program in ("Start-Process", "start", "saps"):
            self.allow("win32", f"{program} orca -ArgumentList 'orchestration check'")
        for alias in ("start", "saps"):
            self.deny("win32", f"{alias} orca -ArgumentList {array}", carrier_hint)

    def test_powershell_nested_launch_checks_125(self):
        options = {"runtime": "claude", "tool": "PowerShell"}
        for template, hint in (
            ("$p = $({})", launch_text_hint), ("$p = ({})", launch_text_hint), ("$p = @({})", launch_text_hint),
            ("& {{ {} }}", carrier_hint), ('Write-Output "value: $({})"', launch_text_hint),
            ('Write-Output @"\nvalue: $({})\n"@', launch_text_hint),
        ):
            for spec_arg in ("valid.md", f"'{bad_backslash_spec}'"):
                with self.subTest(template=template, spec=spec_arg):
                    self.deny("win32", template.format(launch + spec_arg), hint, **options)

    def test_powershell_redirection_nonlaunches_125(self):
        options = {"runtime": "claude", "tool": "PowerShell"}
        for redirect in (">", ">>", "2>", "2>&1", "*>", "<", "3>>"):
            with self.subTest(redirect=redirect):
                if redirect == "2>&1":
                    self.allow("win32", "orca orchestration check 2>&1", **options)
                else:
                    self.deny("win32", f"orca orchestration check {redirect} 'worker-start'",
                              launch_text_hint, **options)

    def test_options_before_launch_verb_125(self):
        bad = "issue-125-bad.md"
        (scratch / bad).write_text("# Role: write\n", encoding="utf-8")
        for reader in readers:
            options = {"runtime": "claude", "tool": "PowerShell" if reader == "win32" else "Bash"}
            for prefix in ("--json worker-start", "--environment local worker-start",
                           "--on-client X task-create", "--frobnicate X worker-start",
                           "--on-client=X task-create", "--timeout-ms -5 worker-start",
                           *(("--ON-CLIENT X worker-start", "--json 'Worker-Start'") if reader == "win32" else ())):
                with self.subTest(reader=reader, prefix=prefix):
                    self.deny(reader, f"orca orchestration {prefix} --spec-file {bad}",
                              "Allowed edit surfaces", **options)
            with self.subTest(reader=reader, subject=True):
                self.deny(reader, "orca orchestration send --subject worker-start",
                          "do not put the bare verb", **options)
            with self.subTest(reader=reader, valid=True):
                self.allow(reader, "orca orchestration --json task-create --spec-file valid.md", **options)
        posix = {"runtime": "claude", "tool": "Bash"}
        self.deny("linux", f"orca --repo x orchestration --frobnicate y task-create --spec-file {bad}",
                  "Allowed edit surfaces", **posix)
        self.deny("linux", 'w=worker-start; orca orchestration --json "$w" --spec-file valid.md', verb_hint, **posix)
        self.allow("linux", "orca orchestration send -- worker-start", **posix)

    def test_nested_shell_launches_require_direct_commands(self):
        for reader in readers:
            for program, option in (
                ("PoWeRsHeLl.EXE", "-Command"), ("pwsh", "-Command"), ("cmd", "/c"),
                ("env bash", "-c"), ("env -u KEY bash", "-c"), ("/bin/sh", "-c"),
                (r"'C:\tools\PWSh.cmd'", "-Command"),
            ):
                with self.subTest(reader=reader, program=program):
                    self.deny(reader, f"{program} {option} orca orchestration task-create --help", nested_hint)
            with self.subTest(reader=reader, quoted=True):
                self.deny(reader, f"bash -c '{relative}'", nested_hint)

    def test_relative_file_after_directory_change(self):
        for reader in readers:
            for change, separator in (
                ("cd folder", ";"), ("SET-LOCATION folder", "&&"), ("Push-Location folder", "||"),
                ("pushd folder", "|"), ("popd", "\n"), ("sl folder", ";"), ("chdir folder", ";"),
                ("Pop-Location", ";"),
            ):
                with self.subTest(reader=reader, change=change):
                    self.deny(reader, f"{change}{separator} {relative}", cwd_hint)
        for command in (f"cd folder; TASK_ID=$({relative})", f'cd folder; TASK_ID="$({relative})"',
                        f"TASK_ID=$(cd folder; {relative})"):
            with self.subTest(command=command):
                self.deny("linux", command, cwd_hint)
        for path in (r"\valid.md", "C:valid.md"):
            with self.subTest(path=path):
                self.deny("win32", "Set-Location folder; " + launch + path, cwd_hint)

    def test_absolute_file_after_directory_change(self):
        for reader in readers:
            if reader == "win32" and os.name != "nt":
                continue  # Synthetic Windows roots are covered with a mocked spec reader below.
            for change in ("cd folder", "Set-Location folder"):
                with self.subTest(reader=reader, change=change):
                    self.allow(reader, f"{change}; {absolute}")
        denial = runpy.run_path(str(script))["denial_reason"]
        scope = denial.__globals__
        surface = Mock()
        surface.is_writer.return_value = False
        for path in (r"C:\odd-flow-test\valid.md", r"\\server\share\valid.md"):
            with self.subTest(path=path):
                # Do not access an actual drive or network share during a test.
                surface.reset_mock()
                payload = {"cwd": str(scratch), "tool_name": "Bash", "tool_input": {
                    "command": f"Set-Location folder; {launch}'{path}'",
                }}
                with patch.dict(scope, load_surface=lambda: surface):
                    self.assertIsNone(denial(payload, read_launches=scope["powershell_launches"]))
                surface.read_spec.assert_called_once()

    def test_posix_dynamic_verbs_require_literals(self):
        for verb in ("$v", '"$v"', "$(printf help)", "`printf help`", "task-*", "task-{create,list}"):
            with self.subTest(verb=verb):
                self.deny("linux", f"orca orchestration {verb} --help", verb_hint)

    def test_posix_ansi_c_quote_keeps_later_launches_visible(self):
        prefix = r": $'\''; "
        for verb, hint in (("$v", verb_hint), ('"task-create"', "--spec-file")):
            with self.subTest(verb=verb):
                self.deny("linux", f"{prefix}orca orchestration {verb} --spec-file bad.md", hint)
        for command, hint in (
            (r": $$'\'; orca orchestration 'task-create' --spec-file bad.md", "--spec-file"),
            (r": $$'\'; orca orchestration $v --spec-file 'bad.md'", verb_hint),
            (r": $$$'\''; orca orchestration 'task-create' --spec-file bad.md", "--spec-file"),
        ):
            with self.subTest(command=command):
                self.deny("linux", command, hint)

    def test_substitution_before_single_quotes_stays_dynamic(self):
        hook = runpy.run_path(str(script))
        for word in ("$(printf x)'suffix'", "`printf x`'suffix'"):
            with self.subTest(word=word):
                tokens = hook["launch_word"](word, 0, False, hook["LaunchScan"]())
                with self.assertRaises(StopIteration) as stopped:
                    next(tokens)
                self.assertEqual(stopped.exception.value, (("$suffix", True), len(word)))

    def test_named_coproc_keeps_the_command_visible(self):
        self.deny("linux", "coproc MYPROC { orca orchestration $v --spec-file bad.md; }", verb_hint)
        self.deny("linux", "coproc MYPROC if orca orchestration $v --spec-file bad.md; then :; fi", verb_hint)

    def test_case_argument_keeps_later_launches_visible(self):
        for command, hint in (
            ("command -v case : in && orca orchestration 'task-create' --spec-file bad.md", "spec file 'bad.md'"),
            ("command -v case : in; orca orchestration $v --spec-file bad.md", verb_hint),
            ("""command -v case : in; bash -c 'orca orchestration "task-create" --spec-file bad.md'""", nested_hint),
            ("FOO=1 case a in; orca orchestration $v --spec-file bad.md", verb_hint),
            ('env case a in; orca orchestration "task-create" --spec-file bad.md', "spec file 'bad.md'"),
        ):
            with self.subTest(command=command):
                self.deny("linux", command, hint)

    def test_quoted_case_prefixes_keep_later_launches_visible(self):
        dynamic = 'orca orchestration $v --spec-file bad.md'
        literal = 'orca orchestration "task-create" --spec-file bad.md'
        for prefix, invocation, hint in (
            ("'coproc' MYPROC case a in", dynamic, verb_hint),
            ("'coproc' MYPROC case a in", literal, "spec file 'bad.md'"),
            ("'coproc' MYPROC case a in", f"bash -c '{literal}'", nested_hint),
            ("'function' f case a in", dynamic, verb_hint),
            ("'function' f case a in", literal, "spec file 'bad.md'"),
            ("time '-p' case a in", dynamic, verb_hint),
            ("time '-p' case a in", literal, "spec file 'bad.md'"),
            ("time '--' case a in", dynamic, verb_hint),
        ):
            with self.subTest(prefix=prefix, invocation=invocation):
                self.deny("linux", f"{prefix}; {invocation}", hint)

        for keyword, rest in (
            ("coproc", "MYPROC case a in"), ("function", "f case a in"),
            ("time", "case a in"), ("case", "a in"),
            *((keyword, "case a in") for keyword in ("!", "{", "if", "while", "until", "for", "select")),
        ):
            for spelling in (f"'{keyword}'", "\\" + keyword):
                with self.subTest(spelling=spelling):
                    self.deny("linux", f"{spelling} {rest}; {dynamic}", verb_hint)

        for prefix in ('case"" a in', "case a 'in'", 'case a in""', r"case a \in",
                       "coproc MYPROC 'case' a in", r"coproc MYPROC \case a in"):
            with self.subTest(prefix=prefix):
                self.deny("linux", f"{prefix}; {dynamic}", verb_hint)

    def test_quoted_prefixes_preserve_conservative_launch_denials(self):
        for prefix in (
            "'if'", r"\if", "'function' f", "'time'", r"\time", "time '-p'", r"time \--",
            "'FOO=1'", r"\FOO=1", "FOO='1'", "'env' 'FOO=1'", r"\env \FOO=1",
        ):
            with self.subTest(prefix=prefix):
                self.deny("linux", f"{prefix} orca orchestration $v --spec-file bad.md", verb_hint)
        self.deny("linux", """'if' bash -c 'orca orchestration "task-create" --spec-file bad.md'""", nested_hint)
        self.deny("linux", f"'if' cd folder; {relative}", cwd_hint)

    def test_unquoted_case_keywords_and_compound_prefixes_still_work(self):
        invocation = 'orca orchestration $v --spec-file bad.md'
        for command in (
            f"coproc MYPROC case a in a) {invocation};; esac",
            f"time -p case a in a) {invocation};; esac",
            f"function f {{ {invocation}; }}",
            f"if true; then {invocation}; fi",
            f"for x in 1; do {invocation}; done",
        ):
            with self.subTest(command=command):
                self.deny("linux", command, verb_hint)
        for pattern in ("'esac'", 'esac""', r"\esac"):
            with self.subTest(pattern=pattern):
                self.allow("linux", f"X=$(case a in {pattern}|sh) ({absolute});; esac)")
        self.allow("linux", "printf '%s\\n' case in esac")

    def test_ordinary_case_patterns_still_work(self):
        for command in (
            'case "$x" in a|b|c) echo ok;; *) echo other;; esac',
            """case "$x" in ';'|',') orca orchestration check --json;; esac""",
            'case "$x" in\n  a|\n  b)\n    orca orchestration check --json\n    ;;\nesac',
            f"case a in a|b) {absolute};; esac",
            f"X=$(case a in a|b) {absolute};; esac)",
            'X="$(case a in esac)"',
            'X="$(coproc job case a in (a|\nb) echo ok;; esac)"',
        ):
            with self.subTest(command=command):
                self.allow("linux", command)

    def test_case_pattern_recovery_preserves_command_words(self):
        hook = runpy.run_path(str(script))
        for text, expected in (
            ("printf '%s' value;", ("printf", "'%s'", "value")),
            ("printf;", ("printf",)),
            ("printf > file;", ("printf",)),
        ):
            with self.subTest(text=text):
                segments = []

                def record_segment(words, segment, directory_changed, scan, **kwargs):
                    segments.append((segment, tuple(kwargs["raw_words"])))
                    return None, directory_changed

                scan = hook["bash_launches"]
                with patch.dict(scan.__globals__, command_launch=record_segment):
                    list(scan(f"case a in\n{text}", scan=hook["LaunchScan"]()))
                self.assertIn((text.removesuffix(";"), expected), segments)

    def test_case_recovery_preserves_redirection_and_substitution_boundaries(self):
        hook = runpy.run_path(str(script))
        segments = []

        def record_segment(words, segment, directory_changed, scan, **kwargs):
            segments.append((segment, tuple(kwargs["raw_words"])))
            return None, directory_changed

        scan = hook["bash_launches"]
        with patch.dict(scan.__globals__, command_launch=record_segment):
            list(scan("case a in\n< file printf;", scan=hook["LaunchScan"]()))
        self.assertIn(("case a in\n< file printf", ("printf",)), segments)

        for command in (
            'X="$(coproc MYPROC case a in a) printf inside;; esac)"',
            'X="$(coproc MYPROC case a in a)"\nprintf outside\necho "; esac)"',
        ):
            with self.subTest(command=command):
                with self.assertRaises(hook["LaunchError"]):
                    list(scan(command, scan=hook["LaunchScan"]()))

    def test_case_after_prefix_arguments_keeps_newline_commands_visible(self):
        literal = 'orca orchestration "task-create" --spec-file bad.md'
        for prefix in ("time --", "time -p", "function f", "coproc MYPROC"):
            for invocation, hint in (
                ('orca orchestration $v --spec-file bad.md', verb_hint),
                (literal, "spec file 'bad.md'"),
                (f"bash -c '{literal}'", nested_hint),
            ):
                with self.subTest(prefix=prefix, invocation=invocation):
                    self.deny("linux", f"{prefix} case a in\n{invocation}", hint)

    def test_named_coproc_case_substitution_fails_closed(self):
        dynamic = "orca orchestration $v --spec-file bad.md"
        literal = 'orca orchestration "task-create" --spec-file bad.md'
        nested = "bash -c 'echo orchestration'"
        for command in (
            f'X="$(coproc MYPROC case a in a) {dynamic};; esac)"',
            f'X="$(coproc MYPROC case a in a) {literal};; esac)"',
            f"""X="$(coproc MYPROC case a in a) echo '"';; esac)"\n{dynamic}""",
            f"""X="$(coproc MYPROC case a in a) echo '"';; esac)"\n{literal}""",
            f"""X="$(coproc MYPROC case a in a) echo '"';; esac)"\n{nested}""",
            f"""X="$(coproc MYPROC case a in a) echo "'";; esac)"\n{dynamic}""",
            f"""X="$(coproc MYPROC case a in a) echo '`';; esac)"\n{dynamic}""",
            f'X="$(coproc MYPROC case a in a) {absolute};; esac)"',
            f'X="$(coproc job case a in a) {nested};; esac)"',
            'X="$(coproc job case a in a) bash -c \'echo "$message" orchestration\';; esac)"',
            'X="$(coproc job case a in a) echo orchestration;; esac',
        ):
            with self.subTest(command=command):
                self.deny("linux", command,
                          "cannot parse the orchestration launch inside a named coproc case substitution")

    def test_prefix_arguments_keep_newline_commands_visible(self):
        for prefix in ("coproc job", "time --", "time -p", "function f"):
            with self.subTest(prefix=prefix):
                self.deny("linux", f"{prefix} case a in\nbash -c 'echo orchestration'", nested_hint)

    def test_repeated_time_options_before_case_keep_later_launches_visible(self):
        dynamic = 'orca orchestration $v --spec-file bad.md'
        literal = 'orca orchestration "task-create" --spec-file bad.md'
        for prefix, invocation, hint in (
            ("time -- -- case a in", dynamic, verb_hint),
            ("time -- -- case a in", literal, "spec file 'bad.md'"),
            ("time -- -- case a in", f"bash -c '{literal}'", nested_hint),
            ("time -- -p case a in", dynamic, verb_hint),
            ("time -- -p case a in", literal, "spec file 'bad.md'"),
            ("time -p -p case a in", dynamic, verb_hint),
            ("time -p -p case a in", literal, "spec file 'bad.md'"),
        ):
            with self.subTest(prefix=prefix, invocation=invocation):
                self.deny("linux", f"{prefix}; {invocation}", hint)

    def test_leading_redirection_before_case_keeps_later_launches_visible(self):
        dynamic = 'orca orchestration $v --spec-file bad.md'
        literal = 'orca orchestration "task-create" --spec-file bad.md'
        for command, hint in (
            (f"> /dev/null case a in; {dynamic}", verb_hint),
            (f"> /dev/null case a in; {literal}", "spec file 'bad.md'"),
            (f"> /dev/null case a in; bash -c '{literal}'", nested_hint),
            (f"< /dev/null case a in; {literal}", "spec file 'bad.md'"),
            (f"2>/dev/null case a in; {literal}", "spec file 'bad.md'"),
            (f"2>&1 case a in; {literal}", "spec file 'bad.md'"),
            (f"<<<a case a in; {literal}", "spec file 'bad.md'"),
            (f"if true; then > /dev/null case a in; {literal}; fi", "spec file 'bad.md'"),
        ):
            with self.subTest(command=command):
                self.deny("linux", command, hint)

    def test_leading_redirection_before_case_keeps_newline_commands_visible(self):
        for redirect in ("> /dev/null", "< /dev/null", "2>/dev/null", "2>&1", "<<<a"):
            with self.subTest(redirect=redirect):
                self.deny("linux", f"{redirect} case a in\nbash -c 'echo orchestration'", nested_hint)

    def test_bash_startup_files_and_dynamic_shell_options_are_nested_scripts(self):
        for option in ("--rcfile", "--init-file"):
            for separator in ("=", " "):
                with self.subTest(option=option, separator=separator):
                    self.deny("linux", f"echo orchestration; bash {option}{separator}startup.sh -i",
                              nested_hint)
        for command in (
            '''echo orchestration; f=c; bash -"$f" -s < notes.sh''',
            """f=c; bash -"$f" 'echo orchestration'""",
            '''opt=version; bash --"$opt" orchestration''',
            '''echo orchestration; f=c; bash -"$f" -s''',
            '''echo orchestration; opt=rcfile; bash --"$opt"=startup.sh -i''',
            '''echo orchestration; f=c; sh -"$f" -s''',
        ):
            with self.subTest(command=command):
                self.deny("linux", command, nested_hint)
        for option in ("--version", "--norc", "--noprofile"):
            with self.subTest(option=option):
                self.allow("linux", f"echo orchestration; bash {option}")

    def test_dash_and_sh_attached_option_names_leave_the_script_operand_visible(self):
        for shell in ("dash", "sh"):
            for sign in ("-", "+"):
                with self.subTest(shell=shell, sign=sign):
                    self.deny("linux", f"echo orchestration; {shell} {sign}oerrexit notes.sh", nested_hint)
            with self.subTest(shell=shell):
                self.allow("linux", f"echo orchestration; {shell} -o errexit")

    def test_bundled_shell_flags_are_checked(self):
        for command in (
            """bash -lc 'o=or""ca; v=task-""create; $o orchestration $v'""",
            """bash -lc 'o=or''ca; v=task-create; $o orchestration $v'""",
        ):
            with self.subTest(command=command):
                self.deny("linux", command, nested_hint)

    def test_staged_shell_command_options_are_checked(self):
        assignment = """cmd='orca orchestration "task-create" --spec-file bad.md'"""
        for command in (
            f'{assignment}; bash -c "$cmd"',
            """export CMD='orca orchestration "task-create" --spec-file bad.md'; sh -c 'eval "$CMD"'""",
            f'{assignment}; bash -lc "$cmd"',
            f'{assignment}; zsh -c "$cmd"',
        ):
            with self.subTest(command=command):
                self.deny("linux", command, nested_hint)

    def test_script_files_are_checked(self):
        staged = """printf 'orca orchestration "task-create" --spec-file bad.md\\n' > /tmp/s.sh"""
        ps_staged = "Set-Content s.ps1 'orca orchestration ''task-create'' --spec-file bad.md'"
        for reader, command in (
            *(("linux", f"{staged}; {invoker} /tmp/s.sh")
              for invoker in ("sh", "bash -e", "bash --", ".", "source",
                              "ksh -oerrexit", "ksh +oerrexit", "ksh -eoerrexit")),
            *((reader, f"{ps_staged}; {invoker} s.ps1")
              for reader in readers for invoker in ("pwsh -File", "powershell -File", "pwsh -f")),
            *((reader, f"{ps_staged}; {invocation}") for reader in readers for invocation in (
                "pwsh s.ps1", "powershell s.ps1", "pwsh -NoProfile s.ps1", "powershell.exe ./s.ps1",
                "pwsh -fi s.ps1", "pwsh -FiL s.ps1", "pwsh -File:s", "pwsh -f:s",
                "pwsh -File:s.ps1", "pwsh -f:s.ps1", "pwsh -fi:s.ps1", "pwsh -File=s.ps1",
                "pwsh -ExecutionPolicy Bypass s.ps1",
            )),
            *(("win32", f"{ps_staged}; {invocation}") for invocation in (r". .\s.ps1", ". s.ps1")),
        ):
            with self.subTest(reader=reader, command=command):
                self.deny(reader, command, nested_hint)

    def test_everyday_shell_commands_stay_allowed(self):
        for command in (
            "source .venv/bin/activate", ". .venv/bin/activate",
            "source .venv/bin/activate && orca orchestration check --json",
            "bash -lc 'echo hi'; orca orchestration check --json",
            "bash --version", "sh --help",
            "orca skills get orchestration > >(tee /tmp/o.md)",
            f"{absolute} || bash -o noclobber",
            f"{absolute} || bash -O extglob",
            f"{absolute} || zsh -onoclobber",
            f"{absolute} || bash --",
            f"{absolute} || ksh -onoclobber",
            f"{absolute} || ksh +o noclobber",
        ):
            with self.subTest(command=command):
                self.allow("linux", command)
        for reader in readers:
            for options in (
                "-Version", "--version", "-Help", "-NoProfile", "-SSHServerMode",
                "-ExecutionPolicy Bypass", "-WorkingDirectory dir", "-WindowStyle Hidden",
                "-InputFormat Text", "-OutputFormat Text", "-ConfigurationName name",
                "-SettingsFile config.psd1", "-CustomPipeName name",
            ):
                with self.subTest(reader=reader, options=options):
                    self.allow(reader, f"{absolute}; pwsh {options}")

    def test_documented_launches_and_literal_other_verbs(self):
        task = relative + " --environment local --task-title 'T1 write: example' --json"
        existing = "orca orchestration worker-start --environment local --task task_x --terminal term_x --json"
        worker = ("orca orchestration worker-start --environment local --spec-file valid.md "
                  "--task-title 'T1 write: example' --worktree current --agent claude")
        for reader in readers:
            for command in (task, existing, worker, *(
                f"orca orchestration {verb}" for verb in
                ("send", "check", "ask", "reply", "task-list", "worker-release")
            )):
                with self.subTest(reader=reader, command=command):
                    self.allow(reader, command)
        self.allow("linux", f"TASK_ID=$({task})")
        self.allow("linux", f"( {task} ) & {{ {worker}; }} & wait")
        for separator in (";", "&&", "\n"):
            with self.subTest(separator=separator):
                self.allow("win32", f"{task}{separator} {worker}")

    def test_nested_shell_bypasses_are_denied(self):
        inner = "powershell -Command orca orchestration task-create --help"
        for command in (
            f"if true; then {inner}; fi",
            f"for x in 1; do {inner}; done",
            f"time {inner}",
            f"nohup {inner}",
            f"nice -n 5 {inner}",
            "timeout --signal=TERM 5 cmd /c orca orchestration task-create --help",
            """bash -c 'orca orchestration "task-create" --spec-file valid.md'""",
            """sh -c 'orca "orchestration" task-create --spec-file valid.md'""",
            "bash -c 'v=task-create; orca orchestration $v --spec-file valid.md'",
        ):
            with self.subTest(reader="linux", command=command):
                self.deny("linux", command, nested_hint)
        for reader in readers:
            for program in ("powershell -Command", "pwsh -Command", "cmd /c"):
                for inner in (
                    "orca orchestration 'task-create' --spec-file valid.md",
                    "orca orchestration 'worker-start' --spec-file valid.md",
                    "orca 'orchestration' task-create --spec-file valid.md",
                ):
                    command = f'{program} "{inner}"'
                    with self.subTest(reader=reader, command=command):
                        self.deny(reader, command, nested_hint)

    def test_directory_change_bypasses_are_denied(self):
        for change in (
            "command cd folder", "builtin cd folder", "if true; then cd folder; fi",
            "for d in folder; do cd $d; done", "if false; then true; else cd folder; fi",
            "time cd folder", "if false; then true; elif cd folder; then true; fi",
        ):
            with self.subTest(reader="linux", change=change):
                self.deny("linux", f"{change}; {relative}", cwd_hint)
        for change in ("cd..", "CD\\"):
            with self.subTest(reader="win32", change=change):
                self.deny("win32", f"{change}; {relative}", cwd_hint)

    def test_double_quoted_backtick_dynamic_verb_is_denied(self):
        for prefix in ("X=", "echo ", ""):
            command = prefix + '"`orca orchestration $v --spec-file valid.md`"'
            with self.subTest(command=command):
                self.deny("linux", command, verb_hint)

    def test_env_chdir_requires_an_absolute_spec(self):
        for option in ("-C folder", "-iC folder", "-iCfolder", "--chdir folder", "--chdir=folder"):
            with self.subTest(option=option):
                self.deny("linux", f"env {option} {relative}", cwd_hint)
                self.allow("linux", f"env {option} {absolute}")
        self.allow("linux", f"env -C folder true; {relative}")

    def test_shells_reading_script_from_stdin_are_denied(self):
        for command in (
            """bash <<< 'orca orchestration "task-create" --help'""",
            """echo 'orca orchestration "task-create" --help' | sh""",
            """echo 'orca orchestration "task-create" --help' |""" + "\nsh",
            f"bash < script.sh; {absolute}",
        ):
            with self.subTest(command=command):
                self.deny("linux", command, nested_hint)
        self.allow("linux", f"{absolute} | cat")
        self.allow("linux", f"{absolute} || bash --version")
        self.deny("win32", """echo 'orca orchestration task-create --help' | sh""", nested_hint)

    def test_wrapper_short_options_keep_the_actual_program_visible(self):
        for wrapper in ("env -iu KEY", "env -P altpath", "timeout -vs TERM 10", "exec -ca fake"):
            with self.subTest(wrapper=wrapper):
                self.deny("linux", f'{wrapper} bash -c "orca orchestration \'task-create\' --help"', nested_hint)
        for option in ("-S", "-iS", "--split-string", "--split-string="):
            with self.subTest(option=option):
                gap = "" if option.endswith("=") else " "
                self.deny("linux", f"""env {option}{gap}'orca orchestration "task-create" --help'""", nested_hint)

    def test_case_patterns_do_not_end_substitutions(self):
        for command, hint in (
            (f"X=$(case a in a)cd folder; {relative};; esac)", cwd_hint),
            ("X=$(case a in a)orca orchestration $v --help;; esac)", verb_hint),
            ("X=$(case a in (a|b)orca orchestration $v --help;; esac)", verb_hint),
            ("""X=$(case a in a)bash -c 'orca orchestration "task-create" --help';; esac)""", nested_hint),
        ):
            with self.subTest(command=command):
                self.deny("linux", command, hint)
        self.allow("linux", f"X=$(case a in a)case b in b)({absolute});; esac;; esac)")

    def test_case_header_redirection_keeps_later_launches_visible(self):
        for header in ("case < /dev/null a in a)", "case a < /dev/null in a)"):
            with self.subTest(header=header):
                command = f'X="$({header}"\norca orchestration $v --spec-file bad.md\necho "hello)"'
                self.deny("linux", command, "cannot parse the orchestration launch after a redirection in a case header")

    def test_time_options_before_case_in_substitutions_fail_closed(self):
        for options in ("-p", "--", "-other", "-p --"):
            with self.subTest(options=options):
                command = f'X="$(time {options} case a in a) orca orchestration $v --spec-file bad.md;; esac)"'
                self.deny("linux", command, "cannot parse the orchestration launch inside a time")
                self.deny("linux", command, "Write the launch as a plain command")
        for prefix in ("! time -p", "time -p !", "time -- !", "time -p {"):
            with self.subTest(prefix=prefix):
                tail = "; }" if prefix.endswith("{") else ""
                command = f'X="$({prefix} case a in a) orca orchestration $v --spec-file bad.md;; esac{tail})"'
                self.deny("linux", command, "cannot parse the orchestration launch inside a time")
        for prefix in ("! coproc MYPROC", "time -p coproc MYPROC"):
            with self.subTest(prefix=prefix):
                command = f'X="$({prefix} case a in a) orca orchestration $v --spec-file bad.md;; esac)"'
                self.deny("linux", command, "cannot parse the orchestration launch inside a named coproc case substitution")
        self.allow("linux", 'X="$(time -p orca orchestration check --json)"')
        self.allow("linux", "time -p case a in a) orca orchestration check --json;; esac")

    def test_dynamic_shell_option_values_may_supply_script_operands(self):
        for shell in ("bash", "dash", "sh"):
            flags = ("-o", "+o", "-O", "+O") if shell == "bash" else ("-o", "+o")
            for flag in flags:
                with self.subTest(shell=shell, flag=flag):
                    self.deny("linux", f'echo orchestration; x="errexit /tmp/e.sh"; {shell} {flag} $x',
                              nested_hint)
        self.allow("linux", "echo orchestration; bash -o errexit")
        self.allow("linux", "bash -o errexit script.sh")

    def test_esac_only_closes_at_a_case_boundary(self):
        for head in ("case a in a|esac)", "case a in (esac)",
                     "case b in a) > /dev/null esac;; b)"):
            with self.subTest(head=head):
                command = f'''X="$({head} orca orchestration 'task-create' --spec-file bad.md;; esac)"'''
                self.deny("linux", command, "spec file 'bad.md'")
        self.allow("linux", 'X="$(case a in esac); $(case a in a) echo orchestration;; esac)"')

    def test_unquoted_line_continuations_in_shell_keywords(self):
        continuation = "\\\n"
        for keyword, split in (("case", 2), ("in", 1), ("esac", 2), ("coproc", 3), ("time", 2)):
            with self.subTest(keyword=keyword):
                prefix = f"{keyword} " if keyword in {"coproc", "time"} else ""
                header = f"{prefix}case a in a)"
                command = f'''X="$({header} orca orchestration 'task-create' --spec-file bad.md;; esac)"'''
                folded = keyword[:split] + continuation + keyword[split:]
                self.deny("linux", command.replace(keyword, folded), "spec file 'bad.md'")
        self.deny("linux", f"ti{continuation}me bash -c 'echo orchestration'", nested_hint)
        self.deny(
            "linux",
            f'X="$(case a in a) echo hi;; es{continuation}ac)"\norca orchestration $v --spec-file bad.md\necho "hello)"',
            verb_hint,
        )
        self.allow("linux", f'X="$(ca{continuation}se a i{continuation}n es{continuation}ac)"; '
                   f"orca {continuation}orchestration check --json")
        self.allow("linux", f'''X="$(case a in 'es{continuation}ac'|a) echo orchestration;; esac)"''')

    def test_shells_eval_and_compound_prefixes_are_checked(self):
        for shell in ("zsh", "dash", "ksh"):
            with self.subTest(shell=shell):
                self.deny("linux", f"""{shell} -c 'orca orchestration "task-create" --help'""", nested_hint)
        for reader, evaluator, change in (
            ("linux", "eval", "cd folder"),
            ("win32", "Invoke-Expression", "Set-Location folder"),
            ("win32", "iex", "Set-Location folder"),
        ):
            with self.subTest(evaluator=evaluator):
                self.deny(reader, f'{evaluator} "orca orchestration \'task-create\' --help"', nested_hint)
            with self.subTest(evaluator=evaluator, change=change):
                self.deny(reader, f'{evaluator} "{change}"; {relative}', nested_hint)
        for command, hint in (
            (f"function f {{ cd folder; }}; f; {relative}", cwd_hint),
            ("function f { orca orchestration $v --help; }; f", verb_hint),
            ("""function f { bash -c 'orca orchestration "task-create" --help'; }; f""", nested_hint),
            ("coproc orca orchestration $v --help", verb_hint),
        ):
            with self.subTest(command=command):
                self.deny("linux", command, hint)

    def test_non_launch_orchestration_after_unrelated_shells_stays_allowed(self):
        for reader, command in (
            ("linux", "echo hi | sh; orca orchestration check --json"),
            ("linux", """eval "$(python3 -c 'print(1)')" >/dev/null; """
                      "orca orchestration send --to bot:x --type status --subject a --body-file /tmp/b.md"),
            ("win32", 'iex "1+1"; orca orchestration check --json'),
            ("win32", "echo hi | sh; orca orchestration check --json"),
            ("linux", "env -S 'echo hi'; orca orchestration check --json"),
            ("linux", "bash < /dev/null; orca orchestration check --json"),
        ):
            with self.subTest(reader=reader, command=command):
                self.allow(reader, command)

    def test_nested_shell_hazards_still_deny_launches(self):
        for reader, command in (
            ("linux", "echo 'v=task-create; orca orchestration $v --spec-file bad.md' | sh"),
            ("linux", "bash <<< 'v=task-create; orca orchestration $v --spec-file bad.md'"),
            ("linux", f"{absolute}; echo hi | sh"),
            ("linux", f"env -S 'echo hi'; X=$({relative})"),
            ("win32", f'{absolute}; iex "1+1"'),
            ("win32", """echo 'ORCA ORCHESTRATION TASK-CREATE --help' | cat | sh"""),
        ):
            with self.subTest(reader=reader, command=command):
                self.deny(reader, command, nested_hint)

    def test_staged_nested_shell_launches_are_denied(self):
        literal = """cmd='orca orchestration "task-create" --spec-file bad.md'"""
        dynamic = """cmd='v=task-create; orca orchestration $v --spec-file bad.md'"""
        for group, command in (
            ("B1", f'{dynamic}; eval "$cmd"'),
            ("B1", f'{literal}; eval "$cmd"'),
            ("B1", 'o=orchestration; v=task-create; eval "orca $o $v --spec-file bad.md"'),
            ("B1", """s=$(printf 'orca orchestration "task-create" --spec-file bad.md'); """ 'eval "$s"'),
            ("B1", """f() { eval "$1"; }; f 'orca orchestration "task-create" --spec-file bad.md'"""),
            ("B1", f'{literal}; eval "$cmd"; orca orchestration check'),
            ("B2", f'{literal}; echo "$cmd" | sh'),
            ("B2", f'{dynamic}; echo "$cmd" | sh'),
            ("B2", """o=orchestration; echo "orca $o 'task-create' --spec-file bad.md" | sh"""),
            ("B2", f'{literal}; echo "$cmd" | cat | sh'),
            ("B3", f'{literal}; bash <<< "$cmd"'),
            ("B3", f'{dynamic}; bash <<< "$cmd"'),
            ("B3", f'{literal}; zsh <<< "$cmd"'),
            ("B4", f"bash <<'EOF'\n{literal}\neval \"$cmd\"\nEOF"),
            ("B4", f"cat <<'EOF' | sh\n{literal}\n$cmd\nEOF"),
            ("B4", """printf 'orca orchestration "task-create" --spec-file bad.md\\n' > /tmp/s.sh; sh < /tmp/s.sh"""),
            ("B4", f'{literal}; env -S "$cmd"'),
        ):
            with self.subTest(group=group, command=command):
                self.deny("linux", command, nested_hint)
        for producer, consumers in (
            ("Set-Variable c 'ORCA ORCHESTRATION ''task-create'' --spec-file bad.md'; "
             "Get-Variable c -ValueOnly", ("iex", "Invoke-Expression", "pwsh", "powershell")),
            ("Set-Content s.ps1 'orca orchestration ''task-create'' --spec-file bad.md'; "
             "Get-Content s.ps1", ("iex", "pwsh", "powershell")),
        ):
            for consumer in consumers:
                command = f"{producer} | {consumer}"
                with self.subTest(group="B5", command=command):
                    self.deny("win32", command, nested_hint)

    def test_non_orca_commands_mentioning_orchestration_stay_allowed(self):
        for command in (
            "rg orchestration *.md", 'grep -rn orchestration "$PWD"',
            "git grep orchestration tests/*.sh", "echo orchestration $status",
            "echo orchestration `date`", "cat orchestration ~/notes.md",
            'python3 -c "print(1)" orchestration "$x"',
        ):
            with self.subTest(command=command):
                self.allow("linux", command)
        for program in ("$ORCA", "${ORCA_CLI_COMMAND:-orca}", "/usr/local/bin/orca", "orca.exe", "orca.cmd"):
            with self.subTest(program=program):
                self.deny("linux", f"env KEY=value {program} orchestration $v --help", verb_hint)

    def test_decoy_only_lines_allowed_137(self):
        worker = f"orca orchestration worker-start --spec-file '{bad_backslash_spec}'"
        multiline = ("rg -n 'guard' scripts\ngit ls-files | Where-Object { $_ -match 'guard' }\n"
                     "Get-Content scripts/pre-tool-use.py -TotalCount 85\norca skills get orchestration")
        counted = "orca skills get orchestration > C:/t/o.md; (Get-Content C:/t/o.md).Count"
        skill_files = ("$paths=@('C:/Users/u/.agents/skills/orchestration/SKILL.md', "
                       "'C:/Users/u/.agents/skills/orca-cli/SKILL.md'); "
                       "foreach ($path in $paths) { Get-Content -LiteralPath $path }; "
                       "Select-String -Path notes.md -Pattern 'worker'")
        mixed_case = "(Get-Item C:/x/Orchestration/y.md).Name"
        for allowed, denied, hint in (
            (skill_files, f"{skill_files}; {worker}", carrier_hint),
            (mixed_case, f"{mixed_case}; {worker}", launch_text_hint),
            (multiline, f"{multiline}\n{worker}", carrier_hint),
            (counted, f"{counted}; {worker}", launch_text_hint),
        ):
            for options in powershell_runtimes:
                with self.subTest(allow=allowed, runtime=options["runtime"]):
                    self.allow("win32", allowed, **options)
                with self.subTest(deny=denied, runtime=options["runtime"]):
                    self.deny("win32", denied, hint, **options)
        nested = ("orca skills get orchestration > /tmp/o.md 2>&1; wc -l /tmp/o.md; "
                  'powershell -NoProfile -Command "Get-Volume C"')
        with self.subTest(allow=nested):
            self.allow("win32", nested, runtime="claude")
        with self.subTest(deny=nested):
            self.deny("win32", f"{nested}; orca orchestration worker-start --spec-file bad.md", nested_hint,
                      runtime="claude")

    def test_decoy_neighbors_stay_denied_137(self):
        spec_arg = f"--spec-file '{bad_backslash_spec}'"
        backslash_paths = ("$paths=@('C:/Users/u/.agents/skills/orchestration/SKILL.md', "
                           r"'C:\Users\u\.agents\skills\orchestration\references\worker.md'); "
                           "foreach ($path in $paths) { Get-Content -LiteralPath $path }; "
                           "Select-String -Path notes.md -Pattern 'worker'")
        for command, hint in (
            (backslash_paths, carrier_hint),
            (r"& .\x\orchestration\worker-start.ps1", carrier_hint),
            (r"& .\x\orchestration\worker-start\run.ps1", carrier_hint),
            (r".\x\orchestration\worker-start.ps1 (Get-Date)", launch_text_hint),
            ("(Get-Item C:/x/orchestration).Name", plain_hint),
            ("(Get-Item orchestration/x).Name", plain_hint),
            (r"(Get-Item C:\tools\Orca\notes.md).Name; (Get-Item C:/x/Orchestration/y.md).Name", plain_hint),
            ("(Get-Item C:/x/worker-start-orca/orchestration/y.md).Name", launch_text_hint),
            ("Get-Item C:\\x\\orca\\\r\n(Get-Item C:/x/orchestration/y.md).Name", plain_hint),
            ("orca skills get orchestration | pwsh -NoProfile -Command -", nested_hint),
            ("orca skills get orchestration > o.ps1; iex (Get-Content o.ps1)", carrier_hint),
            ("orca skills get orchestration > o.ps1; ie`x (Get-Content o.ps1)", plain_hint),
            ("orca skills get orchestration 2>&1 | iex", carrier_hint),
            (f"orca skills get orchestration; or`ca orc`hestration w`orker-start {spec_arg}", plain_hint),
            (f"orca skills get orchestration; cmd /c o^rca orches^tration worker-s^tart {spec_arg}",
             carrier_hint),
        ):
            for options in powershell_runtimes:
                with self.subTest(command=command, runtime=options["runtime"]):
                    self.deny("win32", command, hint, **options)
        for launch_words in (
            r"or\ca orchestr\ation worker\-start",
            """or""ca orches''tration worker""-start""",
            "or\\\nca orchestr\\\nation worker\\\n-start",
            "or$''ca orchestr$''ation worker$''-start",
        ):
            command = f"orca skills get orchestration; {launch_words} --spec-file bad.md"
            with self.subTest(command=command):
                self.deny("win32", command, "cannot read spec file", runtime="claude")
        continued = "\\orca\\\n \\orchestration\\\n $v --spec-file bad.md"
        for reader in readers:
            with self.subTest(command=continued, reader=reader):
                self.deny(reader, continued, verb_hint, runtime="claude")

    def test_piped_skill_statement_stays_denied_137(self):
        for tail, runtimes in (
            (" 2>&1 | pwsh -NoProfile -Command -", all_runtimes),
            (" 2>&1 | bash", all_runtimes),
            (" 2>&1 | sh", all_runtimes),
            (" 2>/dev/null | bash", all_runtimes),
            (" < /dev/null | bash", all_runtimes),
            (" 1>&1 | sh", all_runtimes),
            (" |& bash", all_runtimes),
            (" > >(bash)", all_runtimes),
            (" 2> >(bash)", all_runtimes),
            ("\n# run it\n| pwsh -NoProfile -Command -", windows_runtimes),
            ("\n<# run it #>| pwsh -NoProfile -Command -", windows_runtimes),
            ("\n<#\nrun it\n#> | pwsh -NoProfile -Command -", windows_runtimes),
        ):
            command = "orca skills get orchestration" + tail
            for reader, options in runtimes:
                with self.subTest(command=command, reader=reader, runtime=options["runtime"]):
                    output = self.decision(reader, command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_delimited_segments_stay_denied_137(self):
        spec_arg = "--spec-file,C:/tmp/bad.md"
        cmd_lines = (
            rf"cmd /c C:\tools\orca.cmd,orchestration,worker^-start,{spec_arg}",
            r"cmd /c C:\tools\orca.cmd=orchestration=worker^-start=--spec-file=C:/tmp/bad.md",
            rf"cmd /c C:\tools\orca.cmd,orchestration,task^-create,{spec_arg}",
            rf"cmd /c C:\tools\orca.cmd,orchestration,%v%,{spec_arg}",
            rf"cmd /c C:\tools\orca,orchestration,worker^-start,{spec_arg}",
            rf'cmd.exe /c "C:\tools\orca.cmd,orchestration,worker^-start,{spec_arg}"',
            r"cmd /c .\orca.cmd/ orchestration %v%",
            r"cmd /c stubbin\orca.cmd/orchestration/ %v%",
            r"cmd /c .\orca/x.cmd orchestration %v%",
            "cmd /c orca.cmd/orchestration/ %v%",
            "cmd /c orca.bat/orchestration/ %v%",
            "cmd /c orca/orchestration/ %v%",
        )
        split_verbs = (
            "(Get-Item C:/x/worker^-start-orca/orchestration/y.md).Name",
            r"(Get-Item C:/x/worker\-start-orca/orchestration/y.md).Name",
        )
        non_ascii = "(Get-Item C:/x/orche\u017ftration/y.md).Name"
        bash_runtimes = tuple((reader, {"runtime": "claude"}) for reader in readers)
        for commands, runtimes in (
            (cmd_lines, bash_runtimes + windows_runtimes),
            ((*split_verbs, non_ascii), windows_runtimes),
        ):
            for command in commands:
                for reader, options in runtimes:
                    with self.subTest(command=command, reader=reader, runtime=options["runtime"]):
                        output = self.decision(reader, command, **options)
                        self.assertEqual(output["decision"], "deny", output)

    def test_escape_prefixed_words_stay_denied_137(self):
        for command in (
            r'''bash -c $'\norca\torchestration\t'"$v"''',
            r"""bash -c $'\norca\torchestration\tworker\x2dstart\t--spec-file\tbad.md'""",
            r"""sh -c 'set -- $(printf "\norca\torchestration\t$v"); "$@"'""",
            r"""sh -c 'set -- $(printf "\norca\torchestration\tworker\055start\t--spec-file\tbad.md"); "$@"'""",
            r'''bash -c "$(printf '\040orca\040orchestration\040')$v"''',
            r'''bash -c $'\orca\t\orchestration\t'"$v"''',
            r"bash -c \orca\ \orchestration\ \$0\ \$1\ \$2 $v",
            r'''bash -c $'/c/tools/orca\t\orchestration\t'"$v"''',
            r'''bash -c $'$o\t\orchestration\t'"$v"''',
            r'''bash -c $'\x6frca\t\orchestration\t'"$v"''',
            r'''bash -c $'\157rca\t\orchestration\t'"$v"''',
            r'''bash -c "$(printf '\x6frca \orchestration\040')$v"''',
            r'''bash -c "$(printf '%s \orchestration\040' "$o")$v"''',
        ):
            for reader, options in all_runtimes:
                with self.subTest(command=command, reader=reader, runtime=options["runtime"]):
                    output = self.decision(reader, command, **options)
                    self.assertEqual(output["decision"], "deny", output)

    def test_program_paths_stay_denied_137(self):
        spec_arg = f"--spec-file '{bad_backslash_spec}'"
        exe = rf"C:\tools\orca\orca.exe orchestration worker-start {spec_arg}"
        called = f'& "$HOME/.local/orca-cli/bin/orca" orchestration task-create {spec_arg}'
        after_path = rf"Get-Content C:\tools\orca\notes.md; orca orchestration worker-start {spec_arg}"
        for command, hint in (
            (exe, "Allowed edit surfaces"),
            (called, carrier_hint),
            (after_path, "Allowed edit surfaces"),
        ):
            for options in powershell_runtimes:
                with self.subTest(command=command, runtime=options["runtime"]):
                    self.deny("win32", command, hint, **options)

    def test_batch_mentions_skip_decoy_allowance_137(self):
        for command in (
            "p=/c/tools/orca.cmd/; ${p%/} %v%",
            "$(dirname /c/tools/orca.cmd/x) %v%",
            "p=/c/tools/orca.bat/; ${p%/} %v%",
        ):
            with self.subTest(command=command):
                output = self.decision("win32", command, runtime="claude")
                self.assertEqual(output["decision"], "deny", output)

    def test_file_writing_lines_name_the_file_tool_137(self):
        send = ('orca orchestration send --to bot:x --type status --subject "ws: done" '
                "--body-file C:/t/body.md --json")
        for value in ("@'\nStatus: done\n'@", "'He said \"done\"'"):
            with self.subTest(value=value):
                self.deny("win32", f"Set-Content -Path C:/t/body.md -Value {value}\n{send}", file_tool_hint,
                          runtime="claude", tool="PowerShell")
        self.deny("win32", "rg -n 'orca (skills|orchestration)' scripts\ngit ls-files | Select-String 'guard|hook'\n"
                  "Get-Content scripts/pre-tool-use.py -TotalCount 85\norca skills get orchestration",
                  file_tool_hint, runtime="codex")
        self.deny("win32", "cat > /tmp/spec.md <<'EOF'\n# Task\nbash tests/run.sh\n"
                  "When done, report with orca orchestration send --to bot:x.\nEOF",
                  file_tool_hint, runtime="claude")

    def test_git_bash_crlf_continuations_152(self):
        continuation = "\\\r\n"
        scope = f"orch{continuation}estration"
        for command in (
            f"echo orchestration\r\nor{continuation}ca {scope} worker-start --spec-file bad.md",
            f"orca skills get orchestration; or{continuation}ca {scope} "
            f"worker{continuation}-start --spec-file bad.md",
        ):
            with self.subTest(command=command):
                self.deny("win32", command, "cannot read spec file", runtime="claude")
        self.allow("win32", f"orca orchestration worker-start {continuation}--spec-file valid.md", runtime="claude")
        self.deny("win32", f"orca orchestration worker-start {continuation}--spec-file '{bad_backslash_spec}'",
                  "Allowed edit surfaces", runtime="claude")

    def test_shell_in_output_process_substitution_is_denied_152(self):
        self.deny("linux", "orca orchestration check > >(bash)", nested_hint)

    def test_split_and_wrapped_batch_names_152(self):
        for suffix in ("cmd", "bat"):
            for command in (
                f"p=/c/tools/orca/; ${{p%/}}.{suffix} %v%",
                f"p=/c/tools/orca.{suffix}/; bash -c '${{p%/}} %v%'",
                f"cmd /c /c/tools/orca.{suffix}/.. %v%",
            ):
                with self.subTest(command=command):
                    self.deny("win32", command, "invoke orca directly", runtime="claude")
        for command in (
            "cmd //c orca.cmd --help",
            "bash tests/run.sh 2>&1 | grep orca.cmd",
            '"$HOME/orca/ws/build.cmd" --target "release"',
        ):
            with self.subTest(command=command):
                self.allow("win32", command, runtime="claude")

    def test_input_process_substitution_is_not_a_pipe_152(self):
        for command in ("orca orchestration check --json < <(bash gen.sh)",
                        "orca orchestration check | diff - <(bash gen.sh)"):
            with self.subTest(command=command):
                self.allow("linux", command, runtime="claude")

    def test_batch_mentions_in_plain_arguments_stay_allowed_152(self):
        for command in ("git commit -m 'docs: explain orca.cmd shims | wrappers'",
                        "grep -n 'orca.cmd|orca.bat' README.md",
                        '"$HOME/build".cmd --target "release"'):
            with self.subTest(command=command):
                self.allow("win32", command, runtime="claude")

    def test_linux_bash_keeps_backslash_cr_lf_unjoined_152(self):
        self.allow("linux", "orca orchestration worker-\\\r\nstart --spec-file bad.md", runtime="claude")

    def test_decoy_only_lines_allowed_on_linux_readers_153(self):
        worker = "orca orchestration worker-start --spec-file bad.md"
        for allowed in (
            "orca skills get orchestration > /tmp/o.md 2>&1; wc -l /tmp/o.md; bash -c 'wc -l /tmp/o.md'",
            "(cat /home/u/.agents/skills/orchestration/SKILL.md); sh -c 'ls'",
        ):
            for reader, options in linux_runtimes:
                with self.subTest(allow=allowed, runtime=options["runtime"]):
                    self.allow(reader, allowed, **options)
                with self.subTest(deny=allowed, runtime=options["runtime"]):
                    self.deny(reader, f"{allowed}; {worker}", nested_hint, **options)

    def test_file_writing_lines_name_the_file_tool_on_linux_readers_153(self):
        command = ("cat > /tmp/spec.md <<'EOF'\n# Task\nbash tests/run.sh\n"
                   "When done, report with orca orchestration send --to bot:x.\nEOF")
        for reader, options in linux_runtimes:
            with self.subTest(runtime=options["runtime"]):
                self.deny(reader, command, file_tool_hint, **options)

    def test_evaluators_after_a_decoy_stay_denied_153(self):
        for command, hint, runtimes in (
            ('orca skills get orchestration > o.sh; eval "$(cat o.sh)"', nested_hint,
             (*linux_runtimes, ("win32", {"runtime": "claude"}))),
            ("orca skills get orchestration > o.ps1; Invoke-Expression (Get-Content o.ps1)", carrier_hint,
             windows_runtimes),
        ):
            for reader, options in runtimes:
                with self.subTest(command=command, runtime=options["runtime"]):
                    self.deny(reader, command, hint, **options)

    def test_prefixed_segments_stay_denied_153(self):
        for segment in ("my-orchestration", "my-orca"):
            with self.subTest(segment=segment):
                for options in powershell_runtimes:
                    self.deny("win32", f"(Get-Item C:/x/{segment}/orchestration/y.md).Name", plain_hint, **options)
                for reader, options in linux_runtimes:
                    self.deny(reader, f"cat /x/{segment}/orchestration/y.md; bash -c 'ls'", nested_hint,
                              **options)

    def test_skill_statement_redirections_stay_allowed_153(self):
        for redirect in ("*> o.md", ">> o.md", "< /dev/null", "> 'skill notes.md'", '> "skill notes.md"',
                         r"> out\o.md", "> $HOME/o.md"):
            command = f"orca skills get orchestration {redirect}; bash -c 'wc -l o.md'"
            for reader, options in all_runtimes:
                with self.subTest(redirect=redirect, reader=reader, runtime=options["runtime"]):
                    self.allow(reader, command, **options)

    def test_split_scope_word_is_checked_176(self):
        git_bash = (("win32", {"runtime": "claude"}),)
        quoted = ("orch''estration", 'orch""estration')
        for scopes, runtimes, hint in (
            ((*quoted, "orch\\\nestration"), linux_runtimes + git_bash, "Allowed edit surfaces"),
            (("orch\\\r\nestration",), git_bash, "Allowed edit surfaces"),
            ((*quoted, "orc`hestration"), windows_runtimes, launch_text_hint),
        ):
            for scope in scopes:
                command = f"orca {scope} worker-start --spec-file '{bad_backslash_spec}'"
                for reader, options in runtimes:
                    with self.subTest(command=command, reader=reader, runtime=options["runtime"]):
                        self.deny(reader, command, hint, **options)

    def test_split_scope_word_in_nested_shell_is_denied_176(self):
        command = f"""bash -c "orca orch''estration worker-start --spec-file '{bad_backslash_spec}'" """
        for reader, options in all_runtimes:
            with self.subTest(reader=reader, runtime=options["runtime"]):
                self.deny(reader, command, nested_hint, **options)

    def test_worker_start_retry_of_206(self):
        bash_runtimes = linux_runtimes + (("win32", {"runtime": "claude"}),)
        retry_hint = "add --task <task_id> naming the failed Task"
        for reader, options in all_runtimes:
            for command in (
                "orca orchestration worker-start --task task_x --retry-of ctx_x --terminal term_x",
                "orca orchestration worker-start --retry-of ctx_x --task task_x --terminal term_x",
                "orca orchestration worker-start --task task_x --retry-of ctx_x --agent claude --worktree wt_x",
                "orca orchestration worker-start --task task_x --retry-of=ctx_x --terminal term_x --json",
                "orca orchestration --json worker-start --retry-of ctx_x --task task_x --terminal term_x",
                "orca orchestration worker-start --task task_x --terminal term_x",
                "orca orchestration task-create --retry-of ctx_x --help",
            ):
                with self.subTest(allow=command, reader=reader, runtime=options["runtime"]):
                    self.allow(reader, command, **options)
            for command, hint in (
                ("orca orchestration worker-start --retry-of ctx_x --terminal term_x", retry_hint),
                ("orca orchestration worker-start --retry-of=ctx_x --terminal term_x --json", retry_hint),
                ("orca orchestration --json worker-start --retry-of ctx_x --terminal term_x", retry_hint),
                ("orca orchestration worker-start --retry-of= --terminal term_x", retry_hint),
                ("orca orchestration worker-start --retry-of ctx_x --spec-file valid.md",
                 "--retry-of cannot be combined with --spec-file"),
                ("orca orchestration worker-start --spec-file valid.md --retry-of ctx_x",
                 "--retry-of cannot be combined with --spec-file"),
                ("orca orchestration worker-start --retry-of ctx_x --spec '# Role: explore'",
                 "--retry-of cannot be combined with --spec"),
                ("orca orchestration task-create --retry-of ctx_x --task-title 'T1 write: example'",
                 "--retry-of is only valid on worker-start"),
                ("orca orchestration task-create --retry-of ctx_x --spec-file valid.md",
                 "--retry-of is only valid on worker-start"),
                ("orca orchestration task-create --task task_x --task-title 'T1 write: example'",
                 "expected a spec file or inline spec"),
                ("orca orchestration worker-start --retry-of", "--retry-of needs a value"),
                ("orca orchestration worker-start --retry-of --terminal term_x", "--retry-of needs a value"),
                ("orca orchestration worker-start --task task_x --retry-of= --terminal term_x",
                 "--retry-of needs a non-empty value"),
            ):
                with self.subTest(deny=command, reader=reader, runtime=options["runtime"]):
                    output = self.decision(reader, command, **options)
                    self.assertEqual(output["decision"], "deny", output)
                    self.assertIn(hint, output["reason"])
                    if "--retry-of" in command:
                        self.assertNotIn("Pass a readable file with a literal spec path to --spec-file", output["reason"])
        for reader, options in bash_runtimes:
            for command in (
                "orca orchestration worker-start --task task_x --retry-of $d --terminal term_x",
                "orca orchestration worker-start --task $d --terminal term_x",
            ):
                with self.subTest(bash_dynamic_allow=command, reader=reader, runtime=options["runtime"]):
                    self.allow(reader, command, **options)
            for command, hint in (
                ("orca orchestration worker-start --retry-of '' --terminal term_x", retry_hint),
                ("orca orchestration worker-start --retry-of $d --terminal term_x", retry_hint),
                ("orca orchestration worker-start --task task_x --retry-of '' --terminal term_x",
                 "--retry-of needs a non-empty value"),
                ("orca orchestration worker-start --retry-of $d --spec-file valid.md",
                 "--retry-of cannot be combined with --spec-file"),
            ):
                with self.subTest(bash_deny=command, reader=reader, runtime=options["runtime"]):
                    output = self.decision(reader, command, **options)
                    self.assertEqual(output["decision"], "deny", output)
                    self.assertIn(hint, output["reason"])
                    self.assertNotIn("Pass a readable file with a literal spec path to --spec-file", output["reason"])
        for reader, options in windows_runtimes:
            for command in (
                "orca orchestration worker-start --retry-of '' --terminal term_x",
                "orca orchestration worker-start --retry-of $d --terminal term_x",
                "orca orchestration worker-start --task task_x --retry-of $d --terminal term_x",
                'orca orchestration worker-start --retry-of "$d" --terminal term_x',
                "orca orchestration worker-start --task $d --terminal term_x",
                'orca orchestration worker-start --task "$d" --terminal term_x',
            ):
                with self.subTest(ps_deny=command, runtime=options["runtime"]):
                    self.deny(reader, command, "keep launch verbs out of the line", **options)


unittest.main(verbosity=2)
PY
