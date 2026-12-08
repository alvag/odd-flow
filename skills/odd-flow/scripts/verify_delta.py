#!/usr/bin/env python3
"""Name the commits and paths on HEAD that no verified candidate commit covers."""

import argparse
from pathlib import Path
import runpy
import subprocess


def main():
    runpy.run_path(str(Path(__file__).with_name("profile.py")))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidate", nargs="+")
    args = parser.parse_args()

    def git(*command, cwd=None):
        return subprocess.run(
            ["git", "--literal-pathspecs", *command],
            cwd=cwd, capture_output=True, encoding="utf-8", errors="replace",
        )

    def fail(message):
        parser.exit(2, f"odd-flow: {message}\n")

    # Diff paths are relative to the top level, so every later command runs there.
    found = git("rev-parse", "--show-toplevel")
    if found.returncode:
        fail("not inside a Git work tree")
    top = found.stdout.rstrip("\n")

    def lines(*command):
        result = git(*command, cwd=top)
        if result.returncode:
            fail(result.stderr.strip())
        return result.stdout.split("\0" if "-z" in command else "\n")[:-1]

    def resolve(revision):
        return git("rev-parse", "--verify", "--quiet", revision, cwd=top).returncode == 0

    for candidate in args.candidate:
        if not resolve(f"{candidate}^{{commit}}"):
            fail(f"not a commit: {candidate!r}")
    def differing(old, new):
        changed = lines("diff", "--name-only", "--no-renames", "-z", old, new)
        return {path for path in changed if not path.startswith("odd/tasks/")}

    paths = sorted(set.intersection(*(differing(c, "HEAD") for c in args.candidate)))
    if not paths:
        print("verified: HEAD matches the verified candidate")
        return 0

    def log(revisions):
        return lines("log", "--format=%h %s", revisions, "--", *paths)

    unverified = set(log("HEAD"))
    for candidate in args.candidate:
        since = f"{candidate}^..HEAD" if resolve(f"{candidate}^") else "HEAD"
        # Commits up to the one that landed the candidate were verified with it.
        landing = next((c for c in lines("log", "--format=%H", since) if not differing(candidate, c)), None)
        unverified &= set(log(f"{landing}..HEAD" if landing else since))
    commits = [commit for commit in log("HEAD") if commit in unverified]
    print("unverified commits:", *commits, sep="\n  ")
    print("unverified paths:", *paths, sep="\n  ")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
