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


def claude(expected, label, target, session, tool="Edit", reason=None, agent_id="", ws=workspace,
           not_reason=None, **overrides):
    field = "notebook_path" if tool == "NotebookEdit" else "file_path"
    result = hook("pre-tool-use.py", {
        "tool_name": tool, "tool_input": {field: str(ws / target)},
        "session_id": session, "cwd": str(ws / "src"), "agent_id": agent_id,
    }, **overrides)
    passed = result.returncode == 0 and not result.stderr
    if expected == "allow":
        passed = passed and not result.stdout
    elif passed and result.stdout:
        output = json.loads(result.stdout)["hookSpecificOutput"]
        parts = reason or (Path(target).name, "agent hook or settings file", "## Allowed edit surfaces")
        reason_text = output["permissionDecisionReason"]
        passed = (
            output["permissionDecision"] == "deny"
            and all(part in reason_text for part in parts)
            and (not_reason is None or not_reason not in reason_text)
        )
    else:
        passed = False
    report(expected, label, passed, result)


def codex(expected, label, body, session, ws=workspace, reason=None, not_reason=None, **identity):
    result = hook("pre-tool-use.py", {
        "tool_name": "apply_patch", "tool_input": {"command": f"*** Begin Patch\n{body}\n*** End Patch\n"},
        "session_id": session, "cwd": str(ws), **identity,
    }, "codex")
    passed = result.returncode == 0 and not result.stderr
    if expected == "allow":
        passed = passed and not result.stdout
    elif passed and result.stdout:
        output = json.loads(result.stdout)["hookSpecificOutput"]
        reason_text = output["permissionDecisionReason"]
        passed = (
            output["permissionDecision"] == "deny"
            and (reason is None or reason in reason_text)
            and (not_reason is None or not_reason not in reason_text)
        )
    else:
        passed = False
    report(expected, f"Codex {label}", passed, result)


def agy(expected, label, name, args, session, agent_id="", reason="agent hook or settings file",
        ws=workspace, not_reason=None, root_conversation_id=None, **overrides):
    payload = {
        "toolCall": {"name": name, "args": args}, "conversationId": session,
        "cwd": str(ws / "src"), "workspacePaths": [str(ws)],
    }
    if agent_id is not None:
        payload["agent_id"] = agent_id
    if root_conversation_id is not None:
        payload["rootConversationId"] = root_conversation_id
    result = hook("pre-tool-use.py", payload, "antigravity", **overrides)
    passed = result.returncode == 0 and not result.stderr
    if passed:
        output = json.loads(result.stdout)
        reason_text = output.get("reason", "")
        passed = output["decision"] == expected and (
            expected == "allow"
            or (reason in reason_text and (not_reason is None or not_reason not in reason_text))
        )
    report(expected, f"Antigravity {label}", passed, result)


# One row per protected family: a protected path and a near path that stays open.
families = [
    (".claude/settings.json", ".claude/settings.example.json"),
    (".claude/settings.local.json", ".claude/settings.local.json.bak"),
    (".mcp.json", "mcp.json"),
    (".claude/hooks/guard.sh", ".claude/hooks.md"),
    (".claude/agents/a.md", ".claude/agents.md"),
    (".claude/skills/x/SKILL.md", ".claude/skills.md"),
    (".claude/commands/c.md", ".claude/commands.md"),
    (".codex/config.toml", ".codex/config.toml.example"),
    (".codex/hooks.json", ".codex/hooks.example.json"),
    (".codex/rules/r.rules", ".codex/rules.md"),
    (".codex/hooks/h.py", ".codex/hooks.md"),
    (".codex/agents/a.toml", ".codex/agents.md"),
    (".agents/hooks.json", ".agents/hooks.example.json"),
    (".agents/mcp_config.json", ".agents/mcp_config.example.json"),
    (".agents/plugins.json", ".agents/plugins/marketplace.json"),
    (".agents/skills.json", ".agents/skills/x/SKILL.md"),
    (".agents/agents.json", ".agents/agents.example.json"),
    (".agents/agents/a.md", ".agents/agents.md"),
    (".agents/plugins/p/plugin.json", ".agents/plugins/p.json"),
    (".agent/hooks.json", "agent/hooks.json"),
    ("_agents/hooks.json", "agents/hooks.json"),
    ("_agent/hooks.json", "_agent/hooks/x.json"),
]
add = "*** Add File: {}\n+x".format
worker("plain")
worker("codex-worker", runtime="codex")
worker("agy-worker", runtime="antigravity")
for number, (target, near) in enumerate(families):
    claude("deny", f"a worker write to {target}", target, "plain")
    claude("allow", f"a worker write to the exactly named {target}", target, worker(f"family-{number}", target))
    claude("allow", f"a worker write to the near path {near}", near, "plain")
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
claude("deny", "a snapshot naming a bare root .claude", exact, worker("bare-root", ".claude"))
claude("deny", "a snapshot naming .claude/settings.json/.", exact, worker("dot-suffix", ".claude/settings.json/."))
claude("deny", "a snapshot naming .claude/hooks/.", ".claude/hooks/guard.sh", worker("hooks-dot-suffix", ".claude/hooks/."))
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
    (workspace / "notes.md").symlink_to(workspace / ".claude/settings.json")
    claude("deny", "a write through a named alias of a protected file", "notes.md", worker("alias", "notes.md"),
           reason=(".claude/settings.json", "agent hook or settings file"))
    (workspace / "notes.md").unlink()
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
prompt("agy-parent", "hello", "antigravity")
hooks_file = {"Path": "../.agents/hooks.json"}
agy("deny", "native subagent with an unknown marker", "write_file", hooks_file, "agy-unknown", "child")
agy("deny", "native subagent with a parent marker in full delegation", "write_file", hooks_file, "agy-parent",
    "child", **FULL)
agy("deny", "native subagent despite a snapshot", "write_file", hooks_file, "agy-exact", "child")
agy("allow", "organic parent write_file of a hook file, as before", "write_file", hooks_file, "agy-parent")
agy("allow", "full-delegation write_file of an ordinary file with agent_id, matching Claude Code",
    "write_file", {"Path": "code.py"}, "agy-unknown", "child", **FULL)

# Recorded agy 1.5.22 payloads use rootConversationId != conversationId instead of agent_id.
agy_root = "d0591434-2bba-4119-986c-9fdebb40ca8d"
agy_sub = "3281d844-7be5-4622-a3f9-eda9fd68c4df"
agy("deny", "1.5.22 native subagent write_file of a hook file in organic mode", "write_file",
    hooks_file, agy_sub, None, root_conversation_id=agy_root)
agy("deny", "1.5.22 native subagent write_file of a hook file in full delegation", "write_file",
    hooks_file, agy_sub, None, root_conversation_id=agy_root, **FULL)
agy("deny", "1.5.22 native subagent write_file of a hook file despite a snapshot", "write_file",
    hooks_file, "agy-exact", None, root_conversation_id=agy_root)
agy("allow", "1.5.22 native subagent write_file of an ordinary file in organic mode", "write_file",
    {"Path": "code.py"}, agy_sub, None, root_conversation_id=agy_root)
agy("allow", "1.5.22 native subagent write_file of an ordinary file in full delegation", "write_file",
    {"Path": "code.py"}, agy_sub, None, root_conversation_id=agy_root, **FULL)

agy("allow", "1.5.22 main session write_file of a hook file in organic mode", "write_file",
    hooks_file, agy_root, None, root_conversation_id=agy_root)
agy("allow", "1.5.22 main session write_file of an ordinary file in organic mode", "write_file",
    {"Path": "code.py"}, agy_root, None, root_conversation_id=agy_root)
agy("deny", "1.5.22 main session write_file of an ordinary file in full delegation", "write_file",
    {"Path": "code.py"}, agy_root, None, reason="bounded writer", root_conversation_id=agy_root, **FULL)
agy("deny", "1.5.22 main session write_file of a hook file in full delegation", "write_file",
    hooks_file, agy_root, None, reason="bounded writer", root_conversation_id=agy_root, **FULL)
agy("deny", "1.5.22 main session with matching rootConversationId is never native subagent", "write_file",
    {"Path": "code.py"}, agy_root, "child", reason="bounded writer", root_conversation_id=agy_root, **FULL)

multi_edit_ordinary = {
    "Edits": [
        {"Replacement": "LINE ONE", "Target": "line one"},
        {"Replacement": "LINE THREE", "Target": "line three"},
    ],
    "Path": str(workspace / "sample.txt"),
}
multi_edit_hook = {
    "Edits": [{"Replacement": "A", "Target": "a"}],
    "Path": str(workspace / ".agents/hooks.json"),
}
agy("deny", "1.5.22 main session multi-edit edit_file of workspace file in full delegation",
    "edit_file", multi_edit_ordinary, agy_root, None, reason="bounded writer", root_conversation_id=agy_root, **FULL)
agy("deny", "worker multi-edit edit_file of a hook file", "edit_file", multi_edit_hook, "agy-worker")
agy("deny", "1.5.22 native subagent multi-edit edit_file of a hook file", "edit_file",
    multi_edit_hook, agy_sub, None, root_conversation_id=agy_root, **FULL)
agy("allow", "worker multi-edit edit_file of an ordinary file", "edit_file", multi_edit_ordinary, "agy-worker")
agy("allow", "1.5.22 native subagent multi-edit edit_file of an ordinary file in full delegation",
    "edit_file", multi_edit_ordinary, agy_sub, None, root_conversation_id=agy_root, **FULL)

# Git internals (.git/hooks, .git/config, linked worktree common/gitdir) are never grantable.
worker("git-grant", ".git/hooks/pre-commit", ".git/config")
worker("codex-git-grant", ".git/hooks/pre-commit", ".git/config", runtime="codex")
worker("agy-git-grant", ".git/hooks/pre-commit", ".git/config", runtime="antigravity")
for target in (".git/hooks/pre-commit", ".git/config"):
    git_reason = (Path(target).name, "Git internal file")
    claude("deny", f"a worker edit of {target}", target, "plain",
           reason=git_reason, not_reason="agent hook or settings file")
    claude("deny", f"a worker edit of {target} even when listed in surfaces", target, "git-grant",
           reason=git_reason, not_reason="agent hook or settings file")
    codex("deny", f"worker patch of {target}", add(target), "codex-worker",
          reason="Git internal file", not_reason="agent hook or settings file")
    codex("deny", f"worker patch of {target} even when listed in surfaces", add(target), "codex-git-grant",
          reason="Git internal file", not_reason="agent hook or settings file")
    agy("deny", f"worker write_file of {target}", "write_file", {"Path": f"../{target}"}, "agy-worker",
        reason="Git internal file", not_reason="agent hook or settings file")
    agy("deny", f"worker write_file of {target} even when listed in surfaces", "write_file",
        {"Path": f"../{target}"}, "agy-git-grant", reason="Git internal file", not_reason="agent hook or settings file")

claude("deny", "an unverifiable .git path when git is missing", ".git/hooks/pre-commit", "plain",
       reason=("pre-commit", "Git internal file"), not_reason="agent hook or settings file", PATH=str(outside))
for target in ("src/a.py", "README.md", ".githooks/pre-commit"):
    claude("allow", f"ordinary worker write to {target}", target, "plain")
    codex("allow", f"ordinary worker patch of {target}", add(target), "codex-worker")
    agy("allow", f"ordinary worker write_file of {target}", "write_file", {"Path": f"../{target}"}, "agy-worker")

wt_main = scratch / "wt-main"
wt_ws = scratch / "wt-ws"
(wt_main / "src").mkdir(parents=True)
(wt_main / "src/a.py").write_text("x = 1\n")
git_env = env | {"GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@example.com",
                 "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@example.com"}
subprocess.run(["git", "init", "-q", str(wt_main)], env=git_env, check=True)
subprocess.run(["git", "-C", str(wt_main), "add", "src/a.py"], env=git_env, check=True)
subprocess.run(["git", "-C", str(wt_main), "commit", "-q", "-m", "init"], env=git_env, check=True)
subprocess.run(["git", "-C", str(wt_main), "worktree", "add", "-q", "-b", "wt", str(wt_ws)], env=git_env, check=True)
(wt_ws / "src").mkdir(exist_ok=True)
wt_common = wt_main / ".git"
wt_gitdir = wt_common / "worktrees" / "wt-ws"

for label, target in (
    ("linked worktree common hook", wt_common / "hooks" / "pre-commit"),
    ("linked worktree common config", wt_common / "config"),
    ("linked worktree config.worktree", wt_gitdir / "config.worktree"),
):
    rel_from_ws = os.path.relpath(target, wt_ws).replace("\\", "/")
    rel_from_src = os.path.relpath(target, wt_ws / "src").replace("\\", "/")
    claude("deny", f"worker edit of {label}", str(target), "plain",
           reason=(target.name, "Git internal file"), not_reason="agent hook or settings file", ws=wt_ws)
    codex("deny", f"worker patch of {label}", add(rel_from_ws), "codex-worker",
          ws=wt_ws, reason="Git internal file", not_reason="agent hook or settings file")
    agy("deny", f"worker write_file of {label}", "write_file", {"Path": rel_from_src}, "agy-worker",
        ws=wt_ws, reason="Git internal file", not_reason="agent hook or settings file")

for target in ("src/a.py", "README.md", ".githooks/pre-commit"):
    claude("allow", f"linked worktree ordinary write to {target}", target, "plain", ws=wt_ws)
    codex("allow", f"linked worktree ordinary patch of {target}", add(target), "codex-worker", ws=wt_ws)
    agy("allow", f"linked worktree ordinary write_file of {target}", "write_file",
        {"Path": f"../{target}"}, "agy-worker", ws=wt_ws)

bare_common, bare_ws = scratch / "bare-proj.git", scratch / "bare-ws"
subprocess.run(["git", "init", "-q", "--bare", str(bare_common)], env=git_env, check=True)
subprocess.run(["git", "-C", str(wt_main), "push", "-q", str(bare_common), "HEAD:main"], env=git_env, check=True)
subprocess.run(["git", "-C", str(bare_common), "worktree", "add", "-q", str(bare_ws), "main"], env=git_env, check=True)
for target in (bare_common / "config", bare_common / "hooks" / "pre-commit"):
    claude("deny", f"bare-repo worktree edit of {target.name}", str(target), "plain",
           reason=(target.name, "Git internal file"), not_reason="agent hook or settings file", ws=bare_ws)
claude("allow", "bare-repo worktree ordinary write to src/a.py", "src/a.py", "plain", ws=bare_ws)

nested_common = scratch / "proj.git"
nested_ws = nested_common / "main"
subprocess.run(["git", "clone", "-q", "--bare", str(wt_main), str(nested_common)], env=git_env, check=True)
subprocess.run(["git", "-C", str(nested_common), "worktree", "add", "-q", "main"], env=git_env, check=True)
(nested_ws / "src").mkdir(exist_ok=True)
for target in (nested_common / "config", nested_common / "hooks" / "pre-commit"):
    rel_from_ws = os.path.relpath(target, nested_ws).replace("\\", "/")
    rel_from_src = os.path.relpath(target, nested_ws / "src").replace("\\", "/")
    claude("deny", f"nested bare layout edit of {target.name}", str(target), "plain",
           reason=(target.name, "Git internal file"), not_reason="agent hook or settings file", ws=nested_ws)
    codex("deny", f"nested bare layout patch of {target.name}", add(rel_from_ws), "codex-worker",
          ws=nested_ws, reason="Git internal file", not_reason="agent hook or settings file")
    agy("deny", f"nested bare layout write_file of {target.name}", "write_file", {"Path": rel_from_src}, "agy-worker",
        ws=nested_ws, reason="Git internal file", not_reason="agent hook or settings file")
for target in ("src/a.py", "README.md"):
    claude("allow", f"nested bare layout ordinary write to {target}", target, "plain", ws=nested_ws)
    codex("allow", f"nested bare layout ordinary patch of {target}", add(target), "codex-worker", ws=nested_ws)
    agy("allow", f"nested bare layout ordinary write_file of {target}", "write_file",
        {"Path": f"../{target}"}, "agy-worker", ws=nested_ws)
claude("deny", "nested bare layout edit of workspace .git", str(nested_ws / ".git"), "plain",
       reason=(".git", "Git internal file"), not_reason="agent hook or settings file", ws=nested_ws)

claude("allow", "a nested fixture .git path in a Git workspace", "tests/fixtures/repo/.git/HEAD", "plain")
if symlinks:
    sym_ws, sym_git = scratch / "sym-ws", scratch / "sym.git"
    subprocess.run(["git", "init", "-q", str(sym_ws)], env=git_env, check=True)
    (sym_ws / ".git").rename(sym_git)
    (sym_ws / ".git").symlink_to(sym_git, target_is_directory=True)
    (sym_ws / "src").mkdir()
    claude("deny", "a .git/config edit when .git is a symlink", ".git/config", "plain",
           reason=("config", "Git internal file"), ws=sym_ws)
    claude("deny", "a resolved sym.git/config edit when .git is a symlink", str(sym_git / "config"), "plain",
           reason=("config", "Git internal file"), ws=sym_ws)
    claude("allow", "src/a.py when .git is a symlink", "src/a.py", "plain", ws=sym_ws)

broken_ws = scratch / "broken-git-ws"
(broken_ws / "src").mkdir(parents=True)
(broken_ws / ".git").write_text("not a gitdir\n")
claude("deny", "real resolution failure denies .git/config by spelling", ".git/config", "plain",
       reason=("config", "Git internal file"), not_reason="agent hook or settings file",
       ws=broken_ws, CLAUDE_PROJECT_DIR=str(broken_ws))
if symlinks:
    (broken_ws / "src/alias.cfg").symlink_to(broken_ws / ".git/config")
    claude("deny", "real resolution failure denies symlinked .git/config via resolved path",
           "src/alias.cfg", "plain", reason=("Git internal file",),
           not_reason="agent hook or settings file", ws=broken_ws, CLAUDE_PROJECT_DIR=str(broken_ws))
claude("allow", "real resolution failure allows ordinary src/a.py", "src/a.py", "plain",
       ws=broken_ws, CLAUDE_PROJECT_DIR=str(broken_ws))

nongit_ws = scratch / "nongit-ws"
(nongit_ws / "src").mkdir(parents=True)
fixture_git = "tests/fixtures/repo/.git/HEAD"
claude("allow", "non-Git folder allows .git/HEAD", ".git/HEAD", "plain",
       ws=nongit_ws, CLAUDE_PROJECT_DIR=str(nongit_ws))
claude("allow", "non-Git folder allows nested fixture .git path", fixture_git, "plain",
       ws=nongit_ws, CLAUDE_PROJECT_DIR=str(nongit_ws))
codex("allow", "non-Git folder allows nested fixture .git path", add(fixture_git), "codex-worker",
      ws=nongit_ws)
agy("allow", "non-Git folder allows nested fixture .git path", "write_file",
    {"Path": f"../{fixture_git}"}, "agy-worker", ws=nongit_ws)
claude("deny", "non-Git folder still denies .claude/settings.json", ".claude/settings.json", "plain",
       ws=nongit_ws, CLAUDE_PROJECT_DIR=str(nongit_ws))

for expected, (total, failed) in counts.items():
    print(f"{expected} cases: {total}, failed: {failed}")
sys.exit(any(failed for _, failed in counts.values()))
PY
