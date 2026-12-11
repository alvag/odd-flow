#!/usr/bin/env python3
"""Check writer launches and parent edits in Claude Code, Codex and Antigravity."""

import importlib.util
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import runpy
import sys
import time

CODEX = sys.argv[1:] == ["--runtime", "codex"]
ANTIGRAVITY = sys.argv[1:] == ["--runtime", "antigravity"]
ROOT_VAR = "PLUGIN_ROOT" if CODEX else "CLAUDE_PLUGIN_ROOT"
# Antigravity is rooted relative to this script, so inherited root variables cannot redirect it.
PLUGIN_ROOT = Path((None if ANTIGRAVITY else os.environ.get(ROOT_VAR)) or Path(__file__).resolve().parents[1])
SURFACE_SCRIPT = PLUGIN_ROOT / "skills" / "odd-flow" / "scripts" / "surface.py"
EDIT_PATH_FIELDS = {"Edit": "file_path", "Write": "file_path", "NotebookEdit": "notebook_path"}
# Codex replaces the hyphens of T3 Code's server names, and T3 Code 0.1.15 gives it the tool on `t3-code-direct`.
DELEGATE_TOOLS = (
    ("mcp__t3_code__delegate_task", "mcp__t3_code_direct__delegate_task") if CODEX
    else ("mcp__t3-code__delegate_task",)
)
LAUNCH_COMMAND = re.compile(r"(?<![\w-])orca[ \t]+orchestration[ \t]+(?:worker-start|task-create)(?![\w-])")
LITERAL_SPEC_FILE = re.compile(
    r"(?:^|[ \t])--spec-file(?:[ \t]+|=)"
    r"(?:'([^'$`*?~%\r\n]+)'|\"([^\"$`*?~%\r\n]+)\"|([^\s'\"$`*?~%\r\n]+))"
    r"(?=[ \t]|\Z)"
)
UNSUPPORTED_LAUNCH_SYNTAX = ("\n", "\r", ";", "&", "|", "<<", "$(", "`")
PATCH_HEADER = re.compile(r"\*\*\* (Add|Delete|Update) File: (.+)", re.DOTALL)
# Match Rust str::trim, not Python's extra ASCII record separators.
PATCH_WHITESPACE = " \t\n\r\v\f\x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
GIT_ENV_OVERRIDES = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
GIT_OPERATION_FILES = ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD")
GIT_OPERATION_DIRS = ("rebase-merge", "rebase-apply")
CONFLICT_CHECK_BUDGET_SECONDS = 3.0
UNMERGED_RECORD_HEADER = re.compile(r"[0-7]+ [0-9a-fA-F]+ [123]\Z")


def load_surface():
    sys.dont_write_bytecode = True
    module_spec = importlib.util.spec_from_file_location("odd_flow_surface", SURFACE_SCRIPT)
    module = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(module)
    return module


def load_prompt_hook():
    # The hook runs with -I, so the scripts directory is not on sys.path.
    sys.dont_write_bytecode = True
    script = Path(__file__).with_name("prompt-submit.py")
    spec = importlib.util.spec_from_file_location("odd_flow_prompt_submit", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stripped_git_env():
    return {key: value for key, value in os.environ.items() if key not in GIT_ENV_OVERRIDES}


def run_git_windows(argv, *, env, timeout):
    """Bound the whole Git process tree on Windows.

    subprocess.run kills only the direct child on timeout and then waits for its pipes without a
    limit, and Git for Windows' cmd\\git.exe launcher can leave a mingw64 child holding them.
    """
    import subprocess

    proc = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            subprocess.run(
                ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=2, check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        proc.kill()
        try:
            proc.communicate(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        raise
    return subprocess.CompletedProcess(argv, proc.returncode, stdout, stderr)


def run_git(args, *, cwd, env, timeout):
    import subprocess

    if sys.platform == "win32":
        return run_git_windows(
            ["git", "-C", str(cwd), "-c", "core.fsmonitor=false", *args], env=env, timeout=timeout,
        )
    return subprocess.run(
        ["git", "-C", str(cwd), "-c", "core.fsmonitor=false", *args],
        env=env, capture_output=True, timeout=timeout, check=False,
    )


def workspace_root(cwd, workspace_paths=()):
    import subprocess

    try:
        git = run_git(["rev-parse", "--show-toplevel"], cwd=cwd, env=stripped_git_env(), timeout=2)
    except (FileNotFoundError, subprocess.TimeoutExpired):
        git = None
    if git is not None and git.returncode == 0:
        toplevel = git.stdout.decode("utf-8").rstrip("\r\n")
        if toplevel:
            return Path(toplevel).resolve()
    if workspace_paths:
        resolved_cwd = cwd.resolve()
        roots = [Path(path).resolve() for path in workspace_paths]
        return next((root for root in roots if workspace_spelling(resolved_cwd, root).is_relative_to(root)), roots[0])
    fallback = None if CODEX or ANTIGRAVITY else os.environ.get("CLAUDE_PROJECT_DIR")
    return Path(fallback or cwd).resolve()


def env_workspace_root(cwd):
    """Return the Git top level from inherited GIT_* overrides when any is non-empty, else None."""
    if not any(os.environ.get(key) for key in GIT_ENV_OVERRIDES):
        return None
    git = run_git(["rev-parse", "--show-toplevel"], cwd=cwd, env=None, timeout=2)
    if git.returncode == 0:
        toplevel = git.stdout.decode("utf-8").rstrip("\r\n")
        if toplevel:
            return Path(toplevel).resolve()
    return None


def workspace_spelling(target, root):
    """Use the root's spelling for filesystem aliases, such as case on macOS."""
    depth = len(root.parts)
    if len(target.parts) >= depth and not target.is_relative_to(root):
        prefix = Path(*target.parts[:depth])
        try:
            if prefix.samefile(root):
                return root.joinpath(*target.parts[depth:])
        except (FileNotFoundError, NotADirectoryError):
            pass
    return target


def path_decision(target, root, temp_roots):
    """Classify a resolved target; workspace rules take precedence over temp."""
    if target.is_relative_to(root):
        if target.parent == root / "odd" / "tasks" and target.name.endswith(".md"):
            return None
        return "deny"
    if any(target.is_relative_to(temp_root) for temp_root in temp_roots):
        return None
    return "ask"


def target_decision(path, root, temp_roots, env_root=None):
    """Classify a resolved path against the stripped root, adding any env_root denial."""
    if env_root is not None and path_decision(workspace_spelling(path, env_root), env_root, temp_roots) == "deny":
        return "deny"
    return path_decision(workspace_spelling(path, root), root, temp_roots)


def system_temp_roots():
    import tempfile

    return [
        Path(path).resolve()
        for path in (tempfile.gettempdir(), os.environ.get("TMPDIR"), "/tmp", "/private/tmp")
        if path
    ]


def external_edit_reason(target):
    return (
        f"Parent edit to {target!r} outside the workspace requires confirmation. "
        "The parent writes it only after the user named the file and confirmed the exact diff."
    )


def edit_location(payload):
    """Return the directory edit targets are relative to, and Antigravity's workspace folders."""
    workspaces = payload.get("workspacePaths") if ANTIGRAVITY else None
    workspaces = workspaces if isinstance(workspaces, list) else []
    return Path(payload.get("cwd") or (workspaces[0] if workspaces else os.getcwd())), workspaces


def edit_target(cwd, target):
    # Codex PathUri::join removes dot segments before filesystem lookup.
    return Path(os.path.normpath(cwd / target)) if CODEX else cwd / target


def edit_paths(absolute):
    """Return the resolved target, followed by the link entry when the target is a symlink."""
    paths = [absolute.resolve()]
    if absolute.is_symlink():
        # Deletes, moves and replacements can affect the link entry, not just its referent.
        paths.append(absolute.parent.resolve() / absolute.name)
    return paths


def lexical_spelling(path, root):
    """Respell the shallowest ancestor that is the root, leaving the links below it unresolved."""
    for ancestor in reversed(path.parents):
        try:
            if ancestor.samefile(root):
                return root / path.relative_to(ancestor)
        except (FileNotFoundError, NotADirectoryError):
            break
    return path


def parent_edit_reason(target):
    return f"Parent edit denied for {target!r}. Full delegation sends workspace changes to a bounded writer."


def conflict_check_state(budget=CONFLICT_CHECK_BUDGET_SECONDS):
    return {
        "deadline": time.monotonic() + budget,
        "rev": {},
        "toplevels": {},
        "unmerged": {},
    }


def run_conflict_git(args, *, cwd, env, state):
    import subprocess

    remaining = state["deadline"] - time.monotonic()
    if remaining <= 0:
        return None
    try:
        return run_git(args, cwd=cwd, env=env, timeout=remaining)
    except (OSError, subprocess.TimeoutExpired):
        return None


def cached_toplevel_for(parent, toplevels, git_env):
    if git_env.get("GIT_CEILING_DIRECTORIES") or not parent.is_dir():
        return None
    try:
        parent_dev = parent.stat().st_dev
    except OSError:
        return None
    for toplevel in sorted(toplevels, key=lambda p: len(p.parts), reverse=True):
        if not parent.is_relative_to(toplevel):
            continue
        try:
            if toplevel.stat().st_dev != parent_dev:
                continue
        except OSError:
            continue
        cur = parent
        nested = False
        while cur != toplevel:
            if cur.name == ".git" or os.path.lexists(cur / ".git"):
                nested = True
                break
            cur = cur.parent
        if not nested:
            return toplevels[toplevel]
    return None


def parse_unmerged_paths(stdout, toplevel):
    raw = stdout.decode("utf-8")
    if not raw:
        return frozenset()
    if not raw.endswith("\0"):
        raise ValueError("unterminated ls-files output")
    pure_path = PureWindowsPath if os.name == "nt" else PurePosixPath
    paths = set()
    for record in raw[:-1].split("\0"):
        header, sep, relpath = record.partition("\t")
        if not sep or not relpath or not UNMERGED_RECORD_HEADER.fullmatch(header):
            raise ValueError("unexpected ls-files record")
        pure = pure_path(relpath)
        if relpath.startswith(("/", "\\")) or pure.is_absolute() or ".." in pure.parts:
            raise ValueError("unexpected ls-files path")
        paths.add(toplevel / relpath)
    return frozenset(paths)


def conflict_resolution_allowed(path, *, state=None):
    """Allow a parent edit only for an unmerged file of an active Git operation."""
    if state is None:
        state = conflict_check_state()
    try:
        normalized = Path(os.path.normpath(path if path.is_absolute() else os.path.abspath(path)))
        if path.is_symlink() or normalized.is_symlink():
            return False
        resolved = path.resolve()
        if resolved.is_dir():
            return False
        git_env = stripped_git_env()
        parent = resolved.parent
        while not parent.is_dir() and parent != parent.parent:
            parent = parent.parent
        if not parent.is_dir():
            return False
        if parent in state["rev"]:
            repo = state["rev"][parent]
            if repo is None:
                return False
        else:
            repo = cached_toplevel_for(parent, state["toplevels"], git_env)
            if repo is not None:
                state["rev"][parent] = repo
            else:
                rev = run_conflict_git(
                    ["rev-parse", "--show-toplevel", "--absolute-git-dir"],
                    cwd=parent, env={**git_env, "LC_ALL": "C"}, state=state,
                )
                if rev is None or rev.returncode != 0:
                    state["rev"][parent] = None
                    return False
                try:
                    lines = rev.stdout.decode("utf-8").splitlines()
                except UnicodeDecodeError:
                    state["rev"][parent] = None
                    return False
                if len(lines) != 2 or not lines[0] or not lines[1]:
                    state["rev"][parent] = None
                    return False
                toplevel = Path(lines[0]).resolve()
                git_dir = Path(lines[1])
                repo = (toplevel, git_dir)
                state["rev"][parent] = repo
                state["toplevels"][toplevel] = repo

        toplevel, git_dir = repo

        unmerged_entry = state["unmerged"].get(repo)
        if unmerged_entry is None:
            if not (
                any((git_dir / name).is_file() for name in GIT_OPERATION_FILES)
                or any((git_dir / name).is_dir() for name in GIT_OPERATION_DIRS)
            ):
                unmerged_entry = (False, frozenset())
            else:
                ls = run_conflict_git(["ls-files", "-u", "-z"], cwd=toplevel, env=git_env, state=state)
                if ls is None or ls.returncode != 0:
                    unmerged_entry = (False, frozenset())
                else:
                    try:
                        unmerged_entry = (True, parse_unmerged_paths(ls.stdout, toplevel))
                    except ValueError:
                        unmerged_entry = (False, frozenset())
            state["unmerged"][repo] = unmerged_entry

        active, unmerged = unmerged_entry
        if not active:
            return False
        lexical = lexical_spelling(normalized, toplevel)
        canonical = workspace_spelling(resolved, toplevel)
        return lexical == canonical and canonical in unmerged
    except Exception:
        return False


def parent_edit_decision(payload, field):
    try:
        agent_id = payload.get("agent_id")
        session_id = payload.get("session_id")
        prompt_hook = load_prompt_hook()
        if agent_id or prompt_hook.is_worker_session(session_id):
            return None, None
        if prompt_hook.mode_state(session_id).get("mode") != "full-delegation":
            return None, None

        tool_input = payload.get("tool_input")
        target = tool_input.get(field) if isinstance(tool_input, dict) else None
        if not isinstance(target, str) or not target or "\0" in target:
            return None, None
        cwd = Path(payload.get("cwd") or os.getcwd())
        target_path = edit_target(cwd, target)
        resolved = target_path.resolve()
        root = workspace_root(cwd)
        env_root = env_workspace_root(cwd)
        decision = target_decision(resolved, root, system_temp_roots(), env_root)
    except Exception:
        return None, None
    if decision == "deny":
        if conflict_resolution_allowed(target_path):
            return None, None
        return decision, parent_edit_reason(target)
    if decision == "ask":
        return decision, external_edit_reason(target)
    return None, None


def patch_targets(command):
    """Read the local Codex patch grammar for target classification, not application."""
    if not isinstance(command, str) or "\0" in command:
        raise ValueError("invalid patch command")
    lines = command.strip(PATCH_WHITESPACE).split("\n")
    if lines[0].removesuffix("\r") in {"<<EOF", "<<'EOF'", '<<"EOF"'} and lines[-1].endswith("EOF"):
        lines = lines[1:-1]
    if (
        len(lines) < 3
        or lines[0].strip(PATCH_WHITESPACE) != "*** Begin Patch"
        or lines[-1].strip(PATCH_WHITESPACE) != "*** End Patch"
    ):
        raise ValueError("missing patch boundaries or hunks")

    targets = []
    hunk = None
    moved = False
    chunk = None
    for raw in lines[1:-1]:
        line = raw.removesuffix("\r")
        tail = line.rstrip(PATCH_WHITESPACE)
        header = PATCH_HEADER.fullmatch(tail if hunk == "Update" else tail.lstrip(PATCH_WHITESPACE))
        if header:
            if hunk == "Update" and (chunk == "empty" or (chunk is None and not moved)):
                raise ValueError("empty update")
            hunk, target = header.groups()
            targets.append(target)
            moved, chunk = False, None
        elif hunk == "Add" and line.startswith("+"):
            continue
        elif hunk == "Update":
            if chunk is None and not moved and tail.startswith("*** Move to: "):
                targets.append(tail[len("*** Move to: "):])
                moved = True
            elif (tail == "@@" or tail.startswith("@@ ")) and chunk != "empty":
                chunk = "empty"
            elif tail == "*** End of File" and chunk == "body":
                chunk = "eof"
            elif chunk == "eof" and not tail:
                continue
            elif chunk != "eof" and (not line or line.startswith((" ", "+", "-"))):
                chunk = "body"
            else:
                raise ValueError("unrecognized update line")
        else:
            # An environment selector is not a host path and cannot be classified here.
            raise ValueError("unrecognized patch header or non-local environment")
    if hunk == "Update" and (chunk == "empty" or (chunk is None and not moved)):
        raise ValueError("empty update")
    return targets


def codex_patch_denial(payload):
    try:
        # The tagged runtime sets agent_id for ThreadSpawn children only.
        agent_id = payload.get("agent_id")
        native = isinstance(agent_id, str) and bool(agent_id)
        session_id = payload.get("session_id")
        prompt_hook = load_prompt_hook()
        if native or prompt_hook.is_worker_session(session_id):
            return None
        if prompt_hook.mode_state(session_id).get("mode") != "full-delegation":
            return None

        targets = patch_targets(payload["tool_input"]["command"])
        cwd = Path(payload["cwd"])
        if not cwd.is_absolute() or not cwd.is_dir():
            return None
        root = workspace_root(cwd)
        env_root = env_workspace_root(cwd)
        temp_roots = system_temp_roots()
        conflict_state = conflict_check_state()
        for target in targets:
            target_path = edit_target(cwd, target)
            for path in edit_paths(target_path):
                decision = target_decision(path, root, temp_roots, env_root)
                if decision == "deny":
                    if conflict_resolution_allowed(target_path, state=conflict_state):
                        continue
                    return parent_edit_reason(target)
                if decision == "ask":
                    return external_edit_reason(target)
    except Exception:
        return None
    return None


def codex_spawn_prompt(tool_input):
    """Recover the role brief from native plaintext or v1 structured text."""
    if not isinstance(tool_input, dict):
        return None
    message = tool_input.get("message")
    if isinstance(message, str):
        return message
    items = tool_input.get("items")
    if isinstance(items, list):
        return "\n".join(
            item["text"] for item in items
            if isinstance(item, dict) and item.get("type") == "text"
            and isinstance(item.get("text"), str)
        )
    return None


def check_writer_brief(surface, text, source=None):
    try:
        if not surface.is_writer(text):
            return None
        try:
            surface.check(text)
        except surface.SurfaceError as exc:
            return f"{source}: {exc}" if source else str(exc)
    except Exception:
        return None
    return None


def denial_reason(payload):
    tool = payload.get("tool_name")
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return None
    if tool in DELEGATE_TOOLS or (CODEX and tool == "spawn_agent") or (not CODEX and tool in {"Agent", "Task"}):
        if tool in DELEGATE_TOOLS:
            prompt = tool_input.get("task")
        else:
            prompt = codex_spawn_prompt(tool_input) if CODEX else tool_input.get("prompt")
        if not isinstance(prompt, str):
            return None
        try:
            return check_writer_brief(load_surface(), prompt)
        except Exception:
            return None
    if tool == "Bash" or (tool == "PowerShell" and not (CODEX or ANTIGRAVITY)):
        command = tool_input.get("command")
        if not isinstance(command, str):
            return None
        if any(sep in command for sep in UNSUPPORTED_LAUNCH_SYNTAX):
            return None
        if not LAUNCH_COMMAND.search(command) or command.count("--spec-file") != 1:
            return None
        matches = LITERAL_SPEC_FILE.findall(command)
        if len(matches) != 1:
            return None
        raw_path = next(group for group in matches[0] if group)
        try:
            surface = load_surface()
            cwd = payload.get("cwd") or os.getcwd()
            spec = surface.read_spec(Path(cwd) / raw_path)
        except Exception:
            return None
        return check_writer_brief(surface, spec, f"spec file {raw_path!r}")
    return None


ANTIGRAVITY_EDIT_TOOLS = {
    "write_file": "Path", "edit_file": "Path", "write_to_file": "TargetFile",
    "replace_file_content": "TargetFile", "multi_replace_file_content": "TargetFile",
}


def antigravity_native_subagent(payload):
    """Return True when payload comes from an Antigravity native subagent."""
    conversation_id = payload.get("conversationId")
    root_id = payload.get("rootConversationId")
    if isinstance(root_id, str) and root_id:
        return isinstance(conversation_id, str) and bool(conversation_id) and root_id != conversation_id
    agent_id = payload.get("agent_id")
    return isinstance(agent_id, str) and bool(agent_id)


def antigravity_scratch_root(payload):
    """Return the current conversation's scratch folder, or None when the payload does not name it."""
    artifact = payload.get("artifactDirectoryPath")
    conversation = payload.get("conversationId")
    if not (isinstance(artifact, str) and artifact and isinstance(conversation, str) and conversation):
        return None
    try:
        if not os.path.isabs(artifact):
            return None
        resolved = Path(artifact).resolve()
    except (OSError, ValueError, RuntimeError):
        return None
    # Left unresolved: a scratch link must not move the exemption to its referent.
    return resolved / "scratch" if resolved.name == conversation else None


def antigravity_edit_decision(payload, args, field):
    """Classify a parent edit; returns (decision, reason) with decision None to allow."""
    try:
        conversation = payload.get("conversationId")
        native = antigravity_native_subagent(payload)
        prompt_hook = load_prompt_hook()
        if native or prompt_hook.is_worker_session(conversation):
            return None, None
        if prompt_hook.mode_state(conversation).get("mode") != "full-delegation":
            return None, None
        target = args.get(field)
        if not isinstance(target, str) or not target or "\0" in target:
            return None, None
        cwd, workspaces = edit_location(payload)
        target_path = edit_target(cwd, target)
        paths = edit_paths(target_path)
        root = workspace_root(cwd, workspaces)
        env_root = env_workspace_root(cwd)
        temp_roots = system_temp_roots()
        scratch_root = antigravity_scratch_root(payload)
        # resolve() follows a link before '..' while the tool may collapse '..' first, so they can disagree.
        if scratch_root is not None and ".." not in target_path.parts:
            temp_roots.append(scratch_root)
        decisions = [target_decision(path, root, temp_roots, env_root) for path in paths]
    except Exception:
        return None, None
    if "deny" in decisions:
        if not conflict_resolution_allowed(target_path):
            return "deny", parent_edit_reason(target)
    if "ask" in decisions:
        return "force_ask", external_edit_reason(target)
    return None, None


def antigravity_main():
    decision, reason = None, None
    try:
        payload = json.loads(sys.stdin.buffer.read().decode("utf-8"))
        call = payload.get("toolCall")
        name = call.get("name")
        args = call.get("args")
        args = args if isinstance(args, dict) else {}
        if name in ANTIGRAVITY_EDIT_TOOLS:
            decision, reason = antigravity_edit_decision(payload, args, ANTIGRAVITY_EDIT_TOOLS[name])
        elif name == "call_mcp_tool":
            if args.get("ServerName") == "t3-code" and args.get("ToolName") == "delegate_task":
                reason = denial_reason({"tool_name": DELEGATE_TOOLS[0], "tool_input": args.get("Arguments")})
                decision = "deny" if reason else None
        elif name in {"run_command", "invoke_subagent"}:
            workspaces = payload.get("workspacePaths")
            normalized = {
                "cwd": payload.get("cwd") or (workspaces[0] if isinstance(workspaces, list) and workspaces else None),
                "conversationId": payload.get("conversationId"),
                "agent_id": (payload.get("agent_id") or payload.get("conversationId"))
                if antigravity_native_subagent(payload) else None,
            }
            if name == "run_command":
                normalized |= {
                    "tool_name": "Bash",
                    "tool_input": {"command": args.get("CommandLine")},
                    "workspacePaths": workspaces,
                }
            else:
                normalized |= {"tool_name": "Agent", "tool_input": {"prompt": args.get("Prompt")}}
            reason = denial_reason(normalized)
            decision = "deny" if reason else None
    except Exception:  # Internal errors and unreadable payloads must not block a tool call.
        decision, reason = None, None
    output = {"decision": decision or "allow"}
    if reason:
        output["reason"] = f"odd-flow: {reason}"
    print(json.dumps(output))


def opted_out():
    try:
        return runpy.run_path(str(Path(__file__).with_name("optout.py")))["is_disabled"]()
    except OSError:
        return False


def main():
    if opted_out():
        return 0
    if ANTIGRAVITY:
        return antigravity_main()
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8"))
    if not isinstance(payload, dict):
        return 0
    field = EDIT_PATH_FIELDS.get(payload.get("tool_name"))
    if CODEX and payload.get("tool_name") == "apply_patch":
        decision, reason = "deny", codex_patch_denial(payload)
    elif not CODEX and field:
        decision, reason = parent_edit_decision(payload, field)
    else:
        decision, reason = "deny", denial_reason(payload)
    if reason:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": f"odd-flow: {reason}",
        }}))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # Internal errors and unreadable payloads must not block a tool call.
        if ANTIGRAVITY:
            print(json.dumps({"decision": "allow"}))
        sys.exit(0)
