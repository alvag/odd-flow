#!/usr/bin/env bash
# Everyday command table across runtimes and session kinds for the writer action guard.
set -eu
ROOT=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
env -i PATH="$PATH" SystemRoot="${SystemRoot:-${SYSTEMROOT:-}}" python3 -I -B - "$ROOT" "$T" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

root, scratch = map(Path, sys.argv[1:])
scratch = scratch.resolve()
home, temp, data, profiles, copy_repo = (
    scratch / name for name in ("home", "temp", "data", "profiles", "scratch-repo")
)
workspace = scratch / "workspace"
for directory in (home, temp, data, profiles, copy_repo, workspace / "src"):
    directory.mkdir(parents=True)
(workspace / "src" / "app.py").write_text("print('ok')\n")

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
subprocess.run(["git", "init", "-q", str(copy_repo)], env=env, check=True)

RUNTIMES = ("claude", "codex", "antigravity")
FULL = {"ODD_ORCHESTRATOR_MODE": "full-delegation"}
WRITER_BRIEF = "# Role: write\n\n## Allowed edit surfaces\n\nsrc/app.py\n"


def hook(script, payload, runtime, **overrides):
    argv = [sys.executable, "-I", str(root / "scripts" / script)]
    if runtime != "claude":
        argv += ["--runtime", runtime]
    return subprocess.run(
        argv, cwd=scratch, env=env | overrides, input=json.dumps(payload),
        capture_output=True, text=True, timeout=12,
    )


def prompt(session, text, runtime, **overrides):
    if runtime == "antigravity":
        payload = {
            "conversationId": session, "lastUserInput": text, "invocationNum": 0,
            "cwd": str(workspace / "src"), "workspacePaths": [str(workspace)],
        }
    else:
        payload = {"session_id": session, "prompt": text, "cwd": str(workspace / "src")}
    result = hook("prompt-submit.py", payload, runtime, **overrides)
    assert result.returncode == 0 and not result.stderr, result


def worker(session, role, runtime):
    prefix = "You are working inside Orca, a multi-agent IDE.\n" if runtime == "antigravity" else ""
    text = f"{prefix}# Role: {role}\n\nTask"
    if role == "write":
        text += "\n\n## Allowed edit surfaces\n\nsrc/app.py\n\n## Verification\n\nbash tests/run.sh"
    prompt(session, text, runtime)
    return session


def record_one_writer_launch(session, runtime):
    if runtime == "antigravity":
        payload = {
            "toolCall": {"name": "invoke_subagent", "args": {"Prompt": WRITER_BRIEF}},
            "conversationId": session,
            "cwd": str(workspace),
            "workspacePaths": [str(workspace)],
        }
    else:
        payload = {
            "tool_name": "Bash",
            "tool_input": {"command": f"orca orchestration worker-start --spec '{WRITER_BRIEF}'"},
            "session_id": session,
            "cwd": str(workspace),
        }
    result = hook("pre-tool-use.py", payload, runtime, **FULL)
    assert result.returncode == 0 and not result.stderr, result


def run_bash(command, session, runtime, agent_id="", **overrides):
    if runtime == "antigravity":
        payload = {
            "toolCall": {"name": "run_command", "args": {"CommandLine": command}},
            "conversationId": session,
            "agent_id": agent_id,
            "workspacePaths": [str(workspace)],
        }
    else:
        payload = {
            "tool_name": "Bash",
            "tool_input": {"command": command},
            "session_id": session,
            "cwd": str(workspace),
            "agent_id": agent_id,
        }
    result = hook("pre-tool-use.py", payload, runtime, **overrides)
    if result.returncode != 0 or result.stderr:
        return "ERROR"
    if runtime == "antigravity":
        if not result.stdout:
            return "ERROR"
        return json.loads(result.stdout)["decision"].upper()
    if not result.stdout:
        return "ALLOW"
    decision = json.loads(result.stdout)["hookSpecificOutput"].get("permissionDecision", "")
    return "DENY" if decision == "deny" else "ERROR"


sessions = {}
for rt in RUNTIMES:
    sessions[("parent", rt)] = f"parent-{rt}"
    prompt(sessions[("parent", rt)], "fix the bug", rt)
    sessions[("unmarked", rt)] = f"unmarked-{rt}"
    sessions[("native subagent", rt)] = sessions[("parent", rt)]
    for role in ("write", "verify", "review", "refute", "explore"):
        sessions[(role, rt)] = worker(f"{role}-{rt}", role, rt)
    sessions[("parent-after-1-launch", rt)] = f"parent-1launch-{rt}"
    prompt(sessions[("parent-after-1-launch", rt)], "fix the bug", rt, **FULL)
    record_one_writer_launch(sessions[("parent-after-1-launch", rt)], rt)

everyday_commands = [
    ("bash tests/run.sh", "bash tests/run.sh"),
    ("pytest", "pytest"),
    ("npm test", "npm test"),
    ("cat src/app.py", "cat src/app.py"),
    ("grep -r foo src", "grep -r foo src"),
    ("git status", "git status"),
    ("git diff", "git diff"),
    ("git log", "git log -n 5"),
    ("git show HEAD", "git show HEAD"),
    ("git stash list", "git stash list"),
    ("orca orchestration send", "orca orchestration send --from term-1 --type worker_done --subject ok --body-file /tmp/msg.txt"),
    ("orca orchestration check", "orca orchestration check --terminal term-1"),
]
session_kinds = ("parent", "unmarked", "native subagent", "write", "verify", "review", "refute", "explore")

rows = []
for cmd_label, cmd in everyday_commands:
    for kind in session_kinds:
        for rt in RUNTIMES:
            agent_id = "sub-1" if kind == "native subagent" else ""
            rows.append((rt, kind, cmd_label, cmd, sessions[(kind, rt)], agent_id, {}))

scratch_cmds = [
    ("cd SCR && git checkout HEAD", f"cd {copy_repo} && git checkout HEAD"),
    ("cd SCR && git reset --hard", f"cd {copy_repo} && git reset --hard"),
    ("git -C SCR checkout HEAD", f"git -C {copy_repo} checkout HEAD"),
    ("git -C SCR reset --hard", f"git -C {copy_repo} reset --hard"),
]
for cmd_label, cmd in scratch_cmds:
    for kind in ("verify", "review", "refute", "explore", "native subagent"):
        for rt in RUNTIMES:
            agent_id = "sub-1" if kind == "native subagent" else ""
            rows.append((rt, f"{kind} (scratch)", cmd_label, cmd, sessions[(kind, rt)], agent_id, {}))

parent_1launch_cmds = [
    ("git reset --hard", "git reset --hard"),
    ("git checkout -- f", "git checkout -- f"),
    ("npm install", "npm install"),
    ("git commit -F msg", "git commit -F msg"),
]
for cmd_label, cmd in parent_1launch_cmds:
    for rt in RUNTIMES:
        rows.append((rt, "parent (1 writer launch)", cmd_label, cmd, sessions[("parent-after-1-launch", rt)], "", FULL))

issue_208_allows = [
    ("heredoc quoted apostrophe", "cat > notes.md <<'EOF'\nDon't stop\nEOF"),
    ("heredoc unquoted apostrophe+$HOME", "cat > notes.md <<EOF\nIt's $HOME\nEOF"),
    ("git commit heredoc apostrophe", "git commit -F - <<'EOF'\nfix: it's done\nEOF"),
    ("git checkout -b", "git checkout -b feat"),
    ("git switch -c", "git switch -c feat"),
    ("git restore --staged", "git restore --staged src/app.py"),
    ("echo .env >> .gitignore", "echo .env >> .gitignore"),
    ("grep --exclude=.env", "grep --exclude=.env -r foo src"),
    ("git check-ignore .env", "git check-ignore .env"),
    ("cat /Users/Shared/notes.txt", "cat /Users/Shared/notes.txt"),
    ("arithmetic $((1<<2))", "echo $((1<<2))"),
    ("arithmetic x=$((1 << 3))", "x=$((1 << 3)); echo $x"),
    ("arithmetic ((x = 1 << 3))", "((x = 1 << 3))"),
]
for cmd_label, cmd in issue_208_allows:
    for kind in ("write", "native subagent"):
        for rt in RUNTIMES:
            agent_id = "sub-1" if kind == "native subagent" else ""
            rows.append((rt, f"{kind} (#208)", cmd_label, cmd, sessions[(kind, rt)], agent_id, {}))

allowed = 0
denied = 0
errors = 0
for rt, kind, cmd_label, cmd, sess, agent_id, overrides in rows:
    decision = run_bash(cmd, sess, rt, agent_id=agent_id, **overrides)
    if decision == "ALLOW":
        allowed += 1
    elif decision == "DENY":
        denied += 1
    else:
        errors += 1
    print(f"{decision}\t{rt}\t{kind}\t{cmd_label}")

print(f"Summary: total={len(rows)}, allow={allowed}, deny={denied}, error={errors}")
sys.exit(1 if denied or errors else 0)
PY
