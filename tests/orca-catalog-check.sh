#!/usr/bin/env bash
# Check the Orca catalog against the plugin working tree and its release history.
set -u
root=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)} || exit 1

python3 -I - "$root" <<'PY'
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


def fail(message):
    print(f"FAIL {message}", file=sys.stderr)
    sys.exit(1)


def run(*args):
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        fail(f"{' '.join(str(arg) for arg in args)} (exit {result.returncode}): {detail}")
    return result.stdout


def git(*args):
    return run("git", "-C", root, *args)


def git_probe(*args):
    return subprocess.run(("git", "-C", root, *args), capture_output=True, text=True)


def skip_history(reason):
    print(f"SKIP Orca catalog history checks ({reason})")
    sys.exit(77 if orca_denied else 0)


def orca_runtime_access_denied(orca_bin):
    probe = subprocess.run((orca_bin, "status", "--json"), capture_output=True, text=True)
    if probe.returncode == 0:
        return False
    try:
        payload = json.loads(probe.stdout)
    except ValueError:
        return False
    if not isinstance(payload, dict) or payload.get("ok") is not False:
        return False
    error = payload.get("error")
    return isinstance(error, dict) and error.get("code") == "runtime_access_denied"


def object_from_json(data, label):
    try:
        value = json.loads(data)
    except ValueError as exc:
        fail(f"{label}: invalid JSON ({exc})")
    if not isinstance(value, dict):
        fail(f"{label}: expected a JSON object")
    return value


def version_key(value, label):
    number = r"0|[1-9][0-9]*"
    identifiers = r"[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*"
    pattern = rf"({number})\.({number})\.({number})(?:-({identifiers}))?(?:\+{identifiers})?"
    match = re.fullmatch(pattern, value) if isinstance(value, str) else None
    if match is None:
        fail(f"{label}: expected a valid SemVer version")
    major, minor, patch, prerelease = match.groups()
    identifiers_key = []
    if prerelease is not None:
        for identifier in prerelease.split("."):
            if identifier.isdecimal():
                if len(identifier) > 1 and identifier.startswith("0"):
                    fail(f"{label}: expected a valid SemVer version (numeric prerelease has a leading zero)")
                identifiers_key.append((0, len(identifier), identifier))
            else:
                identifiers_key.append((1, 0, identifier))
    # Length, then lexical order, compares digit strings without converting them to integers.
    core = tuple((len(part), part) for part in (major, minor, patch))
    return core, prerelease is None, tuple(identifiers_key)


def orca_result(*args):
    response = object_from_json(run(orca, "plugin", *args, "--json"), f"orca plugin {args[0]}")
    if response.get("ok") is not True or not isinstance(response.get("result"), dict):
        fail(f"orca plugin {args[0]}: expected a successful result")
    return response["result"]


root = Path(sys.argv[1]).resolve()
catalog_path = root / "orca-catalog.json"
orca = shutil.which("orca")
orca_denied = False
if orca is None:
    print("SKIP Orca catalog validation and release-entry comparison (orca not on PATH)", flush=True)
elif orca_runtime_access_denied(orca):
    orca_denied = True
    orca = None
    print(
        "SKIP Orca catalog validation and release-entry comparison "
        "(orca cannot reach its runtime: runtime_access_denied)",
        flush=True,
    )

try:
    catalog_text = catalog_path.read_text(encoding="utf-8")
except (OSError, UnicodeError) as exc:
    fail(f"orca-catalog.json: cannot read catalog ({exc})")
catalog = object_from_json(catalog_text, "orca-catalog.json")
if catalog.get("catalogVersion") != 2:
    fail("orca-catalog.json: expected catalogVersion 2")

plugins = catalog.get("plugins")
if not isinstance(plugins, list) or len(plugins) != 1 or not isinstance(plugins[0], dict):
    fail("orca-catalog.json: expected exactly one plugin entry")
plugin = plugins[0]
url = "https://github.com/alvag/odd-flow.git"
source = plugin.get("source")
if not isinstance(source, dict) or (
    source.get("kind"), source.get("url"), source.get("ref"), source.get("path")
) != ("git", url, "main", "orca-plugin"):
    fail(f"orca-catalog.json: expected git source {url}, ref main, path orca-plugin")

releases = plugin.get("releases")
if not isinstance(releases, list) or not releases:
    fail("orca-catalog.json: expected at least one release")

seen = set()
prev_key = None
prev_version = None
for release in releases:
    if not isinstance(release, dict):
        fail("orca-catalog.json: expected a release object")
    version = release.get("version")
    if version is None or version == "":
        fail("orca-catalog.json: release versions must be non-empty and unique")
    key = version_key(version, "orca-catalog.json release")
    if key in seen:
        fail("orca-catalog.json: release versions must be non-empty and unique")
    if prev_key is not None and key > prev_key:
        fail(f"orca-catalog.json: releases must be listed newest first ({prev_version} before {version})")
    seen.add(key)
    prev_key = key
    prev_version = version
    commit = release.get("commit")
    if not isinstance(commit, str) or re.fullmatch(r"[0-9a-f]{40}", commit) is None:
        fail(f"release {version}: expected a full lowercase SHA-1 commit")

if orca is not None and orca_result("validate", catalog_path).get("valid") is not True:
    fail("orca-catalog.json: Orca did not report a valid catalog")

manifest = "orca-plugin/orca-plugin.json"
try:
    manifest_text = (root / manifest).read_text(encoding="utf-8")
except (OSError, UnicodeError) as exc:
    fail(f"{manifest}: cannot read manifest ({exc})")
plugin_manifest = object_from_json(manifest_text, manifest)
owner = urlsplit(source["url"]).path.split("/")[1].lower()
plugin_id = plugin_manifest.get("id")
if not isinstance(plugin_id, str) or not plugin_id or plugin.get("id") != f"{owner}.{plugin_id}":
    fail("orca-catalog.json: plugin id must be the source owner and manifest id")

newest = releases[0]
plugin_version = version_key(plugin_manifest.get("version"), manifest)
newest_version = version_key(newest["version"], "orca-catalog.json newest release")
if plugin_version < newest_version:
    fail(f"{manifest}: version {plugin_manifest['version']} is lower than newest release {newest['version']}")

if shutil.which("git") is None:
    skip_history("git not on PATH")
toplevel = git_probe("rev-parse", "--show-toplevel")
if (toplevel.returncode or Path(toplevel.stdout.strip()).resolve() != root
        or git_probe("rev-parse", "--verify", "HEAD^{commit}").returncode):
    skip_history("no git history in this checkout")

missing = []
for release in releases:
    commit, version = release["commit"], release["version"]
    object_type = git_probe("cat-file", "-t", commit)
    if object_type.returncode:
        missing.append(release)
        continue
    if object_type.stdout.strip() != "commit":
        fail(f"release {version}: {commit} is not a commit")
    if subprocess.run(
        ("git", "-C", root, "merge-base", "--is-ancestor", commit, "HEAD"), capture_output=True
    ).returncode:
        fail(f"release {version}: {commit} is not an ancestor of HEAD")
    data = object_from_json(git("show", f"{commit}:{manifest}"), f"{commit}:{manifest}")
    if data.get("version") != version:
        fail(f"release {version}: version in {commit}:{manifest} does not match")

if missing:
    shallow = git_probe("rev-parse", "--is-shallow-repository")
    if len(missing) == len(releases) or (shallow.returncode == 0 and shallow.stdout.strip() == "true"):
        skip_history("catalog release commits not in this checkout's history")
    first = missing[0]
    fail(f"release {first['version']}: commit {first['commit']} not found in git history")

worktree = git_probe("diff", "--quiet", newest["commit"], "--", "orca-plugin")
index = git_probe("diff", "--cached", "--quiet", newest["commit"], "--", "orca-plugin")
untracked = git_probe("ls-files", "--others", "--exclude-standard", "--", "orca-plugin")
if any(diff.returncode not in (0, 1) for diff in (worktree, index)) or untracked.returncode:
    fail(f"orca-plugin: cannot compare working tree with release {newest['version']} ({newest['commit']})")
unreleased = (
    plugin_version > newest_version
    or worktree.returncode == 1
    or index.returncode == 1
    or bool(untracked.stdout)
)

if orca is not None:
    with tempfile.TemporaryDirectory() as temp:
        clone = Path(temp) / "release"
        run("git", "clone", "--quiet", "--no-checkout", root, clone)
        run("git", "-C", clone, "checkout", "--quiet", "--detach", newest["commit"])
        if orca_result("release-entry", clone / "orca-plugin").get("entry") != newest:
            fail("orca-catalog.json: newest release differs from Orca release-entry output")

if unreleased:
    print("NOTE: orca-plugin/ has changes not yet released in orca-catalog.json. "
          "See Publishing an ODD Flow Orca plugin release in docs/compatibility.md.")

if orca_denied:
    sys.exit(77)
PY
