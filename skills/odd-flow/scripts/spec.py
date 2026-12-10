#!/usr/bin/env python3
"""Build a worker spec from a role prompt and a body file."""

import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile

# Isolated mode omits the script directory. Always import the bundled profile.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
sys.dont_write_bytecode = True
from profile import PROMPT_ROLES, ProfileError, configure_cli_output


ROLES_DIR = Path(__file__).resolve().parents[1] / "assets" / "roles"
PROMPT_HOOK = Path(__file__).resolve().parents[3] / "scripts" / "prompt-submit.py"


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


def build_spec(args):
    roles = available_roles()
    if args.role not in roles:
        raise ProfileError(f"unknown role {args.role!r} (known: {', '.join(roles)})")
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
    if args.worker_token:
        marker, discard_token = issue_worker_marker(args.role)
        parts.insert(1, marker)
    content = "\n\n".join(parts) + "\n"

    out_path = Path(args.out)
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
    args = parser.parse_args(argv)
    try:
        out_path = build_spec(args)
    except ProfileError as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 2
    except (OSError, RuntimeError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 1
    print(str(out_path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
