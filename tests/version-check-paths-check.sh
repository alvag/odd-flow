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
import re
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
history_skip = "no git history" if git_exe else "git not on PATH"
profile_script = repo / "skills/odd-flow/scripts/profile.py"
odd_flow_files = [repo / name for name in (
    ".claude-plugin/plugin.json", ".claude-plugin/marketplace.json", ".codex-plugin/plugin.json",
    ".antigravity-plugin/plugin.json", "CHANGELOG.md", "docs/compatibility.md")]
odd_flow_version = json.loads((repo / ".claude-plugin/plugin.json").read_text(encoding="utf-8"))["version"]


def set_odd_flow_version(new):
    for path in odd_flow_files[:4]:
        data = json.loads(path.read_text(encoding="utf-8"))
        entry = next(p for p in data["plugins"] if p["name"] == "odd-flow") if "plugins" in data else data
        entry["version"] = new
        path.write_text(json.dumps(data), encoding="utf-8")
    changelog, table = odd_flow_files[4:]
    changelog.write_text(changelog.read_text(encoding="utf-8") + f"\n## [{new}]\n", encoding="utf-8")
    table.write_text(table.read_text(encoding="utf-8").replace(
        f"**Current checkout** {odd_flow_version} |", f"**Current checkout** {new} |"), encoding="utf-8")


def with_profiles_change(case, before, after):
    original = profile_script.read_bytes()
    assert before.encode("utf-8") in original, before
    profile_script.write_bytes(original.replace(before.encode("utf-8"), after.encode("utf-8"), 1))
    check(case, version_check, "fail", "profiles file format changed since odd-flow", "bump the odd-flow version")
    profile_script.write_bytes(original)


with_profiles_change("profiles field added without a bump",
                     'ROLE_ENTRY_FIELDS = ENTRY_FIELDS + ("fallback",)',
                     'ROLE_ENTRY_FIELDS = ENTRY_FIELDS + ("fallback", "priority")')
with_profiles_change("profiles validation tightened without a bump",
                     "    if not fb:\n", "    if not fb or len(fb) > 2:\n")
originals = {path: path.read_bytes() for path in odd_flow_files}
major, minor = map(int, re.match(r"(\d+)\.(\d+)", odd_flow_version).groups())
set_odd_flow_version(f"{major}.{minor + 1}.0")
check("odd-flow bump without a profiles format change", version_check, "skip", history_skip)
for path, data in originals.items():
    path.write_bytes(data)
pinned = re.search(r'PROFILES_FORMAT_PIN = \("(\d+)\.(\d+)\.(\d+)"', (tests / version_check).read_text(encoding="utf-8"))
pin = list(map(int, pinned.groups()))
for older in ([pin[0], pin[1], pin[2] - 1], [pin[0], pin[1] - 1, 0], [pin[0] - 1, 0, 0]):
    if min(older) >= 0:
        break
set_odd_flow_version(".".join(map(str, older)))
check("odd-flow older than the profiles format pin", version_check, "fail", "older than the pinned")
for path, data in originals.items():
    path.write_bytes(data)
set_odd_flow_version(".".join(map(str, pin)) + "-rc.1")
check("odd-flow pre-release of the pinned version", version_check, "fail", "older than the pinned")
for path, data in originals.items():
    path.write_bytes(data)

check("version check outside Git", version_check, "skip", history_skip)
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
