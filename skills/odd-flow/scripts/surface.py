#!/usr/bin/env python3
"""Validate the edit surface declared in a bounded writer spec."""

import argparse
import fnmatch
import glob
import ntpath
import os
from pathlib import Path
import re
import sys

ROLE = "# Role: write"
HEADING = "## Allowed edit surfaces"
ATX_HEADING = re.compile(r"^ {0,3}#{1,6}(?:[ \t]|$)")
SETEXT_UNDERLINE = re.compile(r"^ {0,3}(?:=+|-+)[ \t]*$")
FENCE = re.compile(r"^ {0,3}(~{3,}|`{3,})(.*)$")
LIST_OR_QUOTE = re.compile(r"^(?:[-*+>]|\d+[.)])[ \t]+")


class SurfaceError(ValueError):
    """A spec file or declaration could not be validated."""


def is_writer(spec):
    return next(
        (line.strip().casefold() for line in spec.lstrip("\ufeff").splitlines() if line.strip()), ""
    ) == ROLE.casefold()


def read_spec(path):
    try:
        path = Path(path)
        if not path.is_file():
            raise OSError("not a readable regular file")
        return path.read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise SurfaceError(f"cannot read spec file {str(path)!r}: {exc}") from exc


def validate_entry(entry):
    parts = [part for part in re.split(r"[/\\]", entry) if part not in {"", "."}]
    if not entry:
        rule = "entry is empty"
    elif not parts and not entry.startswith("\\"):
        rule = "the repository root is not an edit surface"
    elif entry.startswith(("/", "\\")) or ntpath.splitdrive(entry)[0]:
        rule = "an absolute path or drive-qualified path is not repo-relative"
    elif entry.startswith("~") or parts[0].startswith("~"):
        rule = "a home-relative path is not repo-relative"
    elif ".." in parts:
        rule = "a parent segment ('..') is not permitted"
    elif glob.has_magic(parts[0]):
        rule = "a wildcard is not permitted in the first path segment"
    elif re.search(r"<[^<>]*>", entry):
        rule = "replace the unfilled template placeholder"
    elif any(char in entry for char in "`${},"):
        rule = "backticks, dollar signs, braces and commas are not permitted in a path entry"
    elif LIST_OR_QUOTE.match(entry):
        rule = "a list or quote marker is not permitted in a path entry"
    else:
        return
    raise SurfaceError(f"{entry!r}: {rule}")


def outside_fences(spec, unclosed):
    """Yield lines outside code fences; append the opening line number of a fence left open to unclosed."""
    fence = None
    for number, line in enumerate(spec.splitlines(), 1):
        match = FENCE.match(line)
        if fence:
            if match and match[1].startswith(fence) and not match[2].strip():
                fence = None
        elif match and (match[1][0] == "~" or "`" not in match[2]):
            fence, opened = match[1], number
        else:
            yield line
            continue
        # Keep a boundary so lines across a fence cannot form a setext heading.
        yield ""
    if fence:
        unclosed.append(opened)


def check(spec):
    """Return normalized entries from all exact surface sections, or raise SurfaceError."""
    unclosed = []
    lines = list(outside_fences(spec, unclosed))
    entries = []
    section_start = None
    for i, line in enumerate(lines):
        if line == HEADING or ATX_HEADING.match(line) or (
            line.strip() and i + 1 < len(lines) and SETEXT_UNDERLINE.fullmatch(lines[i + 1])
        ):
            if section_start == len(entries):
                raise SurfaceError(f"{HEADING} is empty; list at least one repo-relative path or narrow glob")
            section_start = len(entries) if line == HEADING else None
            continue
        if section_start is None or not line.strip():
            continue
        entry = re.sub(r"^[-*][ \t]+", "", line.lstrip()).strip()
        if entry.startswith("`") and entry.endswith("`"):
            entry = entry[1:-1].strip()
        validate_entry(entry)
        entries.append(entry)
    if section_start == len(entries):
        raise SurfaceError(f"{HEADING} is empty; list at least one repo-relative path or narrow glob")
    if not entries:
        message = f"missing {HEADING}; add one repo-relative path or narrow glob per line"
        if unclosed:
            message += (
                f"; the code fence opened on line {unclosed[0]} is still open at end of input, "
                "and a closing fence may be indented at most three spaces"
            )
        raise SurfaceError(message)
    return entries


def _compile_entry(entry):
    norm = entry.replace("\\", "/")
    parts = [part for part in norm.split("/") if part not in ("", ".")]
    return parts, glob.has_magic(norm)


def _match_entry(path_parts, entry_parts, has_magic):
    if not path_parts:
        return False
    if not has_magic:
        return len(path_parts) >= len(entry_parts) and path_parts[: len(entry_parts)] == entry_parts
    n = len(path_parts)
    reachable = [True] + [False] * n
    for pat in entry_parts:
        if pat == "**":
            for j in range(1, n + 1):
                if reachable[j - 1]:
                    reachable[j] = True
        else:
            nxt = [False] * (n + 1)
            for j in range(1, n + 1):
                if reachable[j - 1] and fnmatch.fnmatchcase(path_parts[j - 1], pat):
                    nxt[j] = True
            reachable = nxt
    return any(reachable[1:])


def _matches_surface(path, compiled_entries):
    path_parts = [part for part in path.split("/") if part]
    return any(_match_entry(path_parts, entry_parts, has_magic) for entry_parts, has_magic in compiled_entries)


def _git_env():
    env = dict(os.environ)
    for var in ("GIT_DIR", "GIT_WORK_TREE"):
        if env.get(var):
            env[var] = os.path.abspath(env[var])
    return env


def _run_git(args, *, cwd, env, input_bytes=None):
    # Lazy imports: launch hooks load this module under win32-patched tests where subprocess/shutil/tempfile fail.
    import subprocess

    return subprocess.run(["git", *args], cwd=cwd, env=env, input=input_bytes, capture_output=True)


def _git_top(env):
    found = _run_git(["rev-parse", "--show-toplevel"], cwd=None, env=env)
    if found.returncode:
        detail = os.fsdecode(found.stderr).strip()
        raise SurfaceError(detail or "not inside a Git work tree")
    top = os.fsdecode(found.stdout).rstrip("\r\n")
    if not top:
        raise SurfaceError("not inside a Git work tree")
    return top


def _git_raw(args, *, top, env, input_bytes=None):
    result = _run_git(args, cwd=top, env=env, input_bytes=input_bytes)
    if result.returncode:
        detail = os.fsdecode(result.stderr).strip()
        raise SurfaceError(detail or f"git {args[0]} failed")
    return result.stdout


def _resolve_optional_rev(rev, *, top, env):
    if not rev or rev.startswith("-"):
        return None
    result = _run_git(["rev-parse", "--verify", "--quiet", rev], cwd=top, env=env)
    if result.returncode:
        return None
    return os.fsdecode(result.stdout).strip()


def _resolve_commit(rev, *, top, env):
    resolved = _resolve_optional_rev(f"{rev}^{{commit}}" if rev and not rev.startswith("-") else "", top=top, env=env)
    if resolved is None:
        raise SurfaceError(f"not a commit: {rev!r}")
    return resolved


def _commit_env(top, env):
    if _run_git(["var", "GIT_COMMITTER_IDENT"], cwd=top, env=env).returncode == 0:
        return env
    return {
        **env,
        "GIT_AUTHOR_NAME": "odd-flow",
        "GIT_AUTHOR_EMAIL": "odd-flow@localhost.invalid",
        "GIT_COMMITTER_NAME": "odd-flow",
        "GIT_COMMITTER_EMAIL": "odd-flow@localhost.invalid",
    }


def _temp_dir():
    import tempfile

    return tempfile.TemporaryDirectory()


def _snapshot_tree(top, env, tmpdir, *, ignored):
    import shutil

    snap_index = os.path.join(tmpdir, "snap.index")
    idx_env = {**env, "GIT_INDEX_FILE": snap_index}
    idx_raw = _git_raw(["rev-parse", "--git-path", "index"], top=top, env=env)
    real_index = Path(top) / os.fsdecode(idx_raw).rstrip("\r\n")
    if real_index.is_file():
        shutil.copyfile(real_index, snap_index)
        written = _run_git(["write-tree"], cwd=top, env=idx_env)
        if written.returncode:
            detail = os.fsdecode(written.stderr).strip()
            raise SurfaceError(f"index has unmerged entries ({detail})" if detail else "index has unmerged entries")
        index_tree = os.fsdecode(written.stdout).strip()
    else:
        if _resolve_optional_rev("HEAD", top=top, env=env) is not None:
            _git_raw(["read-tree", "HEAD"], top=top, env=idx_env)
        index_tree = os.fsdecode(_git_raw(["write-tree"], top=top, env=idx_env)).strip()
    _git_raw(["add", "-A", "-f"] if ignored else ["add", "-A"], top=top, env=idx_env)
    return os.fsdecode(_git_raw(["write-tree"], top=top, env=idx_env)).strip(), index_tree


def _diff_names(rev_a, rev_b, *, top, env):
    return _git_raw(["diff-tree", "-r", "-z", "--no-renames", "--name-only", rev_a, rev_b], top=top, env=env).split(b"\0")[:-1]


def _commit_tree(tree, parents, message, *, top, env):
    args = ["commit-tree", tree]
    for parent in parents:
        args.extend(["-p", parent])
    args.extend(["-m", message])
    return os.fsdecode(_git_raw(args, top=top, env=_commit_env(top, env))).strip()


def _cmd_baseline(args):
    env = _git_env()
    top = _git_top(env)
    with _temp_dir() as tmpdir:
        snap_tree, index_tree = _snapshot_tree(top, env, tmpdir, ignored=args.ignored)
    head = _resolve_optional_rev("HEAD", top=top, env=env)
    parents = []
    if head is not None:
        index_commit = _commit_tree(index_tree, [head], "Writer baseline index", top=top, env=env)
        parents = [head, index_commit]
    print(_commit_tree(snap_tree, parents, "Writer baseline", top=top, env=env))
    return 0


def _checked_snapshot(args, *, print_paths):
    compiled = [_compile_entry(entry) for spec_file in args.spec_files for entry in check(read_spec(spec_file))]
    env = _git_env()
    top = _git_top(env)
    baseline = _resolve_commit(args.baseline, top=top, env=env)
    head = _resolve_optional_rev("HEAD", top=top, env=env)
    base_index = _resolve_optional_rev(f"{baseline}^2", top=top, env=env)
    if base_index is None and (head is not None or _resolve_optional_rev(f"{baseline}^1", top=top, env=env) is not None):
        raise SurfaceError(f"baseline {args.baseline!r} has no second parent; it was not made by `surface.py baseline`")
    with _temp_dir() as tmpdir:
        snap_tree, index_tree = _snapshot_tree(top, env, tmpdir, ignored=args.ignored)
        changed_bytes = _diff_names(baseline, snap_tree, top=top, env=env)
        if base_index is not None:
            changed_bytes = sorted(set(changed_bytes) | set(_diff_names(base_index, index_tree, top=top, env=env)))
    changed_paths = [os.fsdecode(path) for path in changed_bytes]
    if print_paths and changed_paths:
        print("\n".join(changed_paths))
    offending = [path for path in changed_paths if not _matches_surface(path, compiled)]
    if offending:
        sys.stderr.write("odd-flow: outside the allowed edit surfaces:\n" + "\n".join(offending) + "\n")
        return None
    return env, top, baseline, snap_tree, changed_bytes


def _cmd_changed(args):
    return 1 if _checked_snapshot(args, print_paths=True) is None else 0


def _cmd_pin(args):
    checked = _checked_snapshot(args, print_paths=False)
    if checked is None:
        return 1
    env, top, baseline, snap_tree, changed_bytes = checked
    if args.base is not None:
        base = _resolve_commit(args.base, top=top, env=env)
    else:
        parent = _resolve_optional_rev(f"{baseline}^", top=top, env=env)
        base = parent if parent is not None else baseline
    if base != baseline and changed_bytes:
        preexisting = set(_diff_names(base, baseline, top=top, env=env))
        for path in changed_bytes:
            if path in preexisting:
                print(
                    f"odd-flow: warning: {os.fsdecode(path)} already differed between base and baseline; "
                    "candidate includes pre-writer changes",
                    file=sys.stderr,
                )
    with _temp_dir() as tmpdir:
        pin_index = os.path.join(tmpdir, "pin.index")
        pin_env = {**env, "GIT_INDEX_FILE": pin_index}
        _git_raw(["read-tree", base], top=top, env=pin_env)
        if changed_bytes:
            ls_raw = _git_raw(["ls-tree", "-r", "-z", snap_tree], top=top, env=env)
            snap_entries = {}
            for record in ls_raw.split(b"\0")[:-1]:
                meta, path = record.split(b"\t", 1)
                mode, _obj_type, oid = meta.split(b" ")
                snap_entries[path] = (mode, oid)
            null_oid = b"0" * len(base)
            removals, updates = [], []
            for path in changed_bytes:
                if path in snap_entries:
                    mode, oid = snap_entries[path]
                    updates.append(b"%s %s\t%s\0" % (mode, oid, path))
                else:
                    removals.append(b"0 %s\t%s\0" % (null_oid, path))
            _git_raw(
                ["update-index", "-z", "--index-info"],
                top=top,
                env=pin_env,
                input_bytes=b"".join(removals + updates),
            )
        cand_tree = os.fsdecode(_git_raw(["write-tree"], top=top, env=pin_env)).strip()
    message = args.message if args.message is not None else "Writer candidate"
    print(_commit_tree(cand_tree, [base], message, top=top, env=env))
    return 0


def main():
    import runpy

    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    check_parser = subparsers.add_parser("check")
    check_parser.add_argument("spec_file")

    baseline_parser = subparsers.add_parser("baseline")
    baseline_parser.add_argument("--ignored", action="store_true")

    changed_parser = subparsers.add_parser("changed")
    changed_parser.add_argument("baseline")
    changed_parser.add_argument("spec_files", nargs="+")
    changed_parser.add_argument("--ignored", action="store_true")

    pin_parser = subparsers.add_parser("pin")
    pin_parser.add_argument("baseline")
    pin_parser.add_argument("spec_files", nargs="+")
    pin_parser.add_argument("--base")
    pin_parser.add_argument("--ignored", action="store_true")
    pin_parser.add_argument("-m", "--message")

    args = parser.parse_args()
    try:
        if args.command == "check":
            print("\n".join(check(read_spec(args.spec_file))))
            return 0
        if args.command == "baseline":
            return _cmd_baseline(args)
        if args.command == "changed":
            return _cmd_changed(args)
        return _cmd_pin(args)
    except SurfaceError as exc:
        parser.exit(2, f"odd-flow: {exc}\n")


if __name__ == "__main__":
    raise SystemExit(main())
