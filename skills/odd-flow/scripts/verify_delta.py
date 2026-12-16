#!/usr/bin/env python3
"""Name the commits and paths on HEAD that no verified candidate commit covers."""

import argparse
import functools
import os
from pathlib import Path
import runpy
import subprocess


def main():
    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidate", nargs="+", help="verified commits, in the order they were verified")
    # Usage errors and runtime errors share one shape.
    parser.error = lambda message: parser.exit(2, f"odd-flow: {message}\n")
    args = parser.parse_args()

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

    for candidate in args.candidate:
        if not resolve(f"{candidate}^{{commit}}"):
            parser.error(f"not a commit: {candidate!r}")
        if not resolve(f"{candidate}^") and resolve("HEAD^"):
            parser.error(
                f"candidate {candidate!r} has no parent; it must be pinned on its base with git commit-tree <tree> -p <base>"
            )

    @functools.cache
    def tree(revision):
        entries = raw("ls-tree", "-r", "-z", revision).split(b"\0")[:-1]
        return {path: entry for entry, path in (line.split(b"\t", 1) for line in entries)}

    owners = {}
    for candidate in args.candidate:
        if resolve(f"{candidate}^"):
            changed = raw("diff", "--name-only", "--no-renames", "-z", f"{candidate}^", candidate)
            covered = changed.split(b"\0")[:-1]
        else:
            covered = tree(candidate)
        owners.update(dict.fromkeys(covered, candidate))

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
