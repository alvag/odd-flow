#!/usr/bin/env python3
"""Name the commits and paths on HEAD (or the working copy) that no verified candidate commit covers."""

import argparse
import functools
import os
from pathlib import Path
import runpy
import subprocess


def _validate_candidates(candidates, resolve, parser):
    for candidate in candidates:
        if not resolve(f"{candidate}^{{commit}}"):
            parser.error(f"not a commit: {candidate!r}")
        if not resolve(f"{candidate}^") and resolve("HEAD^"):
            parser.error(
                f"candidate {candidate!r} has no parent; it must be pinned on its base with git commit-tree <tree> -p <base>"
            )


def _collect_owners(candidates, resolve, raw, tree):
    owners = {}
    for candidate in candidates:
        if resolve(f"{candidate}^"):
            changed = raw("diff", "--name-only", "--no-renames", "-z", f"{candidate}^", candidate)
            covered = changed.split(b"\0")[:-1]
        else:
            covered = tree(candidate)
        owners.update(dict.fromkeys(covered, candidate))
    return owners


def _run_working_copy(parser, args):
    surface = runpy.run_path(str(Path(__file__).with_name("surface.py")))
    SurfaceError = surface["SurfaceError"]
    env = surface["_git_env"]()
    if args.git_dir is not None:
        for var in ("GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"):
            env.pop(var, None)
        env["GIT_DIR"] = os.path.abspath(args.git_dir)
        env["GIT_WORK_TREE"] = os.path.abspath(args.work_tree)
    env["GIT_OPTIONAL_LOCKS"] = "0"

    try:
        with surface["_temp_dir"]() as tmpdir:
            hooks_dir = os.path.join(tmpdir, "hooks")
            os.makedirs(hooks_dir, exist_ok=True)
            git_prefix = (
                "-c",
                "core.fsmonitor=false",
                "-c",
                "core.splitIndex=false",
                "-c",
                f"core.hooksPath={hooks_dir}",
            )

            def git(*command, cwd=None, git_env=env):
                return subprocess.run(["git", *git_prefix, *command], cwd=cwd, env=git_env, capture_output=True)

            found = git("rev-parse", "--show-toplevel")
            if found.returncode:
                detail = found.stderr.decode("utf-8", "replace").strip()
                parser.error(detail or "not inside a Git work tree")
            top = found.stdout.decode("utf-8", "replace").removesuffix("\n")
            if os.name == "nt":
                top = top.removesuffix("\r")
            if not top or not os.path.isdir(top):
                parser.error(f"work tree is not a directory: {top!r}" if top else "not inside a Git work tree")

            ls_res = git("ls-files", "-v", "-z", cwd=top)
            if ls_res.returncode:
                parser.error(ls_res.stderr.decode("utf-8", "replace").strip() or "git ls-files failed")
            ls_entries = ls_res.stdout.split(b"\0")[:-1]
            tags = {entry[:1] for entry in ls_entries if entry[1:2] == b" "}
            hidden_flags = [
                name
                for present, name in (
                    (any(b"a" <= tag <= b"z" for tag in tags), "assume-unchanged"),
                    (bool(tags & {b"S", b"s"}), "skip-worktree"),
                )
                if present
            ]
            if hidden_flags:
                parser.error(f"index contains {' and '.join(hidden_flags)} entries that hide live edits")

            obj_env = surface["_temp_object_env"](top, env, os.path.join(tmpdir, "objects"), git_prefix=git_prefix)
            snap_tree_oid, index_tree_oid = surface["_snapshot_tree"](
                top, env, obj_env, tmpdir, ignored=args.ignored, git_prefix=git_prefix
            )

            def raw(*command):
                result = git(*command, cwd=top, git_env=obj_env)
                if result.returncode:
                    parser.error(result.stderr.decode("utf-8", "replace").strip() or f"git {command[0]} failed")
                return result.stdout

            def resolve(revision):
                return git("rev-parse", "--verify", "--quiet", revision, cwd=top, git_env=obj_env).returncode == 0

            @functools.cache
            def tree(revision):
                entries = raw("ls-tree", "-r", "-z", revision).split(b"\0")[:-1]
                return {path: entry for entry, path in (line.split(b"\t", 1) for line in entries)}

            _validate_candidates(args.candidate, resolve, parser)
            owners = _collect_owners(args.candidate, resolve, raw, tree)

            head_resolves = resolve("HEAD")
            owner_commits = dict.fromkeys(
                owner for path, owner in owners.items() if not path.startswith(b"odd/tasks/")
            )
            # When HEAD is unborn (shadow repos), non-owned checks read candidate parents even if owners is empty.
            trailer_commits = owner_commits or (dict.fromkeys(args.candidate) if not head_resolves else {})
            for cand in trailer_commits:
                if not resolve(f"{cand}^"):
                    continue
                parent = raw("rev-parse", "--verify", f"{cand}^").decode("utf-8", "replace").strip()
                try:
                    base_ignored, _ = surface["_read_baseline_metadata"](parent, parent, top=top, env=obj_env)
                except SurfaceError as exc:
                    if f"is missing {surface['IGNORED_TRAILER']} metadata" not in str(exc):
                        raise
                    continue
                if base_ignored != args.ignored:
                    expected_flag = "--ignored" if base_ignored else "without --ignored"
                    actual_flag = "--ignored" if args.ignored else "without --ignored"
                    parser.error(
                        f"baseline {parent!r} was created {expected_flag}, cannot verify {actual_flag}; "
                        f"re-run {expected_flag}"
                    )

            head_tree = tree("HEAD") if head_resolves else {}
            index_tree = tree(index_tree_oid)
            snap_tree = tree(snap_tree_oid)
            if head_resolves:
                ref_trees = [head_tree]
            else:
                parent_revs = [
                    raw("rev-parse", "--verify", f"{cand}^").decode("utf-8", "replace").strip()
                    for cand in args.candidate
                    if resolve(f"{cand}^")
                ]
                ref_trees = [tree(rev) for rev in dict.fromkeys(parent_revs)] if parent_revs else [head_tree]

            staged_differs = []
            working_differs = []
            for path, owner in owners.items():
                if path.startswith(b"odd/tasks/"):
                    continue
                owner_entry = tree(owner).get(path)
                h_entry = head_tree.get(path)
                idx_entry = index_tree.get(path)
                snap_entry = snap_tree.get(path)
                if idx_entry != owner_entry and idx_entry != h_entry:
                    staged_differs.append(path)
                if snap_entry != owner_entry:
                    working_differs.append(path)

            untracked = []
            uncovered = []
            non_owned = set(head_tree) | set(index_tree) | set(snap_tree)
            for ref_tree in ref_trees:
                non_owned.update(ref_tree)
            for path in non_owned:
                if path in owners or path.startswith(b"odd/tasks/"):
                    continue
                snap_entry = snap_tree.get(path)
                idx_entry = index_tree.get(path)
                h_entry = head_tree.get(path)
                if snap_entry is not None and idx_entry is None and any(path not in ref_tree for ref_tree in ref_trees):
                    untracked.append(path)
                elif idx_entry != h_entry or any(snap_entry != ref_tree.get(path) for ref_tree in ref_trees):
                    uncovered.append(path)

            sections = (
                ("staged differs from candidate:", staged_differs),
                ("working file differs from candidate:", working_differs),
                ("untracked paths:", untracked),
                ("changed paths no candidate covers:", uncovered),
            )
            printed = False
            for header, items in sections:
                if items:
                    printed = True
                    print(header, *(path.decode("utf-8", "replace") for path in sorted(items)), sep="\n  ")
            if printed:
                return 1
            print("verified: working copy matches the verified candidates outside odd/tasks/")
            return 0
    except SurfaceError as exc:
        parser.error(str(exc))


def main():
    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument(
        "--working-copy",
        action="store_true",
        help=(
            "compare the live working copy and index against verified candidates without modifying Git state; "
            "complements (does not replace) the HEAD report; edits inside submodules are out of scope, "
            "and clean filters such as Git LFS may still run"
        ),
    )
    parser.add_argument("--ignored", action="store_true", help="include ignored files (requires --working-copy)")
    parser.add_argument(
        "--git-dir",
        help="Git directory for shadow or external repos (requires --working-copy and --work-tree)",
    )
    parser.add_argument(
        "--work-tree",
        help="work tree directory for shadow or external repos (requires --working-copy and --git-dir)",
    )
    parser.add_argument("candidate", nargs="+", help="verified commits, in the order they were verified")
    # Usage errors and runtime errors share one shape.
    parser.error = lambda message: parser.exit(2, f"odd-flow: {message}\n")
    args = parser.parse_args()

    if (args.git_dir is None) != (args.work_tree is None):
        parser.error("--git-dir and --work-tree must be used together")
    if args.git_dir == "" or args.work_tree == "":
        parser.error("--git-dir and --work-tree must not be empty")
    if not args.working_copy:
        if args.ignored:
            parser.error("--ignored requires --working-copy")
        if args.git_dir is not None:
            parser.error("--git-dir and --work-tree require --working-copy")
    else:
        return _run_working_copy(parser, args)

    def git(*command, cwd=None):
        # Raw bytes avoid text-mode CR normalization and keep non-UTF-8 paths distinct.
        return subprocess.run(["git", *command], cwd=cwd, capture_output=True)

    # Diff paths are relative to the top level, so every later command runs there.
    found = git("rev-parse", "--show-toplevel")
    if found.returncode:
        parser.error("not inside a Git work tree")
    top = found.stdout.decode("utf-8", "replace").rstrip("\r\n")

    def raw(*command):
        result = git(*command, cwd=top)
        if result.returncode:
            parser.error(result.stderr.decode("utf-8", "replace").strip())
        return result.stdout

    def output(*command):
        return raw(*command).decode("utf-8", "replace")

    def resolve(revision):
        return git("rev-parse", "--verify", "--quiet", revision, cwd=top).returncode == 0

    _validate_candidates(args.candidate, resolve, parser)

    @functools.cache
    def tree(revision):
        entries = raw("ls-tree", "-r", "-z", revision).split(b"\0")[:-1]
        return {path: entry for entry, path in (line.split(b"\t", 1) for line in entries)}

    owners = _collect_owners(args.candidate, resolve, raw, tree)

    # Verification order need not follow base order, so the range starts below every base.
    parents = [f"{candidate}^" for candidate in args.candidate]
    since = "HEAD"
    if all(map(resolve, parents)):
        base = git("merge-base", "--octopus", *parents, cwd=top)
        if base.returncode:
            parser.error(base.stderr.decode("utf-8", "replace").strip() or "candidates share no common ancestor")
        since = base.stdout.decode("utf-8", "replace").strip() + "..HEAD"
    commits = []
    # One call per commit: no in-band delimiter is safe, since paths and subjects can hold any byte but NUL.
    for commit in output("rev-list", since).split():
        # -c names a merge's paths only when it differs from every parent.
        names = raw(
            "diff-tree", "--root", "-r", "-c", "--name-only", "--no-renames", "--no-commit-id", "-z", commit
        )
        commits.append((commit, set(names.split(b"\0")[:-1])))

    paths, unverified = [], set()
    # Covered paths count even when untouched: a candidate that never landed is not on HEAD.
    for path in sorted(set(owners).union(*(touched for _, touched in commits))):
        if path.startswith(b"odd/tasks/"):
            continue
        owner = owners.get(path)
        if owner and tree("HEAD").get(path) == tree(owner).get(path):
            continue
        paths.append(path)
        landing = owner and next(
            (commit for commit, _ in commits if tree(commit).get(path) == tree(owner).get(path)), None
        )
        after = set(output("rev-list", f"{landing}..HEAD").split()) if landing else None
        path_arg = path.decode("utf-8", "replace") if os.name == "nt" else path
        # --simplify-merges keeps merges that discard one parent's version while dropping clean merges.
        discarding = set(
            output(
                "--literal-pathspecs", "rev-list", "--full-history", "--simplify-merges", since, "--", path_arg
            ).split()
        )
        unverified.update(
            commit
            for commit, touched in commits
            if (path in touched or commit in discarding) and (after is None or commit in after)
        )

    if not paths:
        print("verified: no unverified paths outside odd/tasks/")
        return 0
    lines = [
        output("log", "-1", "--format=%h %s", commit).removesuffix("\n")
        for commit, _ in commits
        if commit in unverified
    ]
    print("unverified commits:", *lines, sep="\n  ")
    print("unverified paths:", *(path.decode("utf-8", "replace") for path in paths), sep="\n  ")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
