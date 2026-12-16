#!/usr/bin/env bash
# Check release versions in the plugin manifests, changelog, and compatibility table.
set -u
root=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)} || exit 1

fail() {
    printf 'FAIL %s\n' "$1" >&2
    exit 1
}

python=python3
if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
    python=python
    if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
        printf 'SKIP version checks (no working Python on PATH)\n'
        exit 77
    fi
fi

code=0
result=$("$python" -I - "$root" 2>&1 <<'PY'
import ast
import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys

root = Path(sys.argv[1])
manifests = (
    ".claude-plugin/plugin.json",
    ".claude-plugin/marketplace.json",
    ".codex-plugin/plugin.json",
    ".antigravity-plugin/plugin.json",
)
versions = {}
for manifest in manifests:
    try:
        data = json.loads((root / manifest).read_text(encoding="utf-8"))
        if manifest.endswith("marketplace.json"):
            data = next(plugin for plugin in data["plugins"] if plugin["name"] == "odd-flow")
        version = data["version"]
    except (OSError, ValueError, KeyError, TypeError, StopIteration) as exc:
        sys.exit(f"{manifest}: cannot read odd-flow version ({type(exc).__name__})")
    if not isinstance(version, str) or not version.strip():
        sys.exit(f"{manifest}: version must be a non-empty string")
    versions[manifest] = version

if len(set(versions.values())) != 1:
    sys.exit("plugin versions differ: " + ", ".join(
        f"{manifest}={version}" for manifest, version in versions.items()
    ))

odd_flow = next(iter(versions.values()))
heading = f"## [{odd_flow}]"
try:
    lines = (root / "CHANGELOG.md").read_text(encoding="utf-8").splitlines()
except (OSError, ValueError) as exc:
    sys.exit(f"CHANGELOG.md: cannot read release heading ({type(exc).__name__})")
if not any(line == heading or line.startswith(heading + " - ") for line in lines):
    sys.exit(f"CHANGELOG.md: missing release heading {heading}")

orca_manifest = "orca-plugin/orca-plugin.json"
try:
    orca_plugin = json.loads((root / orca_manifest).read_text(encoding="utf-8"))["version"]
except (OSError, ValueError, KeyError, TypeError) as exc:
    sys.exit(f"{orca_manifest}: cannot read ODD Flow Orca plugin version ({type(exc).__name__})")
if not isinstance(orca_plugin, str) or not orca_plugin.strip():
    sys.exit(f"{orca_manifest}: version must be a non-empty string")

compatibility = "docs/compatibility.md"
try:
    lines = (root / compatibility).read_text(encoding="utf-8").splitlines()
except (OSError, ValueError) as exc:
    sys.exit(f"{compatibility}: cannot read compatibility table ({type(exc).__name__})")
rows = [
    [cell.strip() for cell in line.strip("|").split("|")]
    for line in lines
    if line.startswith("| **Current checkout** ")
]
if len(rows) != 1 or rows[0][:2] != [f"**Current checkout** {odd_flow}", orca_plugin]:
    sys.exit(f"{compatibility}: expected one current checkout row with odd-flow {odd_flow} "
             f"and ODD Flow Orca plugin {orca_plugin}")

# A stale install at the same version keeps rejecting a newer profiles file, so a format
# change must ship under a new odd-flow version. Update this pin only together with that bump.
PROFILES_FORMAT_PIN = ("0.7.0", "07956b2bc9bb7143f7b5c3f31eebead274bf5c783092efe43b6375166723df9f")
profile_script = "skills/odd-flow/scripts/profile.py"


def semver(value):
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(-[^+]*)?(?:\+.*)?", value)
    if not match:
        sys.exit(f"cannot compare odd-flow version {value!r} as SemVer")
    # A pre-release sorts before its release.
    return (*map(int, match.groups()[:3]), match.group(4) is None)


try:
    source = (root / profile_script).read_text(encoding="utf-8")
    namespace = runpy.run_path(str(root / profile_script))
    constants = {name: list(namespace[name]) for name in
                 ("ROLES", "ENTRY_FIELDS", "ROLE_ENTRY_FIELDS", "WORKFLOW_FIELDS", "MODES")}
    lines = source.splitlines()
    validators = {
        node.name: "\n".join(line.rstrip() for line in lines[node.lineno - 1:node.end_lineno])
        for node in ast.parse(source).body
        if isinstance(node, ast.FunctionDef) and node.name in ("validate_doc", "validate_fallback")
    }
except (OSError, ImportError, ValueError, SyntaxError, KeyError, TypeError) as exc:
    sys.exit(f"{profile_script}: cannot read the profiles file format ({type(exc).__name__}: {exc})")
if len(validators) != 2:
    sys.exit(f"{profile_script}: cannot find validate_doc and validate_fallback")
fingerprint = hashlib.sha256(json.dumps(
    {"constants": constants, "validators": validators}, sort_keys=True).encode("utf-8")).hexdigest()
pinned_version, pinned_fingerprint = PROFILES_FORMAT_PIN
if fingerprint != pinned_fingerprint:
    sys.exit(f"{profile_script}: profiles file format changed since odd-flow {pinned_version}; "
             f"bump the odd-flow version, then set PROFILES_FORMAT_PIN in tests/version-check.sh "
             f"to that version and {fingerprint}")
if semver(odd_flow) < semver(pinned_version):
    sys.exit(f"PROFILES_FORMAT_PIN: odd-flow {odd_flow} is older than the pinned {pinned_version}")

catalog_path = "orca-catalog.json"
try:
    release = json.loads((root / catalog_path).read_text(encoding="utf-8"))["plugins"][0]["releases"][0]
    version, commit = release["version"], release["commit"]
except (OSError, ValueError, KeyError, TypeError, IndexError) as exc:
    sys.exit(f"{catalog_path}: cannot read newest plugin release ({type(exc).__name__})")
if not isinstance(version, str) or not version.strip():
    sys.exit(f"{catalog_path}: newest plugin release must have a version")
if not isinstance(commit, str) or len(commit) != 40 or any(c not in "0123456789abcdef" for c in commit):
    sys.exit(f"{catalog_path}: newest plugin release must have a full lowercase SHA-1 commit")


def skip_history(reason):
    print(f"SKIP Orca plugin version history check ({reason})")
    sys.exit(77)


def git(*args):
    return subprocess.run(("git", "-C", root, *args), capture_output=True)


if shutil.which("git") is None:
    skip_history("git not on PATH")
toplevel = git("rev-parse", "--show-toplevel")
if (toplevel.returncode or Path(toplevel.stdout.decode("utf-8").rstrip("\r\n")).resolve() != root.resolve()
        or git("rev-parse", "--verify", "HEAD^{commit}").returncode):
    skip_history("no git history in this checkout")

object_type = git("cat-file", "-t", commit)
if object_type.returncode:
    skip_history(f"release commit {commit} not in git history")
if object_type.stdout.strip() != b"commit":
    sys.exit(f"{catalog_path}: release {version}: {commit} is not a commit")

def shipped_files_differ(ref, label):
    worktree = git("diff", "--quiet", ref, "--", "orca-plugin")
    index = git("diff", "--cached", "--quiet", ref, "--", "orca-plugin")
    untracked = git("ls-files", "--others", "--exclude-standard", "--", "orca-plugin")
    if any(diff.returncode not in (0, 1) for diff in (worktree, index)) or untracked.returncode:
        sys.exit(f"orca-plugin: cannot compare shipped files with {label} ({ref})")
    return worktree.returncode == 1 or index.returncode == 1 or bool(untracked.stdout)


if orca_plugin == version and shipped_files_differ(commit, f"release {version}"):
    sys.exit(f"orca-plugin: shipped files differ from release {version} ({commit}); "
             f"bump the version in {orca_manifest}")

bump = git("log", "-1", "--format=%H", "-G", r'"version"[[:space:]]*:', "--", orca_manifest)
bump_commit = bump.stdout.decode("utf-8").strip()
if bump.returncode:
    sys.exit(f"{orca_manifest}: cannot find the commit that last bumped the version")
if not bump_commit:
    skip_history(f"no commit bumping {orca_manifest} in git history")
if shipped_files_differ(bump_commit, "the last version bump"):
    sys.exit(f"orca-plugin: shipped files changed after the last version bump ({bump_commit}); "
             f"bump the version in {orca_manifest}")
PY
) || code=$?
[[ $code -eq 0 || $code -eq 77 ]] || fail "$result"
if [[ -n "$result" ]]; then
    printf '%s\n' "$result"
fi
exit "$code"
