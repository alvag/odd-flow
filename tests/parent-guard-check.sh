#!/usr/bin/env bash
# Exercise the Claude Code hooks through stdin with isolated state.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" python3 -I -B - "$ROOT" "$T" <<'PY'
import hashlib
import importlib.util
import json
import os
import stat
import subprocess
import sys
import time
from pathlib import Path
from unittest.mock import patch

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
home, temp, data, profiles = (scratch / name for name in ("home", "temp", "data", "profiles"))
workspace, folder = (scratch / name for name in ("workspace", "folder"))
for directory in (home, temp, data, profiles, workspace / "src", folder / "src"):
    directory.mkdir(parents=True)
env = {
    "PATH": os.environ["PATH"],
    "HOME": str(home),
    "TMPDIR": str(temp),
    "CLAUDE_PLUGIN_DATA": str(data),
    "ODD_FLOW_HOME": str(profiles),
    "ODD_FLOW_STATE_DIR": str(scratch),
}
if os.name == "nt":
    env["SystemRoot"] = os.environ["SystemRoot"]
(profiles / "profiles.json").write_text('{"default":"A","profiles":{"A":{}}}')
subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)
subprocess.run(
    [sys.executable, "-I", str(root / "skills/odd-flow/scripts/profile.py"),
     "session-mode", "full-delegation"],
    env={**env, "CLAUDE_CODE_SESSION_ID": "parent"}, check=True, capture_output=True,
)
(workspace / "odd/tasks/nested").mkdir(parents=True)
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

failed = 0


def check(label, actual, expected=None, reason=()):
    global failed
    try:
        assert actual.returncode == 0 and not actual.stderr
        if expected is None:
            assert not actual.stdout
        else:
            output = json.loads(actual.stdout)["hookSpecificOutput"]
            assert output["hookEventName"] == "PreToolUse"
            assert output["permissionDecision"] == expected
            assert all(part in output["permissionDecisionReason"] for part in reason)
    except (AssertionError, ValueError, KeyError):
        failed += 1
        print(f"FAIL {label}: expected {expected or 'silence'} {reason}, got {actual!r}")
    else:
        print(f"PASS {label}")


WORKER_LINE = "You are a dispatched worker. Follow your spec's role rules, not the coordinator rules from session start."


def check_worker_line(label, actual):
    global failed
    try:
        assert actual.returncode == 0 and not actual.stderr
        assert json.loads(actual.stdout)["hookSpecificOutput"]["additionalContext"] == WORKER_LINE
    except (AssertionError, ValueError, KeyError):
        failed += 1
        print(f"FAIL {label}: expected the worker line, got {actual!r}")
    else:
        print(f"PASS {label}")


def hook(script, payload, **overrides):
    settings = {key: value for key, value in (env | overrides).items() if value is not None}
    return subprocess.run(
        [sys.executable, "-I", str(root / "scripts" / script)], cwd=scratch, env=settings,
        input=json.dumps(payload), capture_output=True, text=True, timeout=12,
    )


def prompt(session, value, **overrides):
    return hook("prompt-submit.py", {"session_id": session, "prompt": value}, **overrides)


def edit(target, tool="Edit", session="parent", cwd=workspace / "src", agent_id="", **overrides):
    field = "notebook_path" if tool == "NotebookEdit" else "file_path"
    return hook("pre-tool-use.py", {
        "tool_name": tool, "tool_input": {} if target is None else {field: target},
        "session_id": session, "cwd": str(cwd), "agent_id": agent_id,
    }, **overrides)


full = {"ODD_ORCHESTRATOR_MODE": "full-delegation"}
for tool in ("Edit", "Write", "NotebookEdit"):
    check(f"S1/S5 {tool} uses payload session binding and Git top level",
          edit("../code", tool), "deny", ("../code", "bounded writer"))
check("S5 organic mode is silent", edit("code", session="organic"))
check("S5 unresolved mode is silent", edit("code", ODD_ORCHESTRATOR_MODE="invalid"))
check("S5 native subagent is exempt", edit("code", agent_id="agent-1"))

check("S4 organic prompt output stays silent", prompt("regular", "Hello"))
check("S4 repeats cannot mark an existing parent", prompt("regular", "# Role: write"))
check("S4 existing parent stays guarded", edit("code", session="regular", **full), "deny")
for session, first in (
    ("orca", "  You are working inside Orca, a multi-agent IDE.\nDispatch data"),
    ("lead", "Please carry out this task from my Orca coordinator by following the brief I pasted below."),
    ("started", "You are a worker started by Orca, the multi-agent IDE you are running in. Get your task from Orca by running `orca orchestration brief --dispatch ctx_0123456789abcdef`, then follow it."),
    ("../worker", "\n  # rOlE: WrItE\nTask"),
):
    check_worker_line(f"S3/S4 first prompt for {session} gives the worker line in organic mode",
                      prompt(session, first))
    check(f"S4 recognized worker is exempt: {session}", edit("code", session=session, **full))
check("S4 a role on a later line does not mark a session", prompt("not-role", "Hello\n# Role: write"))
check("S4 non-worker remains guarded", edit("code", session="not-role", **full), "deny")
preamble = "You are working inside Orca, a multi-agent IDE.\nDispatch data\n\n=== TASK ===\n"
wrapped = ("Please carry out this task from my Orca coordinator by following the brief I pasted below.\n\n"
           "<pasted_content id=\"7b53\">\nYou are working inside Orca, a multi-agent IDE.\nDispatch data\n\n"
           "=== TASK ===\n{}\n</pasted_content id=\"7b53\">\n")
for session, value, decision in (
    ("main-line", wrapped.format("# odd-flow: main\nImplement it."), "deny"),
    ("main-line-crlf", preamble.replace("\n", "\r\n") + "\r\n  # odd-flow: main  \r\nTask", "deny"),
    ("main-line-absent", wrapped.format("Implement it."), None),
    ("main-line-later", wrapped.format("Implement it.\n# odd-flow: main"), None),
    ("main-line-prose", wrapped.format("Add the # odd-flow: main line to the docs."), None),
    ("main-line-role", wrapped.format("# Role: write\n# odd-flow: main"), None),
    ("main-line-before-task", preamble.replace("Dispatch data", "# odd-flow: main") + "Task", None),
    ("main-line-case", preamble + "# Odd-Flow: Main\nTask", None),
    ("main-line-second-task", preamble + "Implement it.\n=== TASK ===\n# odd-flow: main", None),
    ("main-line-typed", "# odd-flow: main\nImplement it.", "deny"),
    ("main-typed", "Implement it.", "deny"),
):
    if decision is None:
        check_worker_line(f"S4 first prompt for {session} gives the worker line in organic mode",
                          prompt(session, value))
    else:
        check(f"S4 first prompt for {session} stays silent in organic mode", prompt(session, value))
    check(f"S4 guard decision for {session}", edit("code", session=session, **full), decision)
check("S5 marked write worker Bash command is allowed without action guard",
      hook("pre-tool-use.py", {
          "tool_name": "Bash", "tool_input": {"command": "git reset --hard"},
          "session_id": "../worker", "cwd": str(workspace / "src"), "agent_id": "",
      }, **full))
check("S5 marked write worker agent-config edit is allowed",
      edit("../.claude/settings.json", session="../worker", **full))
tokens = scratch / "worker-tokens"
if os.name == "nt":
    tokens.mkdir()
    system32 = Path(env["SystemRoot"]) / "System32"
    whoami = subprocess.run(
        [str(system32 / "whoami.exe"), "/user", "/fo", "csv", "/nh"],
        capture_output=True, timeout=10, check=True,
    )
    current_sid = whoami.stdout.strip().split(b'","')[1].rstrip(b'"').decode("ascii")

    def set_token_acl(*args):
        subprocess.run([str(system32 / "icacls.exe"), str(tokens), *args],
                       capture_output=True, timeout=10, check=True)

    set_token_acl("/inheritance:r", "/grant:r", "*S-1-5-18:(OI)(CI)F",
                  "*S-1-5-32-544:(OI)(CI)F", f"*{current_sid}:(OI)(CI)F")
else:
    tokens.mkdir(mode=0o700)

# Windows cannot create POSIX permission or ownership fixtures. Inject only that
# metadata into the POSIX validator; keep the actual marker and record I/O.
posix_fixture = """
import os, runpy, stat, sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

script, mode, identity = sys.argv[1:]
hooks = runpy.run_path(script)
tokens = Path(os.environ["ODD_FLOW_STATE_DIR"]) / "worker-tokens"
lstat = Path.lstat
os_fixture = SimpleNamespace(**vars(os))
os_fixture.name = "posix"
if identity == "missing":
    vars(os_fixture).pop("getuid", None)
else:
    os_fixture.getuid = lambda: lstat(tokens).st_uid + (identity == "foreign")

def with_mode(path):
    actual = lstat(path)
    if path != tokens:
        return actual
    return SimpleNamespace(st_uid=actual.st_uid, st_mode=stat.S_IFMT(actual.st_mode) | int(mode, 8))

with patch.dict(hooks["consume_worker_token"].__globals__, {"os": os_fixture}), patch.object(
    Path, "lstat", with_mode
):
    sys.exit(hooks["main"]())
"""


def fixture_prompt(code, session, value, settings, *args):
    return subprocess.run(
        [sys.executable, "-I", "-c", code, str(root / "scripts/prompt-submit.py"), *args],
        cwd=scratch, env=settings, capture_output=True, text=True, timeout=12,
        input=json.dumps({"session_id": session, "prompt": value}),
    )


def issue(token, role="write", age_ms=0):
    record = tokens / hashlib.sha256(token.encode("ascii")).hexdigest()
    with os.fdopen(os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
        json.dump({"role": role, "issuedAt": time.time_ns() // 1_000_000 - age_ms}, stream)
    return record


def marker_check(session, tail, expected=None, *, posix_mode=None, **overrides):
    value = "Updated Orca dispatch\n" + tail
    if posix_mode is None:
        result = prompt(session, value, **overrides)
    else:
        result = fixture_prompt(posix_fixture, session, value, env | overrides, oct(posix_mode), "current")
    if expected is None:
        check_worker_line(f"S8 {session} prompt gives the worker line", result)
    else:
        check(f"S8 {session} prompt stays silent", result)
    check(f"S8 {session} guard decision", edit("code", session=session, **full), expected)


def session_decision(session):
    marker = data / "prompt-sessions" / hashlib.sha256(session.encode("ascii")).hexdigest()
    return marker.read_text() if marker.is_file() else None


token = "1" * 32
record = issue(token)
marker_check("trailing-worker", f"\n  ODD-Flow-Worker: WrItE {token}  \n \t\n")
if record.exists():
    failed += 1
    print("FAIL S8 accepted token record was not removed")
else:
    print("PASS S8 accepted token record was removed")
marker_check("reused-token", f"odd-flow-worker: write {token}", "deny")

token = "b" * 32
record = issue(token)
dispatch_prefix = "You are working inside Orca, a multi-agent IDE.\n# Role: write\n\n"
dispatch = f"{dispatch_prefix}odd-flow-worker: write {token}"
for session in ("tokened-dispatch", "reused-tokened-dispatch"):
    check_worker_line(f"S8 {session} prompt gives the worker line", prompt(session, dispatch))
    check(f"S8 {session} is an exempt worker", edit("code", session=session, **full))
    if record.exists():
        failed += 1
        print(f"FAIL S8 {session} left the token record behind")
    else:
        print(f"PASS S8 {session} left no token record")
check("S17 copied marker prompt stays silent",
      prompt("copied-dispatch-marker", f"odd-flow-worker: write {token}"))
decision = session_decision("copied-dispatch-marker")
if decision == "parent":
    print("PASS S17 copied marker records the new session as parent")
else:
    failed += 1
    print(f"FAIL S17 copied marker: decision={decision}")
check("S17 copied marker leaves the new session guarded",
      edit("code", session="copied-dispatch-marker", **full), "deny")

token = f"{0x300:032x}"
record = issue(token)
check_worker_line("S8 tokened dispatch with a main line prompt gives the worker line",
      prompt("tokened-main-line", f"{preamble}# odd-flow: main\nodd-flow-worker: write {token}"))
check("S8 a valid token wins over the main line",
      edit("code", session="tokened-main-line", **full))

session = "no-getuid"
token = "bc" * 16
record = issue(token)
value = f"{dispatch_prefix}odd-flow-worker: write {token}"
if os.name == "nt":
    result = fixture_prompt(posix_fixture, session, value, env | full, "700", "missing")
else:
    result = fixture_prompt("import os, runpy, sys; del os.getuid; "
                            "runpy.run_path(sys.argv[1], run_name='__main__')", session, value, env | full)
decision = session_decision(session)
expected_context = {"hookSpecificOutput": {
    "hookEventName": "UserPromptSubmit",
    "additionalContext": "You are a dispatched worker. Follow your spec's role rules, "
                         "not the coordinator rules from session start.",
}}
if (decision == "worker" and record.is_file() and result.returncode == 0 and not result.stderr
        and result.stdout == json.dumps(expected_context) + "\n"):
    print("PASS S8/S12 without getuid: worker fallback and first-prompt context, token record kept")
else:
    failed += 1
    print(f"FAIL S8/S12 without getuid: decision={decision!r}, record exists={record.is_file()}, {result!r}")

spec = importlib.util.spec_from_file_location("prompt_submit", root / "scripts/prompt-submit.py")
prompt_submit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prompt_submit)
now_ms = 1_700_000_000_000
with patch.dict(os.environ, {"ODD_FLOW_STATE_DIR": str(scratch)}), patch.object(
    time, "time_ns", return_value=now_ms * 1_000_000
):
    for digit, age_ms, accepted in (
        ("c", 900_000, True),
        ("d", 900_001, False),
        ("e", -60_000, True),
        ("f", -60_001, False),
    ):
        token = digit * 32
        record = issue(token, age_ms=age_ms)
        actual = prompt_submit.consume_worker_token(f"odd-flow-worker: write {token}")
        if actual is accepted and record.exists() is (not accepted):
            print(f"PASS S8 token age {age_ms} ms: accepted={accepted}")
        else:
            failed += 1
            print(f"FAIL S8 token age {age_ms} ms: accepted={actual}, record exists={record.exists()}")

marker_check("bare-marker", "odd-flow-worker: write", "deny")
for session, digit, role, age_ms in (
    ("wrong-role", "2", "verify", 0),
    ("expired-token", "3", "write", 16 * 60_000),
    ("future-token", "4", "write", -120_000),
    ("malformed-token", "A", "write", 0),
):
    token = digit * 32
    issue(token, role, age_ms)
    marker_check(session, f"odd-flow-worker: write {token}", "deny")
marker_check("missing-record", f"odd-flow-worker: write {'5' * 32}", "deny")

for session, tag_id, digit in (
    ("wrapped-worker", '"ef22"', "6"),
    ("unquoted-wrapped-worker", "Brief_9-a", "7"),
):
    token = digit * 32
    issue(token)
    marker_check(session, f"<pasted_content id={tag_id}>\nTask text\n"
                 f"odd-flow-worker: write {token}\n \t\n</pasted_content id={tag_id}>\n")

wrapped = '<pasted_content id="ef22">\nTask text\n'
closing = '</pasted_content id="ef22">'
marker_check("wrapped-parent", wrapped + closing, "deny")
for i, (session, before, after) in enumerate((
    ("non-trailing-marker", "", "\nTask text"),
    ("double-closing", wrapped, "\n" + closing + "\n" + closing),
    ("fenced-marker", "Look:\n```\n", "\n```\n"),
    ("bad-tag-0", wrapped, '\n</pasted_content id="ef22>'),
    ("bad-tag-1", wrapped, '\n</pasted_content id=ef22">'),
    ("bad-tag-2", wrapped, '\n</pasted_content id="">'),
    ("bad-tag-3", wrapped, "\n</pasted_content>"),
    ("invalid-then-valid", f"odd-flow-worker: write {'5' * 32}\nodd-flow-worker: write\n", "\nTask text"),
)):
    # Each case needs its own token: a shared one would already be used.
    token = f"{0x100 + i:032x}"
    record = issue(token)
    marker_check(session, f"{before}odd-flow-worker: write {token}{after}")
    if record.exists():
        failed += 1
        print(f"FAIL {session} left the token record behind")
    else:
        print(f"PASS {session} left no token record")

first_token, second_token = f"{0x200:032x}", f"{0x201:032x}"
first_record, second_record = issue(first_token), issue(second_token)
marker_check("two-valid-markers", f"odd-flow-worker: write {first_token}\nodd-flow-worker: write {second_token}")
if not first_record.exists() and second_record.is_file():
    print("PASS one prompt consumes only its first valid token")
else:
    failed += 1
    print(f"FAIL one prompt consumes only its first valid token: first exists={first_record.exists()}, "
          f"second exists={second_record.exists()}")

body, built = scratch / "body.md", scratch / "built.md"
body.write_text("## Task\n\nEdit the file.\n\n## Allowed edit surfaces\n\nsrc/code.py\n", encoding="utf-8")
records_before = set(tokens.iterdir())
build = subprocess.run(
    [sys.executable, "-I", str(root / "skills/odd-flow/scripts/spec.py"), "build", "--worker-token",
     "--role", "write", "--body", str(body), "--out", str(built)],
    cwd=scratch, env=env, capture_output=True, text=True, timeout=12,
)
issued = set(tokens.iterdir()) - records_before
if build.returncode == 0 and len(issued) == 1:
    print("PASS spec.py --worker-token issues one record")
else:
    failed += 1
    print(f"FAIL spec.py --worker-token issues one record: {build!r}, issued={issued}")
surface = subprocess.run(
    [sys.executable, "-I", str(root / "skills/odd-flow/scripts/surface.py"), "check", str(built)],
    cwd=scratch, env=env, capture_output=True, text=True, timeout=12,
)
if surface.returncode == 0:
    print("PASS a tokened write spec passes surface.py check")
else:
    failed += 1
    print(f"FAIL a tokened write spec passes surface.py check: {surface!r}")
brief = built.read_text(encoding="utf-8") if built.is_file() else ""
check_worker_line("tokened spec wrapped by T3 prompt gives the worker line", prompt(
    "t3-built-spec",
    '<t3_code_instructions>\nUse the T3 tools.\n</t3_code_instructions>\n<user_request>\n'
    '[T3 Code: the agent in T3 thread "x" sent this message, not the user.]\n\n'
    f"{brief}</user_request><runtime_info>\nmacOS\n</runtime_info>"))
check("tokened spec wrapped by T3 marks an exempt worker", edit("code", session="t3-built-spec", **full))
if issued and not any(path.exists() for path in issued):
    print("PASS the wrapped spec consumes its token record")
else:
    failed += 1
    print(f"FAIL the wrapped spec consumes its token record: {issued}")

token = "8" * 32
record = issue(token)
trailing = f"odd-flow-worker: write {token}"
prompt("non-ascii-role", "# Role: rev" + chr(0x131) + "ew\nTask")
check("S11 a non-ASCII first-line role leaves the parent guarded",
      edit("code", session="non-ascii-role", **full), "deny")
review_token = "9" * 32
issue(review_token, "review")
marker_check("non-ascii-marker", f"odd-flow-worker: rev{chr(0x131)}ew {review_token}", "deny")
for i, tail in enumerate((f"odd-flow-worker: deploy {token}", trailing + " now",
                          "> " + trailing, f"odd-flow-worker:write {token}")):
    marker_check(f"bad-marker-{i}", tail, "deny")
prompt("late-marker", "Hello")
marker_check("late-marker", trailing, "deny")
if not record.is_file():
    failed += 1
    print("FAIL S8 a later prompt consumed the token record")
else:
    print("PASS S8 a later prompt did not consume the token record")

symlink_state = scratch / "symlink-state"
for session, pair, state_dir, mode in (
    ("relative-state-dir", "00", ".", 0o700),
    ("symlinked-worker-tokens", "aa", str(symlink_state), 0o700),
    ("loose-worker-tokens", "bb", str(scratch), 0o755),
    ("setgid-worker-tokens", "0c", str(scratch), 0o2700),
    ("sticky-worker-tokens", "0d", str(scratch), 0o1700),
):
    if session == "symlinked-worker-tokens":
        if symlink_skip:
            print(f"SKIP S8/S12 {session}: {symlink_skip}")
            continue
        symlink_state.mkdir()
        (symlink_state / "worker-tokens").symlink_to(tokens, target_is_directory=True)
    token = pair * 16
    record = issue(token)
    posix_mode = None
    if os.name == "nt":
        if mode == 0o755:
            set_token_acl("/grant", "*S-1-1-0:R")
        elif mode in (0o2700, 0o1700):
            posix_mode = mode
    else:
        if mode == 0o2700:
            os.chown(tokens, -1, os.getgid())
        tokens.chmod(mode)
        if mode == 0o2700 and stat.S_IMODE(tokens.lstat().st_mode) == 0o700:
            print(f"SKIP S8/S12 {session}: chmod(02700) left mode 0700 (setgid not retained)")
            continue
    marker_check(session, f"odd-flow-worker: write {token}", "deny",
                 ODD_FLOW_STATE_DIR=state_dir, posix_mode=posix_mode)
    decision = session_decision(session)
    if decision == "parent" and record.is_file():
        print(f"PASS S12 {session} records parent and keeps the token record")
    else:
        failed += 1
        print(f"FAIL S12 {session}: decision={decision}, record exists={record.is_file()}")
if os.name == "nt":
    set_token_acl("/remove:g", "*S-1-1-0")
else:
    tokens.chmod(0o700)

session = "foreign-owned-worker-tokens"
token = "0e" * 16
record = issue(token)
value = f"odd-flow-worker: write {token}"
if os.name == "nt":
    result = fixture_prompt(posix_fixture, session, value, env, "700", "foreign")
else:
    result = fixture_prompt("import os, runpy, sys; from unittest.mock import patch\n"
                            "with patch.object(os, 'getuid', return_value=os.getuid() + 1):\n"
                            "    runpy.run_path(sys.argv[1], run_name='__main__')", session, value, env)
check(f"S12 {session} prompt stays silent", result)
check(f"S12 {session} guard decision", edit("code", session=session, **full), "deny")
decision = session_decision(session)
if decision == "parent" and record.is_file():
    print(f"PASS S12 {session} records parent and keeps the token record")
else:
    failed += 1
    print(f"FAIL S12 {session}: decision={decision}, record exists={record.is_file()}")

check("S4 absent plugin data preserves prompt output",
      prompt("no-data", "# Role: write", CLAUDE_PLUGIN_DATA=None))
check("S4 absent plugin data does not mark",
      edit("code", session="no-data", CLAUDE_PLUGIN_DATA=None, **full), "deny")
check("S4 marker write failure preserves prompt output",
      prompt("no-write", "# Role: write", CLAUDE_PLUGIN_DATA=str(profiles / "profiles.json")))
check("S4 failed marker write does not mark",
      edit("code", session="no-write", CLAUDE_PLUGIN_DATA=str(profiles / "profiles.json"), **full), "deny")

check("S6 direct task Markdown is allowed", edit("../odd/tasks/task.md"))
check("S6 nested task Markdown is denied", edit("../odd/tasks/nested/task.md"), "deny")
if symlink_skip:
    print(f"SKIP S6 symlink resolves before checking task exception: {symlink_skip}")
else:
    (workspace / "odd/tasks/link.md").symlink_to(workspace / "src/code.py")
    check("S6 symlink resolves before checking task exception", edit("../odd/tasks/link.md"), "deny")
case_alias = workspace.with_name(workspace.name.upper())
if case_alias.is_dir() and case_alias.samefile(workspace):
    check("S6 a case alias of the workspace is still guarded",
          edit(str(case_alias / "code.py")), "deny")
check("S6 system temp outside the workspace is allowed", edit(str(temp / "scratch.md")))
outside = "/odd-flow-parent-guard-external.md"
check("S6/S7 non-temp external path asks for exact-diff confirmation",
      edit(outside), "ask", (outside, "named", "confirmed", "exact diff"))
check("S6 missing path allows", edit(None))
check("S6 non-string path allows", edit(7))
check("S6 non-Git workspace uses project directory",
      edit("../code", cwd=folder / "src", CLAUDE_PROJECT_DIR=str(folder)), "deny")
check("S6 non-Git workspace falls back to payload cwd", edit("code", cwd=folder / "src"), "deny")
check("S7 NUL-byte target allows", edit("bad\0path"))
resolve_witness = scratch / "s7-resolve-raised.log"
assert not resolve_witness.exists(), f"unexpected witness file: {resolve_witness}"
resolve_failure_fixture = """
import pathlib, runpy, sys
from unittest.mock import patch

script, marker, witness = sys.argv[1:]
real_resolve = pathlib.Path.resolve


def failing_resolve(self, *args, **kwargs):
    if self.name == marker:
        with open(witness, "a", encoding="utf-8") as handle:
            handle.write(f"{self}\\n")
        raise OSError("simulated resolution error")
    return real_resolve(self, *args, **kwargs)


with patch.object(pathlib.Path, "resolve", failing_resolve):
    runpy.run_path(script, run_name="__main__")
"""
check("S7 internal resolution error allows", subprocess.run(
    [sys.executable, "-I", "-c", resolve_failure_fixture,
     str(root / "scripts/pre-tool-use.py"), "boom-resolve.py", str(resolve_witness)],
    cwd=scratch, env=env | full, capture_output=True, text=True, timeout=12,
    input=json.dumps({
        "tool_name": "Edit", "tool_input": {"file_path": "boom-resolve.py"},
        "session_id": "parent", "cwd": str(workspace / "src"), "agent_id": "",
    }),
))
expected_resolve_target = str(workspace / "src" / "boom-resolve.py")
witness_lines = resolve_witness.read_text(encoding="utf-8").splitlines() if resolve_witness.is_file() else None
if witness_lines == [expected_resolve_target]:
    print("PASS S7 internal resolution error called patched Path.resolve")
else:
    failed += 1
    print(f"FAIL S7 internal resolution error witness: expected {[expected_resolve_target]!r}, got {witness_lines!r}")

check_worker_line("S5 write worker first prompt gives the worker line in organic mode",
      prompt("worker-state-check", "# Role: write\nTask"))
check("S5 write worker is exempt", edit("code", session="worker-state-check", **full))
actual_data_dirs = {entry.name for entry in data.iterdir()}
removed_data_dirs = {"worker-surfaces", "worker-roles", "worker-action-grants", "writer-launches"}
if actual_data_dirs != {"prompt-sessions", "session-modes"} or (actual_data_dirs & removed_data_dirs):
    failed += 1
    print(f"FAIL S5 plugin data dir holds only prompt-sessions and session-modes: {sorted(actual_data_dirs)}")
else:
    print("PASS S5 plugin data dir holds only prompt-sessions and session-modes")

if symlink_skip:
    print(f"SKIP symlink-entry checks: {symlink_skip}")
else:
    (workspace / "src/link_temp.txt").symlink_to(temp / "x.txt")
    (workspace / "odd/tasks/target_task.md").write_text("task")
    (workspace / "src/link_task.md").symlink_to(workspace / "odd/tasks/target_task.md")
    (workspace / "src/link_ext.txt").symlink_to("/odd-flow-fixture-external/denied.txt")
    (workspace / "odd/tasks/link_ext.md").symlink_to("/odd-flow-fixture-external/denied.txt")
    check("workspace symlink pointing into temp is denied", edit("link_temp.txt"), "deny")
    check("workspace symlink pointing to odd/tasks is denied", edit("link_task.md"), "deny")
    check("workspace symlink pointing to external is denied", edit("link_ext.txt"), "deny")
    check("odd/tasks symlink pointing to external asks",
          edit("../odd/tasks/link_ext.md"), "ask", ("named", "exact diff"))

scratch_under_system_temp = any(
    scratch.is_relative_to(Path(path).resolve()) for path in ("/tmp", "/private/tmp") if Path(path).exists()
)
isolated_temp_fixture = """
import runpy, sys
from pathlib import Path

script, temp_dir = sys.argv[1:]
sys.argv = [script]
ns = runpy.run_path(script)
ns["main"].__globals__["system_temp_roots"] = lambda: [Path(temp_dir).resolve()]
sys.exit(ns["main"]())
"""


def edit_isolated_temp(target, cwd=workspace / "src", **overrides):
    if not scratch_under_system_temp:
        return edit(target, cwd=cwd, **overrides)
    settings = {key: value for key, value in (env | overrides).items() if value is not None}
    payload = {
        "tool_name": "Edit", "tool_input": {"file_path": target},
        "session_id": "parent", "cwd": str(cwd), "agent_id": "",
    }
    return subprocess.run(
        [sys.executable, "-I", "-c", isolated_temp_fixture,
         str(root / "scripts/pre-tool-use.py"), str(temp)],
        cwd=scratch, env=settings, input=json.dumps(payload),
        capture_output=True, text=True, timeout=12,
    )


orca_scratch = scratch / "orca-scratch"
orca_scratch.mkdir()
(orca_scratch / "sub").mkdir()
check("ORCA_CHAT_SCRATCH_DIR file inside valid scratch is allowed",
      edit_isolated_temp(str(orca_scratch / "notes.md"), ORCA_CHAT_SCRATCH_DIR=str(orca_scratch)))
check("ORCA_CHAT_SCRATCH_DIR target with .. through scratch asks",
      edit_isolated_temp(str(orca_scratch / "sub/../notes.md"), ORCA_CHAT_SCRATCH_DIR=str(orca_scratch)),
      "ask", ("named", "exact diff"))
check("ORCA_CHAT_SCRATCH_DIR relative env value is not exempt",
      edit_isolated_temp(str(orca_scratch / "notes.md"), ORCA_CHAT_SCRATCH_DIR="orca-scratch"),
      "ask", ("named", "exact diff"))
check("ORCA_CHAT_SCRATCH_DIR ..-containing env value is not exempt",
      edit_isolated_temp(str(orca_scratch / "notes.md"),
                         ORCA_CHAT_SCRATCH_DIR=f"{orca_scratch}/../{orca_scratch.name}"),
      "ask", ("named", "exact diff"))
cloned_in_scratch = orca_scratch / "cloned-repo"
(cloned_in_scratch / "src").mkdir(parents=True)
subprocess.run(["git", "init", "-q", str(cloned_in_scratch)], env=env, check=True)
check("repo cloned inside ORCA_CHAT_SCRATCH_DIR stays guarded",
      edit_isolated_temp(str(cloned_in_scratch / "src/a.py"), cwd=cloned_in_scratch,
                         ORCA_CHAT_SCRATCH_DIR=str(orca_scratch)),
      "deny", ("bounded writer",))
if symlink_skip:
    print(f"SKIP ORCA_CHAT_SCRATCH_DIR symlink checks: {symlink_skip}")
else:
    orca_scratch_link = scratch / "orca-scratch-link"
    orca_scratch_link.symlink_to(orca_scratch, target_is_directory=True)
    (orca_scratch / "repo_link.py").symlink_to(workspace / "src/code.py")
    check("ORCA_CHAT_SCRATCH_DIR symlinked final component is not exempt",
          edit_isolated_temp(str(orca_scratch_link / "notes.md"),
                             ORCA_CHAT_SCRATCH_DIR=str(orca_scratch_link)),
          "ask", ("named", "exact diff"))
    check("symlink inside ORCA_CHAT_SCRATCH_DIR pointing into repo is denied",
          edit_isolated_temp(str(orca_scratch / "repo_link.py"),
                             ORCA_CHAT_SCRATCH_DIR=str(orca_scratch)),
          "deny", ("bounded writer",))

orca_scratch_case = orca_scratch.with_name(orca_scratch.name.upper())
if orca_scratch_case.is_dir() and orca_scratch_case.samefile(orca_scratch):
    check("ORCA_CHAT_SCRATCH_DIR case mismatch allows target inside scratch",
          edit_isolated_temp(str(orca_scratch / "notes.md"),
                             ORCA_CHAT_SCRATCH_DIR=str(orca_scratch_case)))
    check("ORCA_CHAT_SCRATCH_DIR target case alias inside scratch is allowed",
          edit_isolated_temp(str(orca_scratch_case / "notes.md"),
                             ORCA_CHAT_SCRATCH_DIR=str(orca_scratch)))
else:
    print("SKIP ORCA_CHAT_SCRATCH_DIR case mismatch: filesystem is case-sensitive")

check("ORCA_CHAT_SCRATCH_DIR set to repo root still denies workspace edit",
      edit_isolated_temp(str(workspace / "src/code.py"), cwd=workspace,
                         ORCA_CHAT_SCRATCH_DIR=str(workspace)),
      "deny", ("bounded writer",))
check("ORCA_CHAT_SCRATCH_DIR set to repo root still allows odd/tasks edit",
      edit_isolated_temp(str(workspace / "odd/tasks/task.md"), cwd=workspace,
                         ORCA_CHAT_SCRATCH_DIR=str(workspace)))
parent_with_repo = scratch / "scratch-parent-of-repo"
(parent_with_repo / "inner-repo/src").mkdir(parents=True)
subprocess.run(["git", "init", "-q", str(parent_with_repo / "inner-repo")], env=env, check=True)
check("ORCA_CHAT_SCRATCH_DIR containing repo denies repo edit",
      edit_isolated_temp(str(parent_with_repo / "inner-repo/src/code.py"),
                         cwd=parent_with_repo / "inner-repo",
                         ORCA_CHAT_SCRATCH_DIR=str(parent_with_repo)),
      "deny", ("bounded writer",))
check("ORCA_CHAT_SCRATCH_DIR containing repo does not exempt non-repo sibling",
      edit_isolated_temp(str(parent_with_repo / "notes.md"),
                         cwd=parent_with_repo / "inner-repo",
                         ORCA_CHAT_SCRATCH_DIR=str(parent_with_repo)),
      "ask", ("named", "exact diff"))
check("ORCA_CHAT_SCRATCH_DIR containing CLAUDE_PROJECT_DIR repo denies repo and asks outside",
      edit_isolated_temp(str(parent_with_repo / "notes.md"),
                         cwd=parent_with_repo,
                         CLAUDE_PROJECT_DIR=str(parent_with_repo / "inner-repo"),
                         ORCA_CHAT_SCRATCH_DIR=str(parent_with_repo)),
      "ask", ("named", "exact diff"))
nested_scratch = workspace / "nested-scratch"
(nested_scratch / "sub").mkdir(parents=True)
check("ORCA_CHAT_SCRATCH_DIR strictly nested inside repo allows scratch edit when cwd is inside",
      edit_isolated_temp(str(nested_scratch / "sub/notes.md"),
                         cwd=nested_scratch / "sub",
                         ORCA_CHAT_SCRATCH_DIR=str(nested_scratch)))
if workspace_case := workspace.with_name(workspace.name.upper()):
    if workspace_case.is_dir() and workspace_case.samefile(workspace):
        check("ORCA_CHAT_SCRATCH_DIR case-aliased to repo root still denies workspace edit",
              edit_isolated_temp(str(workspace / "src/code.py"), cwd=workspace,
                                 ORCA_CHAT_SCRATCH_DIR=str(workspace_case)),
              "deny", ("bounded writer",))

pre_spec = importlib.util.spec_from_file_location("pre_tool_use", root / "scripts/pre-tool-use.py")
pre_tool_use = importlib.util.module_from_spec(pre_spec)
pre_spec.loader.exec_module(pre_tool_use)

dedupe_dir = scratch / "dedupe-roots"
dedupe_dir.mkdir()
distinct_dirs = []
for idx in range(200):
    d = dedupe_dir / f"d{idx}"
    d.mkdir()
    distinct_dirs.append(d)
missing_a, missing_b = dedupe_dir / "missing-a", dedupe_dir / "missing-b"
alias_targets = [distinct_dirs[0]]
if not symlink_skip:
    alias_link = dedupe_dir / "alias-0"
    alias_link.symlink_to(distinct_dirs[0], target_is_directory=True)
    alias_targets.append(alias_link)
samefile_calls = 0
real_samefile = Path.samefile


def counting_samefile(self, other, *args, **kwargs):
    global samefile_calls
    samefile_calls += 1
    return real_samefile(self, other, *args, **kwargs)


dedupe_input = [*distinct_dirs, *distinct_dirs, *alias_targets, missing_a, missing_a, missing_b]
with patch.object(Path, "samefile", counting_samefile):
    deduped = pre_tool_use.dedupe_roots(dedupe_input)
expected_deduped = [*distinct_dirs, missing_a, missing_b]
if deduped == expected_deduped and samefile_calls == 0:
    print("PASS dedupe_roots preserves order, keeps unstatable paths, and avoids samefile")
else:
    failed += 1
    print(f"FAIL dedupe_roots: samefile_calls={samefile_calls}, len={len(deduped)}/{len(expected_deduped)}, "
          f"match={deduped == expected_deduped}")

with patch.dict(os.environ, {**env, "GIT_WORK_TREE": str(workspace)}), patch.object(
    pre_tool_use, "run_git", side_effect=subprocess.TimeoutExpired(["git"], 2)
):
    decision, reason = pre_tool_use.parent_edit_decision({
        "tool_name": "Edit", "tool_input": {"file_path": "code.py"},
        "session_id": "parent", "cwd": str(workspace / "src"), "agent_id": "",
    }, "file_path")
    env_timeout_result = pre_tool_use.env_workspace_root(workspace / "src")
if decision == "deny" and "bounded writer" in (reason or "") and env_timeout_result is None:
    print("PASS env_workspace_root TimeoutExpired returns None and preserves workspace deny")
else:
    failed += 1
    print(f"FAIL env_workspace_root TimeoutExpired: decision={decision!r}, reason={reason!r}, env={env_timeout_result!r}")

with patch.dict(os.environ, {**env, "GIT_WORK_TREE": str(workspace)}), patch.object(
    pre_tool_use, "run_git", side_effect=OSError("git missing")
):
    decision, reason = pre_tool_use.parent_edit_decision({
        "tool_name": "Edit", "tool_input": {"file_path": "code.py"},
        "session_id": "parent", "cwd": str(workspace / "src"), "agent_id": "",
    }, "file_path")
if decision == "deny" and "bounded writer" in (reason or ""):
    print("PASS env_workspace_root OSError preserves workspace deny")
else:
    failed += 1
    print(f"FAIL env_workspace_root OSError: decision={decision!r}, reason={reason!r}")

recorded_timeouts = []


def slow_run_git(args, *, cwd, env, timeout):
    recorded_timeouts.append(timeout)
    return subprocess.CompletedProcess(args, 1, b"", b"")


tick = {"now": 100.0}


def fake_monotonic():
    value = tick["now"]
    tick["now"] += 1.6
    return value


with patch.dict(os.environ, {"GIT_WORK_TREE": str(workspace), "ODD_FLOW_HOME": str(profiles)}), patch.object(
    pre_tool_use, "run_git", slow_run_git
), patch.object(pre_tool_use.time, "monotonic", fake_monotonic):
    pre_tool_use.parent_edit_decision({
        "tool_name": "Edit", "tool_input": {"file_path": "../odd/tasks/task.md"},
        "session_id": "parent", "cwd": str(workspace / "src"), "agent_id": "",
    }, "file_path")
if len(recorded_timeouts) == 2 and recorded_timeouts[1] <= 1.0:
    print(f"PASS env_workspace_root bounds timeout to remaining shared deadline: {recorded_timeouts}")
else:
    failed += 1
    print(f"FAIL env_workspace_root shared deadline timeout: {recorded_timeouts}")

recorded_timeouts.clear()
with patch.dict(os.environ, {"GIT_WORK_TREE": str(workspace)}), patch.object(
    pre_tool_use, "run_git", slow_run_git
), patch.object(pre_tool_use.time, "monotonic", return_value=200.0):
    exhausted = pre_tool_use.env_workspace_root(workspace / "src", deadline=199.0)
if exhausted is None and recorded_timeouts == []:
    print("PASS env_workspace_root skips run_git when shared deadline is exhausted")
else:
    failed += 1
    print(f"FAIL env_workspace_root exhausted deadline: result={exhausted!r}, calls={recorded_timeouts}")

with patch.object(pre_tool_use, "edit_paths", side_effect=lambda p: (_ for _ in ()).throw(RuntimeError("boom")) if p.name == "broken.py" else [p]):
    ext_err_decision, ext_err_reason = pre_tool_use.edit_decision_for_candidates(
        [("/odd-flow-fixture-external/a.txt", workspace), ("broken.py", workspace)],
        [workspace], [], [], None, ask_decision="ask",
    )
if (ext_err_decision, ext_err_reason) == (None, None):
    print("PASS Claude edit_decision_for_candidates keeps allow when external hunk mixes with error")
else:
    failed += 1
    print(f"FAIL Claude external + error: {(ext_err_decision, ext_err_reason)!r}")

hooks = json.loads((root / "hooks/hooks.json").read_text())["hooks"]
matched = {tool for entry in hooks["PreToolUse"] for tool in entry["matcher"].split("|")}
if not {"Agent", "Task", "Bash", "PowerShell", "Edit", "Write", "NotebookEdit"} <= matched:
    failed += 1
    print(f"FAIL S5 matcher: {matched}")
else:
    print("PASS S5 matcher includes parent edit tools and writer launch tools")

sys.exit(bool(failed))
PY
