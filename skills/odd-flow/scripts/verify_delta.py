#!/usr/bin/env python3
"""Name the commits and paths on HEAD that no verified candidate commit covers."""

import argparse
import functools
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
        result = subprocess.run(["git", *command], cwd=cwd, capture_output=True)
        # Text mode would turn a carriage return inside a path or subject into a newline.
        result.stdout = result.stdout.decode("utf-8", "replace")
        result.stderr = result.stderr.decode("utf-8", "replace")
        return result

    # Diff paths are relative to the top level, so every later command runs there.
    found = git("rev-parse", "--show-toplevel")
    if found.returncode:
        parser.error("not inside a Git work tree")
    top = found.stdout.rstrip("\n")

    def output(*command):
        result = git(*command, cwd=top)
        if result.returncode:
            parser.error(result.stderr.strip())
        return result.stdout

    def resolve(revision):
        return git("rev-parse", "--verify", "--quiet", revision, cwd=top).returncode == 0

    for candidate in args.candidate:
        if not resolve(f"{candidate}^{{commit}}"):
            parser.error(f"not a commit: {candidate!r}")

    @functools.cache
    def tree(revision):
        entries = output("ls-tree", "-r", "-z", revision).split("\0")[:-1]
        return {path: entry for entry, path in (line.split("\t", 1) for line in entries)}

    owners = {}
    for candidate in args.candidate:
        if resolve(f"{candidate}^"):
            changed = output("diff", "--name-only", "--no-renames", "-z", f"{candidate}^", candidate)
            covered = changed.split("\0")[:-1]
        else:
            covered = tree(candidate)
        owners.update(dict.fromkeys(covered, candidate))

    # Verification order need not follow base order, so the range starts below every base.
    parents = [f"{candidate}^" for candidate in args.candidate]
    since = "HEAD"
    if all(map(resolve, parents)):
        since = output("merge-base", "--octopus", *parents).strip() + "..HEAD"
    commits = []
    # One call per commit: no in-band delimiter is safe, since paths and subjects can hold any byte but NUL.
    for commit in output("rev-list", since).split():
        # -c names a merge's paths only when it differs from every parent.
        names = output(
            "diff-tree", "--root", "-r", "-c", "--name-only", "--no-renames", "--no-commit-id", "-z", commit
        )
        commits.append((commit, set(names.split("\0")[:-1])))

    paths, unverified = [], set()
    # Covered paths count even when untouched: a candidate that never landed is not on HEAD.
    for path in sorted(set(owners).union(*(touched for _, touched in commits))):
        if path.startswith("odd/tasks/"):
            continue
        owner = owners.get(path)
        if owner and tree("HEAD").get(path) == tree(owner).get(path):
            continue
        paths.append(path)
        landing = owner and next(
            (commit for commit, _ in commits if tree(commit).get(path) == tree(owner).get(path)), None
        )
        after = set(output("rev-list", f"{landing}..HEAD").split()) if landing else None
        unverified.update(
            commit for commit, touched in commits if path in touched and (after is None or commit in after)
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
    print("unverified paths:", *paths, sep="\n  ")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
