#!/usr/bin/env bash
# Replay prompt and PreToolUse hook stdin for the seam-check commit reminder across Claude Code, Codex, and Antigravity.
set -eu
ROOT=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" python3 -I -B - "$ROOT" "$T" <<'PY'
import json
import os
import shlex
import subprocess
import sys
import time
from pathlib import Path

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
home, temp, data, profiles = (scratch / name for name in ("home", "temp", "data", "profiles"))
workspace = scratch / "workspace"
for directory in (home, temp, data, profiles, workspace / "src"):
    directory.mkdir(parents=True)
WIN = sys.platform == "win32"


def sh_path(path):
    # Git Bash would unescape the backslashes of a raw Windows path embedded in a command line.
    return path.as_posix() if WIN else str(path)


spec_file = workspace / "writer-spec.md"
spec_file.write_text("# Role: write\n\n## Allowed edit surfaces\nsrc/app.py\n")
explore_spec_file = workspace / "explore-spec.md"
explore_spec_file.write_text("# Role: explore\n\nTask\n")
bad_spec_file = workspace / "bad-writer-spec.md"
bad_spec_file.write_text("# Role: write\n\nTask\n")

env = {
    "PATH": os.environ["PATH"],
    "HOME": str(home),
    "TMPDIR": str(temp),
    "CLAUDE_PLUGIN_DATA": str(data),
    "PLUGIN_DATA": str(data),
    "ODD_FLOW_HOME": str(profiles),
    "ODD_FLOW_STATE_DIR": str(scratch),
}
if os.name == "nt":
    env["SystemRoot"] = os.environ["SystemRoot"]
(profiles / "profiles.json").write_text('{"default":"A","profiles":{"A":{}}}')
subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)

counts = {"deny": [0, 0], "allow": [0, 0]}
FULL = {"ODD_ORCHESTRATOR_MODE": "full-delegation"}
ORGANIC = {"ODD_ORCHESTRATOR_MODE": "organic"}
WRITER_BRIEF = "# Role: write\n\n## Allowed edit surfaces\nsrc/app.py\n"
EXPLORE_BRIEF = "# Role: explore\n\nTask\n"
BAD_WRITER_BRIEF = "# Role: write\n\nTask\n"


def expected_reason(count):
    return (
        f"odd-flow: {count} writer launches ran since the last commit. "
        "Run the project's test suite once on the combined result if it has one, "
        "then retry; the retry passes."
    )


def hook(script, payload, runtime=None, **overrides):
    argv = [sys.executable, "-I", str(root / "scripts" / script)]
    if runtime:
        argv += ["--runtime", runtime]
    return subprocess.run(
        argv, cwd=scratch, env=env | overrides, input=json.dumps(payload),
        capture_output=True, text=True, timeout=12,
    )


def report(expected, label, passed, actual):
    counts[expected][0] += 1
    verdict = "denied" if expected == "deny" else "allowed"
    if passed:
        print(f"PASS {label} is {verdict}")
    else:
        counts[expected][1] += 1
        print(f"FAIL {label} is {verdict}: got {actual!r}")


def prompt(session, text, runtime=None, **overrides):
    if runtime == "antigravity":
        payload = {
            "conversationId": session, "lastUserInput": text, "invocationNum": 0,
            "cwd": str(workspace), "workspacePaths": [str(workspace)],
        }
    else:
        payload = {"session_id": session, "prompt": text, "cwd": str(workspace)}
    result = hook("prompt-submit.py", payload, runtime, **overrides)
    assert result.returncode == 0 and not result.stderr, result


def check_payload(expected, label, payload, runtime=None, reason_text=None, **overrides):
    result = hook("pre-tool-use.py", payload, runtime, **overrides)
    passed = result.returncode == 0 and not result.stderr
    if runtime == "antigravity":
        if passed and result.stdout:
            output = json.loads(result.stdout)
            passed = output["decision"] == expected
            if expected == "deny" and reason_text is not None:
                passed = passed and output.get("reason", "") == reason_text
        else:
            passed = False
    else:
        if expected == "allow":
            passed = passed and not result.stdout
        elif passed and result.stdout:
            output = json.loads(result.stdout)["hookSpecificOutput"]
            passed = output.get("permissionDecision") == "deny"
            if reason_text is not None:
                passed = passed and output.get("permissionDecisionReason", "") == reason_text
        else:
            passed = False
    rt_label = runtime or "claude"
    report(expected, f"[{rt_label}] {label}", passed, result)


def bash_payload(command, session, runtime=None, agent_id=""):
    if runtime == "antigravity":
        return {
            "toolCall": {"name": "run_command", "args": {"CommandLine": command}},
            "conversationId": session,
            "agent_id": agent_id,
            "cwd": str(workspace),
            "workspacePaths": [str(workspace)],
        }
    return {
        "tool_name": "Bash",
        "tool_input": {"command": command},
        "session_id": session,
        "cwd": str(workspace),
        "agent_id": agent_id,
    }


def native_launch_payload(brief, session, runtime=None, agent_id="", use_items=False):
    if runtime == "antigravity":
        return {
            "toolCall": {"name": "invoke_subagent", "args": {"Prompt": brief}},
            "conversationId": session,
            "agent_id": agent_id,
            "cwd": str(workspace),
            "workspacePaths": [str(workspace)],
        }
    if runtime == "codex":
        tool_input = {"items": [{"type": "text", "text": brief}]} if use_items else {"message": brief}
        return {
            "tool_name": "spawn_agent",
            "tool_input": tool_input,
            "session_id": session,
            "cwd": str(workspace),
            "agent_id": agent_id,
        }
    return {
        "tool_name": "Agent",
        "tool_input": {"prompt": brief},
        "session_id": session,
        "cwd": str(workspace),
        "agent_id": agent_id,
    }


def check_commit(expected, label, session, runtime=None, cmd="git commit -F msg", agent_id="", count=2, **overrides):
    reason_text = expected_reason(count) if expected == "deny" else None
    check_payload(
        expected, label, bash_payload(cmd, session, runtime, agent_id=agent_id),
        runtime=runtime, reason_text=reason_text, **overrides,
    )


def launch_native(expected, label, brief, session, runtime=None, agent_id="", use_items=False, **overrides):
    check_payload(
        expected, label, native_launch_payload(brief, session, runtime, agent_id=agent_id, use_items=use_items),
        runtime=runtime, **overrides,
    )


def launch_orca(expected, label, cmd, session, runtime=None, agent_id="", **overrides):
    check_payload(
        expected, label, bash_payload(cmd, session, runtime, agent_id=agent_id),
        runtime=runtime, **overrides,
    )


for rt in (None, "codex", "antigravity"):
    tag = rt or "claude"

    # 1. Two native writer launches -> commit denied with exact reason -> immediate retry allowed.
    s1 = f"parent-1-{tag}"
    prompt(s1, "work", rt, **FULL)
    launch_native("allow", "native writer launch 1", WRITER_BRIEF, s1, rt, **FULL)
    launch_native("allow", "native writer launch 2", WRITER_BRIEF, s1, rt, use_items=(rt == "codex"), **FULL)
    check_commit("allow", "unrelated git status does not reset count", s1, rt, cmd="git status", **FULL)
    check_commit("deny", "commit after 2 native writer launches", s1, rt, count=2, **FULL)
    check_commit("allow", "immediate retry after denial", s1, rt, **FULL)

    # 2. Claude Task alias and Orca task-create / worker-start launches; worker-start --task does not count.
    s2 = f"parent-2-{tag}"
    prompt(s2, "work", rt, **FULL)
    launch_orca("allow", "orca task-create --spec-file", f"orca orchestration task-create --spec-file {sh_path(spec_file)}", s2, rt, **FULL)
    launch_orca("allow", "orca worker-start --task (does not count)", "orca orchestration worker-start --task task_1", s2, rt, **FULL)
    check_commit("allow", "commit after 1 counted launch + 1 worker-start --task", s2, rt, **FULL)
    launch_orca("allow", "orca task-create --spec-file (2nd cycle 1)", f"orca orchestration task-create --spec-file {sh_path(spec_file)}", s2, rt, **FULL)
    # On Windows the PowerShell reader used for Codex and Antigravity rejects a quoted multi-line --spec value.
    spec_arg = f"--spec-file {sh_path(spec_file)}" if WIN and rt else f"--spec {shlex.quote(WRITER_BRIEF)}"
    launch_orca("allow", "orca worker-start --spec", f"orca orchestration worker-start {spec_arg}", s2, rt, **FULL)
    check_commit("deny", "commit after 2 orca writer launches", s2, rt, count=2, **FULL)
    check_commit("allow", "retry after orca launch denial", s2, rt, **FULL)

    # 3. One writer launch then commit allowed, and resets counter so another single launch + commit is also allowed.
    s3 = f"parent-3-{tag}"
    prompt(s3, "work", rt, **FULL)
    launch_native("allow", "single writer launch 1", WRITER_BRIEF, s3, rt, **FULL)
    check_commit("allow", "commit after 1 writer launch", s3, rt, **FULL)
    launch_native("allow", "single writer launch 2 after allowed commit", WRITER_BRIEF, s3, rt, **FULL)
    check_commit("allow", "commit after reset + 1 writer launch", s3, rt, **FULL)

    # 4. git commit --amend neither fires nor resets; git commit -m "--amend" still fires.
    s4 = f"parent-4-{tag}"
    prompt(s4, "work", rt, **FULL)
    launch_native("allow", "writer launch 1 before amend", WRITER_BRIEF, s4, rt, **FULL)
    launch_native("allow", "writer launch 2 before amend", WRITER_BRIEF, s4, rt, **FULL)
    check_commit("allow", "git commit --amend after 2 launches", s4, rt, cmd="git commit --amend --no-edit", **FULL)
    check_commit("deny", "commit after --amend did not reset", s4, rt, count=2, **FULL)
    check_commit("allow", "retry after post-amend denial", s4, rt, **FULL)
    launch_native("allow", "writer launch 1 before -m --amend", WRITER_BRIEF, s4, rt, **FULL)
    launch_native("allow", "writer launch 2 before -m --amend", WRITER_BRIEF, s4, rt, **FULL)
    check_commit("deny", 'git commit -m "--amend" still fires', s4, rt, cmd='git commit -m "--amend"', count=2, **FULL)
    check_commit("allow", "retry after -m --amend denial", s4, rt, **FULL)

    # 5. Non-writer launches (explore) do not count.
    s5 = f"parent-5-{tag}"
    prompt(s5, "work", rt, **FULL)
    launch_native("allow", "explore native launch 1", EXPLORE_BRIEF, s5, rt, **FULL)
    launch_orca("allow", "explore orca launch 2", f"orca orchestration task-create --spec-file {sh_path(explore_spec_file)}", s5, rt, **FULL)
    check_commit("allow", "commit after 2 explore launches", s5, rt, **FULL)

    # 6. Writer launch denied by admission (missing surface) is not counted.
    s6 = f"parent-6-{tag}"
    prompt(s6, "work", rt, **FULL)
    launch_native("deny", "denied native writer launch", BAD_WRITER_BRIEF, s6, rt, **FULL)
    launch_orca("deny", "denied orca writer launch", f"orca orchestration task-create --spec-file {sh_path(bad_spec_file)}", s6, rt, **FULL)
    launch_native("allow", "one valid writer launch after denied launches", WRITER_BRIEF, s6, rt, **FULL)
    check_commit("allow", "commit after denied launches + 1 valid launch", s6, rt, **FULL)

    # 7. Organic mode with 2 writer launches then commit is allowed.
    s7 = f"parent-7-{tag}"
    prompt(s7, "work", rt, **ORGANIC)
    launch_native("allow", "organic writer launch 1", WRITER_BRIEF, s7, rt, **ORGANIC)
    launch_native("allow", "organic writer launch 2", WRITER_BRIEF, s7, rt, **ORGANIC)
    check_commit("allow", "organic commit after 2 writer launches", s7, rt, **ORGANIC)

    # 8. Marked worker session and native subagent running git commit are unaffected and do not reset parent.
    s8_parent = f"parent-8-{tag}"
    s8_worker = f"worker-8-{tag}"
    prompt(s8_parent, "work", rt, **FULL)
    prefix = "You are working inside Orca, a multi-agent IDE.\n" if rt == "antigravity" else ""
    prompt(s8_worker, f"{prefix}{WRITER_BRIEF}", rt, **FULL)
    launch_native("allow", "parent writer launch 1", WRITER_BRIEF, s8_parent, rt, **FULL)
    launch_native("allow", "parent writer launch 2", WRITER_BRIEF, s8_parent, rt, **FULL)
    launch_native("allow", "native subagent writer launch does not change count", WRITER_BRIEF, s8_parent, rt, agent_id="sub-1", **FULL)
    check_commit("allow", "marked worker git commit allowed", s8_worker, rt, **FULL)
    check_commit("allow", "native subagent git commit allowed", s8_parent, rt, agent_id="sub-1", **FULL)
    check_commit("deny", "parent commit still sees 2 launches", s8_parent, rt, count=2, **FULL)
    check_commit("allow", "parent retry allowed", s8_parent, rt, **FULL)

    # 9. Batch command with 2 launches + wrapper git commit.
    s9 = f"parent-9-{tag}"
    prompt(s9, "work", rt, **FULL)
    batch = (
        f"orca orchestration task-create --spec-file {sh_path(spec_file)} && "
        f"orca orchestration task-create --spec-file {sh_path(spec_file)}"
    )
    launch_orca("allow", "batch 2 writer launches", batch, s9, rt, **FULL)
    launch_native("allow", "3rd writer launch", WRITER_BRIEF, s9, rt, **FULL)
    check_commit("deny", "wrapped git commit after 3 launches", s9, rt, cmd="env FOO=1 git -C src commit -F msg", count=3, **FULL)
    check_commit("allow", "wrapped git commit retry", s9, rt, cmd="env FOO=1 git -C src commit -F msg", **FULL)

# Claude Task tool alias counts too.
prompt("parent-task", "work", **FULL)
check_payload("allow", "Claude Task writer launch 1", {
    "tool_name": "Task", "tool_input": {"prompt": WRITER_BRIEF}, "session_id": "parent-task", "cwd": str(workspace),
}, **FULL)
check_payload("allow", "Claude Task writer launch 2", {
    "tool_name": "Task", "tool_input": {"prompt": WRITER_BRIEF}, "session_id": "parent-task", "cwd": str(workspace),
}, **FULL)
check_commit("deny", "commit after 2 Task launches", "parent-task", count=2, **FULL)
check_commit("allow", "retry after Task launches", "parent-task", **FULL)

# Unwritable plugin data directory and corrupt count record must not block tool calls.
blocked = scratch / "blocked-data"
blocked.write_text("not a directory")
prompt("parent-blocked", "work", **FULL)
launch_native("allow", "writer launch with unwritable CLAUDE_PLUGIN_DATA", WRITER_BRIEF, "parent-blocked",
              CLAUDE_PLUGIN_DATA=str(blocked))
check_commit("allow", "commit with unwritable CLAUDE_PLUGIN_DATA", "parent-blocked",
             CLAUDE_PLUGIN_DATA=str(blocked))

import concurrent.futures
import hashlib
corrupt_key = hashlib.sha256(b"parent-corrupt").hexdigest()
(data / "writer-launches").mkdir(parents=True, exist_ok=True)
(data / "writer-launches" / corrupt_key).write_text("not-a-number")
prompt("parent-corrupt", "work", **FULL)
check_commit("allow", "commit with corrupt count record treated as 0", "parent-corrupt", **FULL)

# Concurrent writer launches must not lose counts (10 rounds).
for round_num in range(10):
    session = f"parent-race-{round_num}"
    prompt(session, "work", **FULL)
    payload = native_launch_payload(WRITER_BRIEF, session)
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: hook("pre-tool-use.py", payload, None, **FULL), range(2)))
    assert all(r.returncode == 0 and not r.stderr and not r.stdout for r in results), results
    check_commit("deny", f"concurrent launches round {round_num} denied once", session, count=2, **FULL)
    check_commit("allow", f"concurrent launches round {round_num} retry allowed", session, **FULL)

# Appends to one record from many processes released together must all be counted.
APPEND_DRIVER = """
import importlib.util, sys, time
from pathlib import Path
spec = importlib.util.spec_from_file_location("pre_tool_use", sys.argv[1])
hook_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook_module)
record, start, appends = Path(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4])
while time.time() < start:
    pass
for _ in range(appends):
    hook_module.append_writer_launch_count(record, 1)
"""
appenders, appends_each = 8, 25
burst_session = "parent-burst"
prompt(burst_session, "work", **FULL)
burst_record = data / "writer-launches" / hashlib.sha256(burst_session.encode()).hexdigest()
release_at = time.time() + 2
appender_procs = [
    subprocess.Popen(
        [sys.executable, "-I", "-B", "-c", APPEND_DRIVER, str(root / "scripts" / "pre-tool-use.py"),
         str(burst_record), str(release_at), str(appends_each)],
        env=env,
    )
    for _ in range(appenders)
]
assert all(proc.wait() == 0 for proc in appender_procs)
check_commit(
    "deny", f"{appenders} processes appending {appends_each} launches each are all counted", burst_session,
    count=appenders * appends_each, **FULL,
)
check_commit("allow", "retry after concurrent appends", burst_session, **FULL)

for expected, (total, failed) in counts.items():
    print(f"{expected} cases: {total}, failed: {failed}")
sys.exit(any(failed for _, failed in counts.values()))
PY
