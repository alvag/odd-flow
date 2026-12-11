#!/usr/bin/env bash
set -eu

platform=$(python3 -I -c 'import sys; print(sys.platform)')
if [[ "$platform" != win32 ]]; then
  echo "SKIP win-cp1252-output-check: Windows only"
  exit 77
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
unset PYTHONUTF8

cat >"$scratch/orca" <<'SH'
#!/bin/sh
case "$1 $2" in
  "terminal list") echo '{"ok":true,"result":{"visualLayouts":[]}}' ;;
  "terminal split") echo '{"ok":true,"result":{"split":{"handle":"term_new"}}}' ;;
  "terminal set-pane-title") printf 'title refused: %b\n' "$TEST_VALUE" >&2; exit 1 ;;
  "agent installed") printf '{"agents":[{"id":"claude"},{"id":"agent-%b"}]}\n' "$TEST_VALUE" ;;
  "plugin list") printf '{"ok":true,"result":{"plugins":[{"pluginKey":"local.odd-flow-profiles","version":"%s","status":"errored","error":"plugin refused: marker-%b"}]}}\n' "$ORCA_VERSION" "$TEST_VALUE" ;;
  *) exit 99 ;;
esac
SH
printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$scratch/orca")" >"$scratch/orca.cmd"

python3 -I - "$root" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

root, scratch = map(Path, sys.argv[1:])
sys.argv[1:] = []
scripts = root / "skills/odd-flow/scripts"
env = {
    key: str(scratch)
    for key in ("HOME", "USERPROFILE", "ODD_FLOW_HOME", "APPDATA", "LOCALAPPDATA",
                "XDG_CONFIG_HOME", "CODEX_HOME", "TMP", "TEMP")
}
env.update(
    PATH=os.environ["PATH"], SystemRoot=os.environ["SYSTEMROOT"],
    ORCA_CLI_COMMAND=str(scratch / "orca.cmd"), ORCA_TERMINAL_HANDLE="term_parent",
    ORCA_VERSION=json.loads((root / "orca-plugin/orca-plugin.json").read_bytes())["version"],
)
(scratch / "profiles.json").write_text(
    '{"default":"test","profiles":{"test":{"write":{"agent":"claude"}}}}', encoding="utf-8",
)

# Isolated mode ignores PYTHONIOENCODING. Set the code page before running the
# real CLI so the test also works on hosts whose Windows ANSI code page differs.
cp1252_cli = """
import runpy
import sys

sys.stdout.reconfigure(encoding="cp1252", errors=sys.argv[1])
sys.stderr.reconfigure(encoding="cp1252", errors=sys.argv[2])
sys.argv = sys.argv[3:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
invalid = r"\0377"
clock = r"\0342\0217\0260"
accent = r"\0303\0251"
pane = ("pane.py", "open", "--role", "write", "--title", "Worker", "--cols", "160")


class Cp1252OutputCheck(unittest.TestCase):
    def run_cli(self, command, value, stdout=subprocess.PIPE, *, extra_env=None,
                handlers=("strict", "strict"), exit_code=0):
        done = subprocess.run(
            [sys.executable, "-I", "-c", cp1252_cli, *handlers,
             str(scripts / command[0]), *command[1:]],
            cwd=scratch, env=dict(env, TEST_VALUE=value, **(extra_env or {})), stdout=stdout,
            stderr=subprocess.PIPE, timeout=15,
        )
        self.assertNotIn(b"UnicodeEncodeError", done.stderr)
        self.assertEqual(done.returncode, exit_code, done.stderr)
        return done.stderr if exit_code else done.stdout

    def other_cli(self, name, character, value, *flags, **kwargs):
        marker = "marker-" + character
        if name == "init.py":
            command = (name, "plan", "--mode", "organic", "--target", str(scratch / (marker + ".md")))
        elif name == "install_check.py":
            child_env = {**env, "PATH": str(scratch)}
            return self.run_cli((name, *flags), value, extra_env=child_env, **kwargs)
        elif name == "surface.py":
            spec = scratch / "spec.md"
            spec.write_text(f"## Allowed edit surfaces\n{marker}.md\n", encoding="utf-8")
            command = (name, "check", str(spec))
        else:
            return self.run_cli((name, *flags), value, extra_env={"CODEX_THREAD_ID": marker}, **kwargs)
        return self.run_cli(command, value, **kwargs)

    def test_other_clis_replace_unencodable_text(self):
        for name in ("init.py", "install_check.py", "surface.py", "context.py"):
            with self.subTest(name=name):
                self.assertIn(rb"marker-\u23f0", self.other_cli(name, "\u23f0", clock))

    def test_other_clis_keep_encodable_bytes_and_nonraising_handlers(self):
        for name in ("init.py", "install_check.py", "surface.py", "context.py"):
            with self.subTest(name=name):
                self.assertIn(b"marker-\xe9", self.other_cli(name, "\xe9", accent))
                self.assertIn(b"marker-?", self.other_cli(
                    name, "\u23f0", clock, handlers=("replace", "ignore"),
                ))

    def test_init_error_preserves_stderr_handler(self):
        target = scratch / "marker-\u23f0"
        target.mkdir()
        command = ("init.py", "plan", "--target", str(target))
        for handler, expected in (("strict", rb"marker-\u23f0"), ("replace", b"marker-?")):
            with self.subTest(handler=handler):
                stderr = self.run_cli(command, clock, handlers=("strict", handler), exit_code=2)
                self.assertIn(expected + b" is not a regular file", stderr)

    def test_other_clis_preserve_original_json_characters(self):
        output = self.other_cli("install_check.py", "\u23f0", clock, "--json")
        self.assertIn(rb"marker-\u23f0", output)
        orca = next(row for row in json.loads(output.decode("ascii"))["installs"] if row["runtime"] == "orca")
        self.assertEqual(orca["plugin_error"], "plugin refused: marker-\u23f0")
        output = self.other_cli("context.py", "\u23f0", clock, "--json")
        self.assertIn(rb"marker-\u23f0", output)
        self.assertIn("no rollout for thread marker-\u23f0", json.loads(output.decode("ascii"))["reason"])

    def test_pane_replaces_unencodable_title_errors(self):
        for value, escaped in ((invalid, rb"\ufffd"), (clock, rb"\u23f0")):
            with self.subTest(value=value):
                output = self.run_cli(pane, value)
                self.assertIn(b"pane: split-right term_new:", output)
                self.assertIn(b"title refused: " + escaped + b" |", output)

    def test_profile_replaces_unencodable_agent_ids(self):
        for command, expected in (
            ("check", rb"Orca agents: agent-\u23f0, claude"),
            ("discover", rb"agent-\u23f0: agent default model only"),
        ):
            with self.subTest(command=command):
                self.assertIn(expected, self.run_cli(("profile.py", command), clock))

    def test_profile_preserves_nonraising_output_handlers(self):
        probe = r"""
import runpy
import sys

path, stdout_errors, stderr_errors = sys.argv[1:]
assert sys.stderr.errors == "backslashreplace", sys.stderr.errors
sys.stdout.reconfigure(encoding="cp1252", errors=stdout_errors or sys.stdout.errors)
sys.stderr.reconfigure(encoding="cp1252", errors=stderr_errors or sys.stderr.errors)
result = runpy.run_path(path)["main"](["use", "missing-\u23f0"])
print(sys.stdout.errors, sys.stderr.errors, "clock-\u23f0")
sys.exit(result)
"""
        for handlers, expected_stdout, expected_name in (
            (("", ""), rb"backslashreplace backslashreplace clock-\u23f0", rb"missing-\u23f0"),
            (("strict", "strict"), rb"backslashreplace backslashreplace clock-\u23f0", rb"missing-\u23f0"),
            (("ignore", "replace"), b"ignore replace clock-", b"missing-?"),
        ):
            with self.subTest(handlers=handlers):
                done = subprocess.run(
                    [sys.executable, "-I", "-c", probe, str(scripts / "profile.py"), *handlers],
                    cwd=scratch, env=env, capture_output=True, timeout=15,
                )
                self.assertEqual(done.returncode, 2, done.stderr)
                self.assertIn(b"odd-flow: profile '" + expected_name + b"' is not defined", done.stderr)
                self.assertEqual(done.stdout.strip(), expected_stdout)

    def test_json_preserves_original_characters(self):
        for value, character, escaped in (
            (invalid, "\ufffd", rb"\ufffd"), (clock, "\u23f0", rb"\u23f0"),
        ):
            with self.subTest(value=value):
                output = self.run_cli((*pane, "--json"), value)
                self.assertIn(escaped, output)
                self.assertEqual(
                    json.loads(output.decode("ascii"))["title_error"],
                    f"Orca terminal set-pane-title: title refused: {character}",
                )
        output = self.run_cli(("profile.py", "discover", "--json"), clock)
        self.assertIn(rb"\u23f0", output)
        self.assertEqual([a["id"] for a in json.loads(output.decode("ascii"))["agents"]],
                         ["claude", "agent-\u23f0"])

    def test_encodable_text_keeps_cp1252_bytes(self):
        self.assertIn(b"title refused: \xe9 |", self.run_cli(pane, accent))
        self.assertIn(b"agent-\xe9: agent default model only",
                      self.run_cli(("profile.py", "discover"), accent))

    def test_output_is_the_same_in_a_pipe_and_a_file(self):
        output_file = scratch / "stdout.bin"
        for command in (pane, ("profile.py", "discover")):
            with self.subTest(command=command[0]):
                piped = self.run_cli(command, clock)
                with output_file.open("wb") as stdout:
                    self.run_cli(command, clock, stdout=stdout)
                self.assertEqual(output_file.read_bytes(), piped)

    def test_verify_delta_distinguishes_unencodable_names(self):
        repo = scratch / "delta-repo"
        git_env = {
            **env,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CEILING_DIRECTORIES": str(scratch),
        }

        def git(*args):
            return subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                env=git_env, check=True, capture_output=True,
            )

        subprocess.run(["git", "init", "-q", str(repo)], env=git_env, check=True, capture_output=True)
        (repo / "base.py").write_text("base\n", encoding="utf-8")
        git("add", "-A")
        git("commit", "-q", "-m", "base")
        (repo / "verified.py").write_text("one\n", encoding="utf-8")
        git("add", "-A")
        git("commit", "-q", "-m", "verified unit")
        candidate = git("rev-parse", "HEAD").stdout.decode("ascii").strip()

        shas = []
        for name, subject in (
            ("\u65e5\u672c.py", "add \u65e5\u672c"),
            ("\u6771\u4eac.py", "add \u6771\u4eac"),
            ("caf\xe9.py", "add caf\xe9"),
        ):
            (repo / name).write_text(f"{subject}\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "-q", "-m", subject)
            shas.append(git("rev-parse", "--short", "HEAD").stdout.decode("ascii").strip().encode("ascii"))

        done = subprocess.run(
            [sys.executable, "-I", "-c", cp1252_cli, "strict", "strict",
             str(scripts / "verify_delta.py"), candidate],
            cwd=repo, env=git_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15,
        )
        self.assertNotIn(b"UnicodeEncodeError", done.stderr)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertEqual(done.stderr, b"")
        lines = done.stdout.replace(b"\r\n", b"\n").splitlines()
        self.assertEqual(
            lines,
            [
                b"unverified commits:",
                b"  " + shas[2] + b" add caf\xe9",
                b"  " + shas[1] + rb" add \u6771\u4eac",
                b"  " + shas[0] + rb" add \u65e5\u672c",
                b"unverified paths:",
                b"  caf\xe9.py",
                rb"  \u65e5\u672c.py",
                rb"  \u6771\u4eac.py",
            ],
        )


unittest.main()
PY
