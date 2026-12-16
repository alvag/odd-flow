#!/usr/bin/env python3
"""Install or update the odd-flow core block in the current agent's global instructions file.

`plan` prints the target file and a unified diff without writing.
`apply` writes the block, after backing up the existing file.
`remove` removes the block, after backing up the existing file.
Only text between the odd-flow markers is ever changed.
"""

import argparse
import difflib
import errno
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

START = "<!-- odd-flow:core -->"
END = "<!-- /odd-flow:core -->"
BLOCK_RE = re.compile(re.escape(START) + r".*?" + re.escape(END) + r"(?:\r?\n)?", re.S)

SKILL_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE_BLOCKS = {
    "organic": "core-block.md",
    "full-delegation": "core-block-full-delegation.md",
}
PROFILE_SCRIPT = os.path.join(SKILL_DIR, "scripts", "profile.py")

# Global instructions file per runtime, relative to its config directory (or HOME).
CONFIG_DIRS = {
    "claude": ("CLAUDE_CONFIG_DIR", ".claude"),
    "codex": ("CODEX_HOME", ".codex"),
    "antigravity": (None, ".gemini"),
}
TARGETS = {
    "claude": os.path.join(".claude", "CLAUDE.md"),
    "codex": os.path.join(".codex", "AGENTS.md"),
    "antigravity": os.path.join(".gemini", "GEMINI.md"),
}
TARGET_FILES = {
    runtime: os.path.basename(target) for runtime, target in TARGETS.items()
}

class InitError(Exception):
    pass


class SymlinkError(InitError):
    def __init__(self, path):
        super().__init__(f"{path} is a symlink; pass --target with the real file")


def detect_runtime():
    import runpy

    return runpy.run_path(PROFILE_SCRIPT)["runtime_session"]()[2]


def config_dir(runtime):
    if runtime not in CONFIG_DIRS:
        raise InitError("cannot detect the agent runtime; pass --runtime claude|codex|antigravity or --target <file>")
    env_var, default_dir = CONFIG_DIRS[runtime]
    value = os.environ.get(env_var) if env_var else None
    if value:
        return Path(value).absolute()
    return Path.home() / default_dir


def _resolve_target(runtime, explicit):
    if explicit:
        return os.path.abspath(os.path.expanduser(explicit)), False
    runtime = runtime or detect_runtime()
    if runtime not in TARGETS:
        raise InitError("cannot detect the agent runtime; pass --runtime claude|codex|antigravity or --target <file>")
    env_var, _ = CONFIG_DIRS[runtime]
    from_env = bool(env_var and os.environ.get(env_var))
    return os.path.join(str(config_dir(runtime)), TARGET_FILES[runtime]), from_env


def target_path(runtime, explicit):
    path, _ = _resolve_target(runtime, explicit)
    return path


def resolve_mode(override):
    mode, source, _ = resolve_mode_state(override)
    return mode, source


def resolve_mode_state(override):
    if override is not None:
        return override, "--mode", None
    try:
        done = subprocess.run(
            [sys.executable, "-I", "-X", "utf8", PROFILE_SCRIPT, "mode", "--json"],
            capture_output=True, timeout=5, check=False,
        )
        if done.returncode:
            raise ValueError((done.stderr or done.stdout).decode("utf-8").strip() or f"exit {done.returncode}")
        state = json.loads(done.stdout.decode("utf-8"))
        mode, source = state["mode"], state["source"]
        if not isinstance(mode, str) or mode not in CORE_BLOCKS:
            raise ValueError(f"unknown mode {mode!r}")
        if not isinstance(source, str) or not source:
            raise ValueError("missing mode source")
        profile_source = state.get("profile_source")
        if profile_source is not None and (not isinstance(profile_source, str) or not profile_source):
            raise ValueError("invalid profile source")
        return mode, source, profile_source
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as exc:
        raise InitError(f"cannot resolve mode ({exc}); pass --mode organic|full-delegation") from exc


def is_session_only(source, profile_source=None):
    return (
        source == "env ODD_ORCHESTRATOR_MODE"
        or source.startswith("session (")
        or profile_source == "env ODD_PROFILE"
        or (isinstance(profile_source, str) and profile_source.startswith("session ("))
    )


def warn_if_session_only(source, profile_source=None):
    if is_session_only(source, profile_source):
        print("warning: the resolved mode is session-only, but the installed block is persistent")


def detect_line_ending(text):
    idx = text.find("\n")
    if idx == -1:
        return os.linesep
    if idx > 0 and text[idx - 1] == "\r":
        return "\r\n"
    return "\n"


def rendered_block(mode, newline="\n"):
    with open(os.path.join(SKILL_DIR, "assets", CORE_BLOCKS[mode]), encoding="utf-8") as handle:
        body = handle.read().strip("\n")
    block = f"{START}\n{body}\n{END}\n"
    return block if newline == "\n" else block.replace("\n", newline)


def existing_block(current):
    matches = list(BLOCK_RE.finditer(current))
    if len(matches) > 1:
        raise InitError("the file has more than one odd-flow block; fix it by hand first")
    if current.count(START) != current.count(END) or current.count(START) != len(matches):
        raise InitError("the file has an unbalanced odd-flow marker; fix it by hand first")
    return matches[0] if matches else None


def updated_content(current, block, match, newline="\n"):
    """Return the new file content with exactly one odd-flow block."""
    if match:
        return current[:match.start()] + block + current[match.end():]
    if not current:
        return block
    if re.search(r"(?:\r?\n){2}$", current):
        separator = ""
    elif current.endswith("\n"):
        separator = newline
    else:
        separator = newline * 2
    return current + separator + block


def read_current(path):
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return ""
    if stat.S_ISLNK(mode):
        raise SymlinkError(path)
    if not stat.S_ISREG(mode):
        raise InitError(f"{path} is not a regular file")

    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return ""
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise SymlinkError(path) from exc
        raise
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise InitError(f"{path} is not a regular file")
        with os.fdopen(fd, encoding="utf-8", closefd=False, newline="") as handle:
            return handle.read()
    finally:
        os.close(fd)


def format_apply_lines(command, platform):
    bash = shlex.join(command)
    if platform != "nt":
        return f"apply: {bash}"
    # Match the PowerShell single-quote rule in profile.py's shell_quote.
    quoted = ["'" + re.sub("['\u2018\u2019\u201a\u201b]", lambda m: m.group() * 2, arg) + "'" for arg in command]
    return f"apply (PowerShell): & {' '.join(quoted)}\napply (bash): {bash}"


def cmd_plan(args):
    path, from_env = _resolve_target(args.runtime, args.target)
    current = read_current(path)
    match = existing_block(current)
    mode, source, profile_source = resolve_mode_state(args.mode)
    newline = detect_line_ending(current)
    block = rendered_block(mode, newline)
    new = updated_content(current, block, match, newline)
    print(f"target: {path} ({'exists' if os.path.exists(path) else 'will be created'})")
    print(f"mode: {mode} ({source}); block: assets/{CORE_BLOCKS[mode]}")
    if match:
        normalized = match[0].replace("\r\n", "\n").rstrip("\n")
        installed = next(
            (name for name in CORE_BLOCKS if normalized == rendered_block(name).rstrip("\n")),
            "unknown",
        )
        print(f"installed mode: {installed}")
    warn_if_session_only(source, profile_source)
    command = [sys.executable, os.path.abspath(__file__), "apply", "--mode", mode]
    if args.runtime is not None:
        command.extend(["--runtime", args.runtime])
    if args.target is not None:
        command.extend(["--target", path])
    elif from_env:
        command.extend(["--target", os.path.realpath(path)])
    print(format_apply_lines(command, os.name))
    if new == current:
        print("status: up to date, nothing to write")
        return
    print("status: changes pending")
    diff = difflib.unified_diff(
        current.splitlines(keepends=True), new.splitlines(keepends=True),
        fromfile=f"{path} (current)", tofile=f"{path} (after init)",
    )
    sys.stdout.writelines(diff)


def write_atomic(path, text):
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=parent, prefix=".odd-flow-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            handle.write(text)
        if os.path.exists(path):
            shutil.copymode(path, tmp)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def cmd_apply(args):
    path = target_path(args.runtime, args.target)
    current = read_current(path)
    match = existing_block(current)
    mode, source, profile_source = resolve_mode_state(args.mode)
    newline = detect_line_ending(current)
    new = updated_content(current, rendered_block(mode, newline), match, newline)
    if new == current:
        print(f"{path}: up to date, nothing written")
    else:
        backup = None
        if os.path.exists(path):
            backup = f"{path}.bak-odd-flow-{time.strftime('%Y%m%d-%H%M%S')}"
            shutil.copy2(path, backup)
        write_atomic(path, new)
        print(f"{path}: odd-flow block written" + (f"; backup: {backup}" if backup else " (new file)"))
    print(f"mode: {mode}; block: assets/{CORE_BLOCKS[mode]}")
    warn_if_session_only(source, profile_source)


def cmd_remove(args):
    path = target_path(args.runtime, args.target)
    current = read_current(path)
    if START not in current:
        print(f"{path}: no odd-flow block")
        return
    match = existing_block(current)
    new = current[:match.start()] + current[match.end():]
    if not new.strip():
        result = ""
    elif match.end() == len(current) and re.search(r"(?:\r?\n){2}$", new):
        result = new[:-2] if new.endswith("\r\n") else new[:-1]
    else:
        result = new
    backup = f"{path}.bak-odd-flow-{time.strftime('%Y%m%d-%H%M%S')}"
    shutil.copy2(path, backup)
    write_atomic(path, result)
    print(f"{path}: odd-flow block removed; backup: {backup}")


def main(argv=None):
    import runpy

    runpy.run_path(PROFILE_SCRIPT)["configure_cli_output"]()
    parser = argparse.ArgumentParser(prog="init.py", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    for name, func, text in (
        ("plan", cmd_plan, "show the target and the diff without writing"),
        ("apply", cmd_apply, "write the block, backing up the file first"),
        ("remove", cmd_remove, "remove the block, backing up the file first"),
    ):
        cmd = sub.add_parser(name, help=text)
        cmd.add_argument("--runtime", choices=sorted(TARGETS))
        cmd.add_argument("--target", help="explicit instructions file (overrides --runtime)")
        if name != "remove":
            cmd.add_argument("--mode", choices=CORE_BLOCKS, help="override the resolved orchestrator mode")
        cmd.set_defaults(func=func)
    args = parser.parse_args(argv)
    try:
        args.func(args)
    except (InitError, OSError, RuntimeError) as exc:
        print(f"odd-flow init: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
