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
        return subprocess.run(
            ["git", *command],
            cwd=cwd, capture_output=True, encoding="utf-8", errors="replace",
        )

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
    # The \1 marks delimit each header; -c names a merge's paths only when it differs from every parent.
    log = output("log", "--root", "-c", "--name-only", "--no-renames", "-z", "--format=%x01%H%x00%h %s%x01", since)
    fields = log.split("\1")[1:]
    commits = []
    for header, names in zip(fields[::2], fields[1::2]):
        commit, line = header.split("\0")
        # Only this exact prefix separates the names; any other newline belongs to a name.
        touched = set(names.removeprefix("\0\n").split("\0")) - {""}
        commits.append((commit, line, touched))

    paths, unverified = [], set()
    # Covered paths count even when untouched: a candidate that never landed is not on HEAD.
    for path in sorted(set(owners).union(*(touched for _, _, touched in commits))):
        if path.startswith("odd/tasks/"):
            continue
        owner = owners.get(path)
        if owner and tree("HEAD").get(path) == tree(owner).get(path):
            continue
        paths.append(path)
        landing = owner and next(
            (commit for commit, _, _ in commits if tree(commit).get(path) == tree(owner).get(path)), None
        )
        after = set(output("rev-list", f"{landing}..HEAD").split()) if landing else None
        unverified.update(
            commit for commit, _, touched in commits if path in touched and (after is None or commit in after)
        )

    if not paths:
        print("verified: HEAD matches the verified candidate")
        return 0
    print("unverified commits:", *(line for commit, line, _ in commits if commit in unverified), sep="\n  ")
    print("unverified paths:", *paths, sep="\n  ")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
