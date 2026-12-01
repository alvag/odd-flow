#!/usr/bin/env bash
# Replay prompt and PreToolUse hook stdin for workers that edit agent hook and settings files.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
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
home, temp, data, profiles, outside = (scratch / name for name in ("home", "temp", "data", "profiles", "outside"))
workspace = scratch / "workspace"
for directory in (home, temp, data, profiles, outside, workspace / "src", workspace / ".claude/hooks"):
    directory.mkdir(parents=True)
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
probe = scratch / "symlink-probe"
try:
    os.symlink(scratch / "symlink-target", probe)
except OSError as error:
    if os.name != "nt" or getattr(error, "winerror", None) != 1314:
        raise
    symlinks = False
    print("SKIP symlink cases: symlinks require elevated privilege on Windows (WinError 1314)")
else:
    probe.unlink()
    symlinks = True

counts = {"deny": [0, 0], "allow": [0, 0]}
FULL = {"ODD_ORCHESTRATOR_MODE": "full-delegation"}


def hook(script, payload, runtime=None, **overrides):
    argv = [sys.executable, "-I", str(root / "scripts" / script)]
    if runtime:
        argv += ["--runtime", runtime]
    return subprocess.run(argv, cwd=scratch, env=env | overrides, input=json.dumps(payload),
                          capture_output=True, text=True, timeout=12)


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
        payload = {"conversationId": session, "lastUserInput": text, "invocationNum": 0,
                   "cwd": str(workspace / "src"), "workspacePaths": [str(workspace)]}
    else:
        payload = {"session_id": session, "prompt": text, "cwd": str(workspace / "src")}
    result = hook("prompt-submit.py", payload, runtime, **overrides)
    assert result.returncode == 0 and not result.stderr, result


def worker(session, *surfaces, runtime=None, **overrides):
    text = "# Role: write\n\nTask"
    if surfaces:
        text += "\n\n## Allowed edit surfaces\n\n" + "\n".join(surfaces) + "\n\n## Verification\n\ntrue"
    prompt(session, text, runtime, **overrides)
    return session


def claude(expected, label, target, session, tool="Edit", reason=None, agent_id="", **overrides):
    field = "notebook_path" if tool == "NotebookEdit" else "file_path"
    result = hook("pre-tool-use.py", {
        "tool_name": tool, "tool_input": {field: str(workspace / target)},
        "session_id": session, "cwd": str(workspace / "src"), "agent_id": agent_id,
    }, **overrides)
    passed = result.returncode == 0 and not result.stderr
    if expected == "allow":
        passed = passed and not result.stdout
    elif passed and result.stdout:
        output = json.loads(result.stdout)["hookSpecificOutput"]
        parts = reason or (Path(target).name, "agent hook or settings file", "## Allowed edit surfaces")
        passed = output["permissionDecision"] == "deny" and all(
            part in output["permissionDecisionReason"] for part in parts)
    else:
        passed = False
    report(expected, label, passed, result)


def codex(expected, label, body, session, **identity):
    result = hook("pre-tool-use.py", {
        "tool_name": "apply_patch", "tool_input": {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"},
        "session_id": session, "cwd": str(workspace), **identity,
    }, "codex")
    passed = result.returncode == 0 and not result.stderr
    if expected == "allow":
        passed = passed and not result.stdout
    elif passed and result.stdout:
        passed = json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"] == "deny"
    else:
        passed = False
    report(expected, f"Codex {label}", passed, result)


def agy(expected, label, name, args, session):
    result = hook("pre-tool-use.py", {
        "toolCall": {"name": name, "args": args}, "conversationId": session,
        "cwd": str(workspace / "src"), "workspacePaths": [str(workspace)],
    }, "antigravity")
    passed = result.returncode == 0 and not result.stderr
    if passed:
        output = json.loads(result.stdout)
        passed = output["decision"] == expected and (
            expected == "allow" or "agent hook or settings file" in output.get("reason", ""))
    report(expected, f"Antigravity {label}", passed, result)


protected = [
    ".claude/settings.json", ".claude/settings.local.json", ".mcp.json", ".claude/hooks/guard.sh",
    ".claude/agents/a.md", ".claude/skills/x/SKILL.md", ".claude/commands/c.md",
    ".codex/config.toml", ".codex/hooks.json", ".codex/rules/r.rules", ".codex/hooks/h.py", ".codex/agents/a.toml",
    ".agents/hooks.json", ".agents/mcp_config.json", ".agents/plugins.json", ".agents/skills.json",
    ".agents/agents.json", ".agents/agents/a.md", ".agents/plugins/p/plugin.json",
    ".agent/hooks.json", "_agents/hooks.json", "_agent/hooks.json",
]
add = "*** Add File: {}\n+x".format
worker("plain")
worker("codex-worker", runtime="codex")
worker("agy-worker", runtime="antigravity")
for target in protected:
    claude("deny", f"a worker write to {target}", target, "plain")
for tool in ("Write", "NotebookEdit"):
    claude("deny", f"a worker {tool} of .claude/settings.json", ".claude/settings.json", "plain", tool)
for target in ("subdir/.agents/hooks.json", "subdir/.codex/config.toml", ".Claude/Settings.json"):
    claude("deny", f"a worker write to {target}", target, "plain")
claude("deny", "a worker write in full delegation", ".claude/settings.json", "plain", **FULL)
claude("deny", "a worker write with an unresolved mode", ".claude/settings.json", "plain",
       ODD_ORCHESTRATOR_MODE="invalid")

exact = ".claude/settings.json"
claude("deny", "a snapshot without the file", exact, worker("other", ".codex/config.toml", "src/code.py"))
claude("deny", "a snapshot naming a glob", exact, worker("glob", ".claude/*.json"))
claude("deny", "a snapshot naming the directory", exact, worker("directory", ".claude/"))
claude("deny", "a snapshot with an unparsable surface section", exact, worker("unparsable", exact, "../escape"))
claude("allow", "a snapshot with the exact file", exact, worker("exact", f"- `{exact}`", "src/code.py"))
claude("deny", "another protected file beside the exact one", ".claude/settings.local.json", "exact")
claude("allow", "a case variant of the exact file", ".Claude/Settings.json", "exact", **FULL)
claude("deny", "a native subagent of a session with a snapshot", exact, "exact", agent_id="agent-1")
claude("deny", "a native subagent of a parent session", exact, "parent", agent_id="agent-1")
prompt("exact", "# Role: write\n\n## Allowed edit surfaces\n.mcp.json")
claude("deny", "a file that only a later prompt names", ".mcp.json", "exact")
claude("allow", "the first snapshot after a later prompt", exact, "exact")
blocked = scratch / "blocked-data"
blocked.mkdir()
(blocked / "worker-surfaces").write_text("not a directory")
worker("unwritable", exact, CLAUDE_PLUGIN_DATA=str(blocked))
claude("deny", "a snapshot that could not be written", exact, "unwritable", CLAUDE_PLUGIN_DATA=str(blocked))

if symlinks:
    (workspace / "src/notes.md").symlink_to(workspace / ".codex/config.toml")
    claude("deny", "a symlink into a protected file", "src/notes.md", "plain",
           reason=(".codex/config.toml", "agent hook or settings file"))
    (workspace / "src/real.json").write_text("{}")
    (workspace / ".mcp.json").symlink_to(workspace / "src/real.json")
    claude("deny", "a protected symlink entry with an unprotected referent", ".mcp.json", "plain")
    claude("allow", "an exactly named protected symlink", ".mcp.json", worker("link", ".mcp.json"))
    (workspace / ".claude/settings.local.json").symlink_to(outside / "settings.json")
    claude("deny", "a named entry that resolves outside the worktree", ".claude/settings.local.json",
           worker("escape", ".claude/settings.local.json"))
    for name in ("notes.md", "real.json"):
        (workspace / "src" / name).unlink()
    for name in (".mcp.json", ".claude/settings.local.json"):
        (workspace / name).unlink()

    # Agent folders that are links to unprotected folders are still read through the link.
    (workspace / ".claude/hooks").rmdir()
    (workspace / ".claude").rmdir()
    (workspace / "cfg/shared").mkdir(parents=True)
    for name in ("claude", "codex", "agents"):
        (workspace / "cfg" / name).mkdir()
        (workspace / f".{name}").symlink_to(workspace / "cfg" / name, target_is_directory=True)
    for name in ("claude", "codex"):
        (workspace / "cfg" / name / "hooks").symlink_to(workspace / "cfg/shared", target_is_directory=True)
    claude("deny", "a worker Write through a symlinked .claude directory", exact, "plain", "Write")
    codex("deny", "worker patch through a symlinked .codex directory", add(".codex/config.toml"), "codex-worker")
    agy("deny", "worker write_file through a symlinked .agents directory", "write_file",
        {"Path": "../.agents/hooks.json"}, "agy-worker")
    alias = outside / "alias"
    alias.symlink_to(workspace, target_is_directory=True)
    claude("deny", "a worker write through a linked spelling of the workspace", str(alias / exact), "plain")
    worker("linked", ".claude/hooks/x.sh")
    claude("allow", "the exactly named file under a symlinked directory", ".claude/hooks/x.sh", "linked")
    claude("allow", "the resolved spelling of the exactly named file", "cfg/shared/x.sh", "linked")
    claude("deny", "another file through the same symlinked directory", ".claude/hooks/y.sh", "linked")
    claude("deny", "another protected spelling of the named file", ".codex/hooks/x.sh", "linked")
    for name in (".claude", ".codex", ".agents"):
        (workspace / name).unlink()

# Without git on PATH the root lookup raises, so the hook cannot verify any target.
claude("deny", "an unverifiable protected-looking target", ".claude/hooks/guard.sh", "plain",
       PATH=str(outside))
claude("allow", "an unverifiable ordinary target", "src/code.py", "plain", PATH=str(outside))

for target in (".agents/plugins/marketplace.json", ".agents/skills/x/SKILL.md", "hooks.json", "CLAUDE.md",
               "AGENTS.md", "GEMINI.md", ".claude/rules/x.md", ".agents/rules/x.md", ".agents/rules.json",
               ".agents/workflows.json", "hooks/hooks.json", ".claude-plugin/plugin.json",
               ".codex-plugin/plugin.json", ".antigravity-plugin/plugin.json", ".gemini/settings.json"):
    claude("allow", f"a worker write to the near path {target}", target, "plain")
for target in ("scripts/pre-tool-use.py", "tests/x-check.sh", "README.md", "skills/odd-flow/SKILL.md",
               "docs/x.md", "orca-plugin/src/x.ts", "odd/tasks/x.md"):
    claude("allow", f"an everyday worker write to {target}", target, "plain")
    claude("allow", f"an everyday native subagent write to {target}", target, "parent", agent_id="agent-1")

claude("deny", "a full-delegation parent write, as before", "src/code.py", "parent",
       reason=("bounded writer",), **FULL)
claude("allow", "an organic parent write to a settings file, as before", exact, "parent")

codex("deny", "worker patch of a settings file", add(".codex/config.toml"), "codex-worker")
codex("deny", "worker patch with one protected hunk", add("src/code.py") + "\n" + add(".codex/hooks.json"),
      "codex-worker")
codex("deny", "worker move onto a protected file",
      "*** Update File: src/code.py\n*** Move to: .codex/rules/x.rules", "codex-worker")
codex("deny", "worker move from a protected file",
      "*** Update File: .codex/rules/x.rules\n*** Move to: src/code.py", "codex-worker")
codex("deny", "worker patch that cannot be parsed", "*** Rename File: .codex/config.toml", "codex-worker")
codex("allow", "worker patch of ordinary files", add("src/code.py") + "\n" + add("README.md"), "codex-worker")
worker("codex-exact", ".codex/config.toml", runtime="codex")
codex("allow", "worker patch of the exactly named file", add(".codex/config.toml"), "codex-exact")
codex("deny", "native subagent patch despite a snapshot", add(".codex/config.toml"), "codex-exact",
      agent_id="child")

agy("deny", "worker write_file of a hook file", "write_file", {"Path": "../.agents/hooks.json"}, "agy-worker")
agy("deny", "worker replace_file_content of a plugin file", "replace_file_content",
    {"TargetFile": str(workspace / "_agent/plugins/p/hooks.json")}, "agy-worker")
agy("allow", "worker write_file of an ordinary file", "write_file", {"Path": "code.py"}, "agy-worker")
worker("agy-exact", ".agents/hooks.json", runtime="antigravity")
agy("allow", "worker write_file of the exactly named file", "write_file",
    {"Path": "../.agents/hooks.json"}, "agy-exact")

for expected, (total, failed) in counts.items():
    print(f"{expected} cases: {total}, failed: {failed}")
sys.exit(any(failed for _, failed in counts.values()))
PY
