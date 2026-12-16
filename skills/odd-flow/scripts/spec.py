#!/usr/bin/env python3
"""Build a worker spec from a role prompt and a body file."""

import argparse
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile

# Isolated mode omits the script directory. Always import the bundled profile.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
sys.dont_write_bytecode = True
from profile import PROMPT_ROLES, ProfileError, configure_cli_output
import surface


ROLES_DIR = Path(__file__).resolve().parents[1] / "assets" / "roles"
PROMPT_HOOK = Path(__file__).resolve().parents[3] / "scripts" / "prompt-submit.py"
ANTIGRAVITY_SCRATCH_RULE = (
    "In scratch, never edit or overwrite a file with a file tool: write a new file with a new name instead."
)
ANTIGRAVITY_WORKTREE_RULE = (
    "Run git outside the terminal sandbox and do not read `.git` with a file tool."
)


def available_roles():
    return tuple(role for role in PROMPT_ROLES if (ROLES_DIR / f"{role}.md").is_file())


def issue_worker_marker(role):
    """Return a marker line with a new token, and the function that removes its record."""
    try:
        # The hook that consumes the token also owns the record format and the directory checks.
        spec = importlib.util.spec_from_file_location("odd_flow_prompt_submit", PROMPT_HOOK)
        hook = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hook)
        return f"odd-flow-worker: {role} {hook.issue_worker_token(role)}", hook.consume_worker_token
    except (OSError, ValueError, RuntimeError) as exc:
        raise RuntimeError(f"cannot issue worker token: {exc}") from exc


def write_private(path, content):
    # A new file that replaces the old one: the token never reaches a file that others can already read.
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(content)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def is_linked_worktree(cwd):
    """Return True when cwd is inside a linked Git worktree (git-dir differs from common-dir)."""
    git_env = {**os.environ, "LC_ALL": "C", "LANGUAGE": "C"}
    # Strip inherited repo overrides so git inspects cwd rather than a parent hook's repository.
    for var in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR"):
        git_env.pop(var, None)
    try:
        proc = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--git-dir", "--git-common-dir"],
            stdin=subprocess.DEVNULL,
            env=git_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=10,
        )
    except FileNotFoundError as exc:
        real_cwd = Path(os.path.realpath(cwd))
        if any(os.path.lexists(path / ".git") for path in (real_cwd, *real_cwd.parents)):
            raise ProfileError(
                f"cannot determine git worktree status for {cwd!r}: git executable is missing"
            ) from exc
        return False
    except (OSError, subprocess.SubprocessError) as exc:
        raise ProfileError(f"cannot determine git worktree status for {cwd!r}: {exc}") from exc

    if proc.returncode == 0:
        lines = proc.stdout.splitlines()
        if len(lines) < 2:
            raise ProfileError(f"cannot determine git worktree status for {cwd!r}: unexpected git output")
        git_dir = os.path.normcase(os.path.realpath(os.path.join(cwd, lines[0].strip())))
        common_dir = os.path.normcase(os.path.realpath(os.path.join(cwd, lines[1].strip())))
        return git_dir != common_dir
    if proc.returncode == 128 and "not a git repository" in proc.stderr.lower():
        return False
    detail = proc.stderr.strip() or proc.stdout.strip() or f"exit status {proc.returncode}"
    raise ProfileError(f"cannot determine git worktree status for {cwd!r}: {detail}")


def antigravity_rules_section(body_text, cwd):
    """Build the Antigravity rules section for sentences not already present in body_text."""
    rules = []
    if ANTIGRAVITY_SCRATCH_RULE not in body_text:
        rules.append(ANTIGRAVITY_SCRATCH_RULE)
    if is_linked_worktree(cwd) and ANTIGRAVITY_WORKTREE_RULE not in body_text:
        rules.append(ANTIGRAVITY_WORKTREE_RULE)
    if not rules:
        return ""
    return "## Antigravity rules\n\n" + "\n\n".join(rules)


def extract_surface_sections(body_text):
    """Extract all top-level '## Allowed edit surfaces' sections verbatim, ignoring code fences."""
    raw_lines = body_text.splitlines()
    fenced_lines = list(surface.outside_fences(body_text, []))
    sections = []
    current = None
    for i, (raw_line, fenced_line) in enumerate(zip(raw_lines, fenced_lines)):
        is_setext = bool(
            fenced_line.strip()
            and i + 1 < len(fenced_lines)
            and surface.SETEXT_UNDERLINE.fullmatch(fenced_lines[i + 1])
        )
        is_heading = (
            fenced_line == surface.HEADING
            or bool(surface.ATX_HEADING.match(fenced_line))
            or is_setext
        )
        if is_heading:
            if current is not None:
                while current and not current[-1].strip():
                    current.pop()
                sections.append("\n".join(current))
                current = None
            if fenced_line == surface.HEADING:
                current = [raw_line]
            continue
        if current is not None:
            current.append(raw_line)
    if current is not None:
        while current and not current[-1].strip():
            current.pop()
        sections.append("\n".join(current))
    return "\n\n".join(sections)


def resolved_spec_out_path(out_path, worker_token):
    """Return the canonical path of the file that receives the built spec."""
    # write_private replaces a final symlink itself, while plain open() writes through it.
    if worker_token and out_path.name not in ("", ".", ".."):
        return os.path.join(os.path.realpath(out_path.parent), out_path.name)
    return os.path.realpath(out_path)


def build_pointer_spec(role, resolved_out_path, surface_section):
    """Build a Codex pointer spec pointing to resolved_out_path."""
    parts = [
        f"# Role: {role}",
        f"Read the whole file at {resolved_out_path} before anything else and follow it as your task spec.",
    ]
    if role == "write":
        parts.append(surface_section)
    return "\n\n".join(parts) + "\n"


def build_spec(args):
    roles = available_roles()
    if args.role not in roles:
        raise ProfileError(f"unknown role {args.role!r} (known: {', '.join(roles)})")
    if args.target_agent is not None and not args.target_agent.strip():
        raise ProfileError("--target-agent must be a non-empty string")
    if args.cwd is not None and args.target_agent != "antigravity":
        raise ProfileError("--cwd requires --target-agent antigravity")
    if args.pointer_out is not None and args.target_agent != "codex":
        raise ProfileError("--pointer-out requires --target-agent codex")
    out_path = Path(args.out)
    pointer_path = Path(args.pointer_out) if args.pointer_out is not None else None
    if pointer_path is not None and os.path.realpath(pointer_path) == os.path.realpath(out_path):
        raise ProfileError("--pointer-out must differ from --out")
    cwd = args.cwd if args.cwd is not None else os.getcwd()
    if not os.path.isdir(cwd):
        raise ProfileError(f"worker directory {cwd!r} does not exist or is not a directory")

    role_path = ROLES_DIR / f"{args.role}.md"
    try:
        role_text = role_path.read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise ProfileError(f"cannot read role file {str(role_path)!r}: {exc}") from exc

    body_path = Path(args.body)
    try:
        if not body_path.is_file():
            raise OSError("not a readable regular file")
        body_text = body_path.read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise ProfileError(f"cannot read body file {args.body!r}: {exc}") from exc

    stripped_body = body_text.lstrip("\ufeff")
    first_line = next((line.strip() for line in stripped_body.splitlines() if line.strip()), "")
    if first_line.casefold().startswith("# role:"):
        raise ProfileError(f"body file {args.body!r} already starts with a '# Role:' header")

    parts = [f"# Role: {args.role}", role_text.strip("\r\n")]
    clean_body = stripped_body.lstrip("\r\n").rstrip("\r\n")
    if clean_body:
        parts.append(clean_body)
    if args.target_agent == "antigravity":
        extra = antigravity_rules_section(clean_body, cwd)
        if extra:
            parts.append(extra)
    pointer_content = None
    if pointer_path is not None:
        surface_section = extract_surface_sections(clean_body) if args.role == "write" else ""
        pointer_content = build_pointer_spec(
            args.role, resolved_spec_out_path(out_path, args.worker_token), surface_section
        )
    if args.role == "write":
        surface.check("\n\n".join(parts) + "\n")
        if pointer_content is not None:
            surface.check(pointer_content)

    if args.worker_token:
        marker, discard_token = issue_worker_marker(args.role)
        parts.insert(1, marker)
    content = "\n\n".join(parts) + "\n"

    try:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        if args.worker_token:
            write_private(out_path, content)
        else:
            with out_path.open("w", encoding="utf-8", newline="\n") as handle:
                handle.write(content)
    except OSError as exc:
        if args.worker_token:
            discard_token(marker)
        raise RuntimeError(f"cannot write spec file {args.out!r}: {exc}") from exc

    if pointer_content is not None:
        try:
            pointer_path.parent.mkdir(parents=True, exist_ok=True)
            with pointer_path.open("w", encoding="utf-8", newline="\n") as handle:
                handle.write(pointer_content)
        except OSError as exc:
            try:
                out_path.unlink(missing_ok=True)
            except OSError:
                pass
            if args.worker_token:
                discard_token(marker)
            raise RuntimeError(f"cannot write pointer spec file {args.pointer_out!r}: {exc}") from exc
    return out_path


def main(argv=None):
    configure_cli_output()
    parser = argparse.ArgumentParser(prog="spec.py", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    build_cmd = sub.add_parser("build", help="combine a role prompt and body file into a worker spec")
    build_cmd.add_argument("--role", required=True, help="worker role (explore, write, verify, review, refute, advise)")
    build_cmd.add_argument("--body", required=True, help="path to the spec body file")
    build_cmd.add_argument("--out", required=True, help="output spec file path")
    build_cmd.add_argument(
        "--worker-token", action="store_true",
        help="issue a one-use token (valid for 15 minutes) and write its worker marker after the role line; "
             "on POSIX, only the owner can read the output file",
    )
    build_cmd.add_argument(
        "--target-agent",
        help="target worker agent (for example claude, codex, antigravity); antigravity appends required rules",
    )
    build_cmd.add_argument(
        "--cwd",
        help="worker directory for the linked-worktree check (requires --target-agent antigravity; default: current directory)",
    )
    build_cmd.add_argument(
        "--pointer-out",
        help="write a Codex pointer spec to this path (requires --target-agent codex)",
    )
    args = parser.parse_args(argv)
    try:
        out_path = build_spec(args)
    except (ProfileError, surface.SurfaceError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 2
    except (OSError, RuntimeError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 1
    print(str(out_path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
