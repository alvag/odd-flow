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


def _run_git(args, *, cwd, env, input_bytes=None, git_prefix=()):
    # Lazy imports: launch hooks load this module under win32-patched tests where subprocess/shutil/tempfile fail.
    import subprocess

    return subprocess.run(["git", *git_prefix, *args], cwd=cwd, env=env, input=input_bytes, capture_output=True)


def _git_top(env):
    found = _run_git(["rev-parse", "--show-toplevel"], cwd=None, env=env)
    if found.returncode:
        detail = os.fsdecode(found.stderr).strip()
        raise SurfaceError(detail or "not inside a Git work tree")
    top = os.fsdecode(found.stdout).rstrip("\r\n")
    if not top:
        raise SurfaceError("not inside a Git work tree")
    return top


def _git_raw(args, *, top, env, input_bytes=None, git_prefix=()):
    result = _run_git(args, cwd=top, env=env, input_bytes=input_bytes, git_prefix=git_prefix)
    if result.returncode:
        detail = os.fsdecode(result.stderr).strip()
        raise SurfaceError(detail or f"git {args[0]} failed")
    return result.stdout


def _resolve_optional_rev(rev, *, top, env, git_prefix=()):
    if not rev or rev.startswith("-"):
        return None
    result = _run_git(["rev-parse", "--verify", "--quiet", rev], cwd=top, env=env, git_prefix=git_prefix)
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


def _git_objects_dir(top, env, *, git_prefix=()):
    raw = _git_raw(["rev-parse", "--git-path", "objects"], top=top, env=env, git_prefix=git_prefix)
    return os.path.abspath(str(Path(top) / os.fsdecode(raw).rstrip("\r\n")))


def _quote_alt_entry(path):
    if os.pathsep not in path and not path.startswith('"'):
        return path
    escaped = (
        path.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def _temp_object_env(top, env, obj_dir, *, git_prefix=()):
    os.makedirs(obj_dir, exist_ok=True)
    real_obj = _quote_alt_entry(_git_objects_dir(top, env, git_prefix=git_prefix))
    existing_alts = env.get("GIT_ALTERNATE_OBJECT_DIRECTORIES", "")
    alts = os.pathsep.join([real_obj, existing_alts]) if existing_alts else real_obj
    return {
        **env,
        "GIT_OBJECT_DIRECTORY": obj_dir,
        "GIT_ALTERNATE_OBJECT_DIRECTORIES": alts,
    }


def _ls_tree_entries(tree_oid, *, top, env, recursive_trees=False, git_prefix=()):
    args = ["ls-tree", "-r", "-z"]
    if recursive_trees:
        args.append("-t")
    args.append(tree_oid)
    raw = _git_raw(args, top=top, env=env, git_prefix=git_prefix)
    entries = []
    for record in raw.split(b"\0")[:-1]:
        meta, path = record.split(b"\t", 1)
        mode, obj_type, oid = meta.split(b" ")
        entries.append((mode, obj_type, oid, path))
    return entries


def _missing_objects(oids, *, top, env):
    if not oids:
        return []
    ordered = list(dict.fromkeys(oids))
    raw = _git_raw(
        ["cat-file", "--batch-check"],
        top=top,
        env=env,
        input_bytes="".join(f"{oid}\n" for oid in ordered).encode("ascii"),
    )
    return [line.split(" ", 1)[0] for line in os.fsdecode(raw).splitlines() if line.endswith(" missing")]


def _copy_objects(obj_type, oids, *, top, src_env, dst_env):
    for oid in _missing_objects(oids, top=top, env=dst_env):
        raw = _git_raw(["cat-file", obj_type, oid], top=top, env=src_env)
        written = os.fsdecode(
            _git_raw(["hash-object", "-t", obj_type, "-w", "--stdin"], top=top, env=dst_env, input_bytes=raw)
        ).strip()
        if written != oid:
            raise SurfaceError(f"copied {obj_type} object mismatch: expected {oid}, got {written}")


def _copy_tree_objects(tree_oids, *, top, src_env, dst_env):
    all_trees = list(dict.fromkeys(tree_oids))
    for tree_oid in list(all_trees):
        for _mode, obj_type, oid, _path in _ls_tree_entries(tree_oid, top=top, env=src_env, recursive_trees=True):
            if obj_type == b"tree":
                all_trees.append(os.fsdecode(oid))
    _copy_objects("tree", all_trees, top=top, src_env=src_env, dst_env=dst_env)


def _snapshot_tree(top, real_env, obj_env, tmpdir, *, ignored, git_prefix=()):
    import shutil

    snap_index = os.path.join(tmpdir, "snap.index")
    idx_env = {**obj_env, "GIT_INDEX_FILE": snap_index}
    idx_raw = _git_raw(["rev-parse", "--git-path", "index"], top=top, env=real_env, git_prefix=git_prefix)
    real_index = Path(top) / os.fsdecode(idx_raw).rstrip("\r\n")
    if real_index.is_file():
        shutil.copy2(real_index, snap_index)
        written = _run_git(["write-tree"], cwd=top, env=idx_env, git_prefix=git_prefix)
        if written.returncode:
            detail = os.fsdecode(written.stderr).strip()
            raise SurfaceError(f"index has unmerged entries ({detail})" if detail else "index has unmerged entries")
        index_tree = os.fsdecode(written.stdout).strip()
    else:
        if _resolve_optional_rev("HEAD", top=top, env=real_env, git_prefix=git_prefix) is not None:
            _git_raw(["read-tree", "HEAD"], top=top, env=idx_env, git_prefix=git_prefix)
        index_tree = os.fsdecode(_git_raw(["write-tree"], top=top, env=idx_env, git_prefix=git_prefix)).strip()
    _git_raw(["add", "-A", "-f"] if ignored else ["add", "-A"], top=top, env=idx_env, git_prefix=git_prefix)
    return os.fsdecode(_git_raw(["write-tree"], top=top, env=idx_env, git_prefix=git_prefix)).strip(), index_tree


SUBMODULE_GIT_PREFIX = ("-c", "core.fsmonitor=false")


def _has_symlink_component(top, rel_bytes):
    cur = Path(top)
    for part in os.fsdecode(rel_bytes).split("/"):
        if not part or part == ".":
            continue
        cur = cur / part
        if cur.is_symlink():
            return True
    return False


def _submodule_env(base_env):
    stripped = {
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_COMMON_DIR",
    }
    return {key: value for key, value in base_env.items() if key not in stripped}


def _tree_state_diff(base_rev, target_tree, *, top, env, git_prefix=()):
    if base_rev is None:
        return {
            path.hex(): [os.fsdecode(mode), os.fsdecode(oid)]
            for mode, _obj_type, oid, path in _ls_tree_entries(target_tree, top=top, env=env, git_prefix=git_prefix)
        }
    raw = _git_raw(["diff-tree", "-r", "-z", "--no-renames", "--raw", base_rev, target_tree], top=top, env=env, git_prefix=git_prefix)
    fields = raw.split(b"\0")[:-1]
    diff = {}
    for i in range(0, len(fields), 2):
        meta_parts = os.fsdecode(fields[i]).split(" ")
        diff[fields[i + 1].hex()] = [meta_parts[1], meta_parts[3]]
    return diff


def _collect_submodule_states(
    top,
    base_env,
    snap_tree,
    index_tree,
    obj_env,
    tmpdir,
    *,
    ignored,
    prefix=b"",
    allowed_gitlinks=None,
    base_git_dirs=None,
):
    cur_git_prefix = SUBMODULE_GIT_PREFIX if prefix else ()
    gitlinks = sorted(
        {
            path
            for tree in (snap_tree, index_tree)
            for mode, obj_type, _oid, path in _ls_tree_entries(tree, top=top, env=obj_env, git_prefix=cur_git_prefix)
            if mode == b"160000" and obj_type == b"commit"
        }
    )
    states = {}
    active = set()
    redirected = set()
    sub_env = _submodule_env(base_env)
    for idx, sub_rel in enumerate(gitlinks):
        full_sub = prefix + sub_rel
        active.add(full_sub)
        if allowed_gitlinks is not None and full_sub not in allowed_gitlinks:
            continue
        if _has_symlink_component(top, sub_rel):
            continue
        sub_dir = os.path.join(top, os.fsdecode(sub_rel))
        if not os.path.isdir(sub_dir) or not os.path.exists(os.path.join(sub_dir, ".git")):
            continue
        found = _run_git(["rev-parse", "--show-toplevel"], cwd=sub_dir, env=sub_env, git_prefix=SUBMODULE_GIT_PREFIX)
        if found.returncode:
            continue
        sub_top = os.fsdecode(found.stdout).rstrip("\r\n")
        if not sub_top or not os.path.samefile(sub_top, sub_dir):
            continue
        git_dir_res = _run_git(["rev-parse", "--absolute-git-dir"], cwd=sub_top, env=sub_env, git_prefix=SUBMODULE_GIT_PREFIX)
        if git_dir_res.returncode:
            if base_git_dirs is not None:
                redirected.add(full_sub)
            continue
        cur_git_dir = os.fsdecode(git_dir_res.stdout).rstrip("\r\n")
        if base_git_dirs is not None and cur_git_dir != base_git_dirs.get(full_sub.hex()):
            redirected.add(full_sub)
            continue
        sub_tmp = os.path.join(tmpdir, f"sub_{idx}")
        os.makedirs(sub_tmp, exist_ok=True)
        sub_obj_env = _temp_object_env(sub_top, sub_env, os.path.join(sub_tmp, "objects"), git_prefix=SUBMODULE_GIT_PREFIX)
        sub_snap_tree, sub_index_tree = _snapshot_tree(
            sub_top, sub_env, sub_obj_env, sub_tmp, ignored=ignored, git_prefix=SUBMODULE_GIT_PREFIX
        )
        sub_head = _resolve_optional_rev("HEAD", top=sub_top, env=sub_env, git_prefix=SUBMODULE_GIT_PREFIX)
        snap_diff = _tree_state_diff(sub_head, sub_snap_tree, top=sub_top, env=sub_obj_env, git_prefix=SUBMODULE_GIT_PREFIX)
        index_diff = _tree_state_diff(sub_head, sub_index_tree, top=sub_top, env=sub_obj_env, git_prefix=SUBMODULE_GIT_PREFIX)
        entry = {"git_dir": cur_git_dir}
        if snap_diff:
            entry["snap"] = snap_diff
        if index_diff:
            entry["index"] = index_diff
        states[full_sub.hex()] = entry
        nested_states, nested_active, nested_redirected = _collect_submodule_states(
            sub_top,
            sub_env,
            sub_snap_tree,
            sub_index_tree,
            sub_obj_env,
            sub_tmp,
            ignored=ignored,
            prefix=full_sub + b"/",
            allowed_gitlinks=allowed_gitlinks,
            base_git_dirs=base_git_dirs,
        )
        states.update(nested_states)
        active.update(nested_active)
        redirected.update(nested_redirected)
    return states, active, redirected


IGNORED_TRAILER = "Surface-Ignored:"
SUBMODULES_TRAILER = "Surface-Submodules:"


def _read_baseline_metadata(baseline, raw_arg, *, top, env):
    import json

    raw_commit = _git_raw(["cat-file", "commit", baseline], top=top, env=env)
    _, sep, msg_bytes = raw_commit.partition(b"\n\n")
    if not sep:
        raise SurfaceError(f"baseline {raw_arg!r} has invalid commit metadata; it was not made by `surface.py baseline`")
    ignored = None
    sub_states = {}
    for line in msg_bytes.decode("utf-8", "surrogateescape").splitlines():
        if line.startswith(IGNORED_TRAILER):
            value = line[len(IGNORED_TRAILER) :].strip()
            if value == "true":
                ignored = True
            elif value == "false":
                ignored = False
        elif line.startswith(SUBMODULES_TRAILER):
            raw_json = line[len(SUBMODULES_TRAILER) :].strip()
            try:
                sub_states = json.loads(raw_json)
            except ValueError as exc:
                raise SurfaceError(f"baseline {raw_arg!r} has invalid submodule metadata: {exc}") from exc
    if ignored is None:
        raise SurfaceError(
            f"baseline {raw_arg!r} is missing {IGNORED_TRAILER} metadata; it was not made by `surface.py baseline`"
        )
    return ignored, sub_states


def _diff_names(rev_a, rev_b, *, top, env):
    return _git_raw(["diff-tree", "-r", "-z", "--no-renames", "--name-only", rev_a, rev_b], top=top, env=env).split(b"\0")[:-1]


def _commit_tree(tree, parents, message, *, top, env):
    args = ["commit-tree", tree]
    for parent in parents:
        args.extend(["-p", parent])
    args.extend(["-m", message])
    return os.fsdecode(_git_raw(args, top=top, env=_commit_env(top, env))).strip()


def _cmd_baseline(args):
    import json

    env = _git_env()
    top = _git_top(env)
    head = _resolve_optional_rev("HEAD", top=top, env=env)
    with _temp_dir() as tmpdir:
        # Keep baseline blobs in the store when HEAD is unborn (e.g. shadow repos) so git diff works.
        obj_env = _temp_object_env(top, env, os.path.join(tmpdir, "objects")) if head is not None else env
        snap_tree, index_tree = _snapshot_tree(top, env, obj_env, tmpdir, ignored=args.ignored)
        sub_states, _, _ = _collect_submodule_states(top, env, snap_tree, index_tree, obj_env, tmpdir, ignored=args.ignored)
        if head is not None:
            _copy_tree_objects([snap_tree, index_tree], top=top, src_env=obj_env, dst_env=env)
    parents = []
    if head is not None:
        index_commit = _commit_tree(index_tree, [head], "Writer baseline index", top=top, env=env)
        parents = [head, index_commit]
    lines = ["Writer baseline", "", f"{IGNORED_TRAILER} {'true' if args.ignored else 'false'}"]
    if sub_states:
        lines.append(f"{SUBMODULES_TRAILER} {json.dumps(sub_states, separators=(',', ':'), sort_keys=True)}")
    print(_commit_tree(snap_tree, parents, "\n".join(lines), top=top, env=env))
    return 0


def _checked_snapshot(args, *, tmpdir, print_paths):
    compiled = [_compile_entry(entry) for spec_file in args.spec_files for entry in check(read_spec(spec_file))]
    env = _git_env()
    top = _git_top(env)
    baseline = _resolve_commit(args.baseline, top=top, env=env)
    base_index = _resolve_optional_rev(f"{baseline}^2", top=top, env=env)
    if base_index is None and _resolve_optional_rev(f"{baseline}^1", top=top, env=env) is not None:
        raise SurfaceError(f"baseline {args.baseline!r} has no second parent; it was not made by `surface.py baseline`")
    base_ignored, base_sub_states = _read_baseline_metadata(baseline, args.baseline, top=top, env=env)
    if base_ignored != args.ignored:
        expected_flag = "--ignored" if base_ignored else "without --ignored"
        actual_flag = "--ignored" if args.ignored else "without --ignored"
        raise SurfaceError(
            f"baseline {args.baseline!r} was created {expected_flag}, cannot check {actual_flag}; "
            f"re-run {expected_flag}"
        )
    obj_env = _temp_object_env(top, env, os.path.join(tmpdir, "objects"))
    snap_tree, index_tree = _snapshot_tree(top, env, obj_env, tmpdir, ignored=args.ignored)
    changed_bytes = _diff_names(baseline, snap_tree, top=top, env=obj_env)
    if base_index is not None:
        changed_bytes = sorted(set(changed_bytes) | set(_diff_names(base_index, index_tree, top=top, env=obj_env)))
    baseline_gitlinks = {
        path
        for tree in (baseline, base_index)
        if tree is not None
        for mode, obj_type, _oid, path in _ls_tree_entries(tree, top=top, env=env)
        if mode == b"160000" and obj_type == b"commit"
    } | {bytes.fromhex(k) for k in base_sub_states}
    base_git_dirs = {k: v.get("git_dir") for k, v in base_sub_states.items() if isinstance(v, dict)}
    cur_sub_states, active_gitlinks, redirected_submodules = _collect_submodule_states(
        top,
        env,
        snap_tree,
        index_tree,
        obj_env,
        tmpdir,
        ignored=args.ignored,
        allowed_gitlinks=baseline_gitlinks,
        base_git_dirs=base_git_dirs,
    )
    if redirected_submodules:
        changed_bytes = sorted(set(changed_bytes) | redirected_submodules)
    sub_changed = set()
    for sub_hex in set(base_sub_states) | set(cur_sub_states):
        sub_bytes = bytes.fromhex(sub_hex)
        if sub_bytes in redirected_submodules or _has_symlink_component(top, sub_bytes):
            continue
        if sub_hex not in cur_sub_states and sub_bytes not in active_gitlinks:
            continue
        base_entry = base_sub_states.get(sub_hex, {})
        cur_entry = cur_sub_states.get(sub_hex, {})
        for kind in ("snap", "index"):
            base_map = base_entry.get(kind, {})
            cur_map = cur_entry.get(kind, {})
            for inner_hex in set(base_map) | set(cur_map):
                if base_map.get(inner_hex) != cur_map.get(inner_hex):
                    sub_changed.add(sub_bytes + b"/" + bytes.fromhex(inner_hex))
    sub_changed_bytes = sorted(sub_changed)
    all_changed_bytes = sorted(set(changed_bytes) | set(sub_changed_bytes))
    changed_paths = [os.fsdecode(path) for path in all_changed_bytes]
    if print_paths and changed_paths:
        print("\n".join(changed_paths))
    offending = [path for path in changed_paths if not _matches_surface(path, compiled)]
    if offending:
        sys.stderr.write("odd-flow: outside the allowed edit surfaces:\n" + "\n".join(offending) + "\n")
        return None
    return env, obj_env, top, baseline, snap_tree, changed_bytes, sub_changed_bytes


def _cmd_changed(args):
    with _temp_dir() as tmpdir:
        return 1 if _checked_snapshot(args, tmpdir=tmpdir, print_paths=True) is None else 0


def _cmd_pin(args):
    with _temp_dir() as tmpdir:
        checked = _checked_snapshot(args, tmpdir=tmpdir, print_paths=False)
        if checked is None:
            return 1
        env, obj_env, top, baseline, snap_tree, changed_bytes, sub_changed_bytes = checked
        if sub_changed_bytes:
            listed = ", ".join(os.fsdecode(path) for path in sub_changed_bytes)
            raise SurfaceError(f"cannot pin edits inside a submodule: {listed}")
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
        pin_index = os.path.join(tmpdir, "pin.index")
        pin_env = {**env, "GIT_INDEX_FILE": pin_index}
        _git_raw(["read-tree", base], top=top, env=pin_env)
        if changed_bytes:
            snap_entries = {
                path: (mode, obj_type, oid)
                for mode, obj_type, oid, path in _ls_tree_entries(snap_tree, top=top, env=obj_env)
            }
            changed_blobs = [
                os.fsdecode(snap_entries[path][2])
                for path in changed_bytes
                if path in snap_entries and snap_entries[path][1] == b"blob"
            ]
            _copy_objects("blob", changed_blobs, top=top, src_env=obj_env, dst_env=env)
            null_oid = b"0" * len(base)
            removals, updates = [], []
            for path in changed_bytes:
                if path in snap_entries:
                    mode, _obj_type, oid = snap_entries[path]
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
