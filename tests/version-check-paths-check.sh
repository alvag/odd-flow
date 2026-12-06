#!/usr/bin/env bash
# Pin which release and documentation paths pass, fail, or skip.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python=python3
if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
    python=python
    if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
        printf 'SKIP version and docs path checks (no working Python on PATH)\n'
        exit 77
    fi
fi

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

"$python" -I - "$root" "$scratch" <<'PY'
import json
from pathlib import Path
import shutil
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
repo = scratch / "checkout"
repo.mkdir()
for directory in (".claude-plugin", ".codex-plugin", ".antigravity-plugin",
                  "orca-plugin", "docs", "skills"):
    shutil.copytree(root / directory, repo / directory)
for filename in (".gitignore", "README.md", "CHANGELOG.md", "orca-catalog.json"):
    shutil.copy2(root / filename, repo / filename)

manifest = repo / "orca-plugin/orca-plugin.json"
compatibility = repo / "docs/compatibility.md"
readme = repo / "README.md"
plugin_readme = repo / "orca-plugin/README.md"
version_check = "version-check.sh"
orca_manifest_name = "orca-plugin/orca-plugin.json"
docs_check = "orca-plugin-docs-check.sh"
tests = repo / "tests"
tests.mkdir()
for script in (version_check, docs_check):
    (tests / script).write_bytes((root / "tests" / script).read_bytes().replace(b"\r\n", b"\n"))

heading = "### Install from the GitHub catalog"
anchor = "#install-from-the-github-catalog"
catalog_link = "(orca-plugin/README.md#install-from-the-github-catalog)"
marker = "not-yet-verified-live"
failed = False


def check(case, script, expected="pass", *messages):
    global failed
    result = subprocess.run(
        ("bash", f"tests/{script}", "."), cwd=repo, capture_output=True, text=True,
    )
    if expected == "fail":
        passed = (result.returncode == 1 and not result.stdout and result.stderr.startswith("FAIL ")
                  and all(message in result.stderr for message in messages))
    elif expected == "skip":
        passed = (result.returncode == 77 and not result.stderr and result.stdout.startswith("SKIP ")
                  and all(message in result.stdout for message in messages))
    else:
        passed = result.returncode == 0 and not result.stdout and not result.stderr
    if passed:
        print(f"PASS {case}", flush=True)
    else:
        failed = True
        print(f"FAIL {case}: expected {expected} {messages}; got exit {result.returncode}, "
              f"stdout={result.stdout!r}, stderr={result.stderr!r}", file=sys.stderr)


def edit_and_check(path, before, after, case, diagnostic):
    original = path.read_text(encoding="utf-8")
    path.write_text(original.replace(before, after), encoding="utf-8")
    check(case, docs_check, "fail", diagnostic)
    path.write_text(original, encoding="utf-8")


for path in (readme, plugin_readme, compatibility):
    path.write_bytes(path.read_text(encoding="utf-8").replace("\n", "\r\n").encode("utf-8"))
check("valid docs with CRLF", docs_check)
edit_and_check(plugin_readme, heading, "### Catalog", "missing catalog heading", heading)
edit_and_check(readme, anchor, "#catalog", "missing catalog anchor", anchor)
edit_and_check(readme, catalog_link, "(orca-plugin/README.md#install-from-the-github-catalog-extra)",
               "suffixed catalog anchor", catalog_link)
edit_and_check(compatibility, "| tests only |", f"| {marker} |", "obsolete docs marker", marker)

git_exe = shutil.which("git")
check("version check outside Git", version_check, "skip", "no git history" if git_exe else "git not on PATH")
if git_exe is None:
    print("SKIP version history path checks (git not on PATH)")
    sys.exit(failed)


def git(*args):
    return subprocess.check_output((git_exe, "-C", repo, *args), text=True).strip()


git("init", "--quiet")
check("version check without HEAD", version_check, "skip", "no git history")
git("add", "--", "orca-plugin")
git("-c", "user.name=Version Test", "-c", "user.email=version@example.invalid",
    "-c", f"core.hooksPath={scratch.as_posix()}", "commit", "--quiet", "--no-gpg-sign",
    "-m", "Record the fixture release")
release_commit = git("rev-parse", "HEAD")
manifest_data = json.loads(manifest.read_text(encoding="utf-8"))
version = manifest_data["version"]
catalog_path = repo / "orca-catalog.json"
catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
release = catalog["plugins"][0]["releases"][0]
release.update(version=version, commit=release_commit)
catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
check("clean release contents", version_check)

original = plugin_readme.read_bytes()
plugin_readme.write_bytes(original + b"\nA change to a shipped file.\n")
check("tracked shipped-file change without a bump", version_check, "fail", version, release_commit)
git("add", "--", "orca-plugin/README.md")
plugin_readme.write_bytes(original)
check("staged-only shipped-file change without a bump", version_check, "fail", version, release_commit)
git("reset", "--quiet", release_commit, "--", "orca-plugin/README.md")

untracked = repo / "orca-plugin/new-file.txt"
untracked.write_text("A new shipped file.\n", encoding="utf-8")
check("untracked shipped file without a bump", version_check, "fail", version, release_commit)



def bump_version(previous, new):
    manifest_data["version"] = new
    manifest.write_text(json.dumps(manifest_data), encoding="utf-8")
    compatibility.write_text(
        compatibility.read_text(encoding="utf-8").replace(f"| {previous} |", f"| {new} |", 1),
        encoding="utf-8",
    )


def commit_shipped(message):
    git("add", "--", "orca-plugin")
    git("-c", "user.name=Version Test", "-c", "user.email=version@example.invalid",
        "-c", f"core.hooksPath={scratch.as_posix()}", "commit", "--quiet", "--no-gpg-sign", "-m", message)
    return git("rev-parse", "HEAD")


bumped = f"{int(version.split('.')[0]) + 1}.0.0"
bump_version(version, bumped)
check("uncommitted shipped-file change with a bump", version_check, "fail", release_commit)
bump_commit = commit_shipped("Bump the fixture plugin")
check("shipped files equal the bump commit", version_check)

plugin_readme.write_bytes(plugin_readme.read_bytes() + b"\nA change after the bump.\n")
check("shipped-file change after the bump commit", version_check, "fail", bump_commit, orca_manifest_name)
rebumped = f"{int(bumped.split('.')[0]) + 1}.0.0"
bump_version(bumped, rebumped)
commit_shipped("Bump the fixture plugin again")
check("shipped files equal the new bump commit", version_check)
bumped = rebumped

release.update(version=bumped, commit="0" * 40)
catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
check("missing release commit", version_check, "skip", release["commit"])
sys.exit(failed)
PY
