#!/usr/bin/env bash
# Pin which catalog states pass, warn, or fail.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if ! toplevel=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null) ||
    [[ "$toplevel" != "$(cd -- "$root" && pwd -P)" ]] ||
    ! git -C "$root" rev-parse --verify 'HEAD^{commit}' >/dev/null 2>&1; then
    echo "SKIP Orca catalog path checks (no git history in this checkout)"
    exit 77
fi
if [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null || true)" == "true" ]]; then
    echo "SKIP Orca catalog path checks (shallow git clone)"
    exit 77
fi

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

python3 -I - "$root" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
offline_bin = scratch / "bin"
offline_bin.mkdir()
for tool in ("bash", "dirname", "git", "mktemp", "python3", "rm"):
    (offline_bin / tool).symlink_to(shutil.which(tool))
offline_env = dict(os.environ, PATH=str(offline_bin))
orca = shutil.which("orca")
manifest_path = Path("orca-plugin/orca-plugin.json")
note = "NOTE: orca-plugin/ has changes not yet released in orca-catalog.json"
missing_commit = "0" * 40
missing_history = "catalog release commits not in this checkout's history"
failures = 0


def git(repo, *args):
    return subprocess.check_output(("git", "-C", repo, "-c", "init.defaultBranch=main", *args), text=True).strip()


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


def stub_orca_env(name, status_exit, status_stdout):
    stub_bin = scratch / f"bin-{name}"
    stub_bin.mkdir()
    stub_orca = stub_bin / "orca"
    stub_orca.write_text(
        "#!/usr/bin/env bash\n"
        'if [ "${1:-}" = "status" ]; then\n'
        f"  printf '%s\\n' {shlex.quote(status_stdout)}\n"
        f"  exit {status_exit}\n"
        "fi\n"
        "printf '%s\\n' '{\"ok\":false,\"error\":{\"code\":\"stub_failure\"}}' >&2\n"
        "exit 1\n",
        encoding="utf-8",
    )
    stub_orca.chmod(0o755)
    return dict(os.environ, PATH=f"{stub_bin}:{offline_bin}")


def commit(repo, message):
    git(repo, "add", "--", "orca-plugin/")
    git(repo, "-c", "user.name=Catalog Test", "-c", "user.email=catalog@example.invalid",
        "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "--no-gpg-sign", "-m", message)
    return git(repo, "rev-parse", "HEAD")


def set_version(repo, version):
    path = repo / manifest_path
    manifest = json.loads(path.read_text(encoding="utf-8"))
    manifest["version"] = version
    path.write_text(json.dumps(manifest), encoding="utf-8")
    return commit(repo, f"Set plugin version to {version}")


def check(case, expected, message="", *, with_orca=False, env=None):
    global failures
    repo = scratch / case
    git(root, "clone", "--quiet", "--no-hardlinks", "--no-checkout", "--", seed, repo)
    git(repo, "checkout", "--quiet", "--detach", git(root, "rev-parse", "HEAD"))
    catalog_path = repo / "orca-catalog.json"
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    plugin = catalog["plugins"][0]
    version = json.loads((repo / manifest_path).read_text(encoding="utf-8"))["version"]
    release = dict(plugin["releases"][0], commit=git(repo, "rev-parse", "HEAD"), version=version)
    plugin["releases"] = [release]
    if case == "unreleased":
        (repo / "orca-plugin" / "README.md").write_text("Unreleased edit\n", encoding="utf-8")
        commit(repo, "Edit the plugin without releasing")
    elif case == "uncommitted-plugin-edit":
        (repo / "orca-plugin" / "README.md").write_text("Uncommitted edit\n", encoding="utf-8")
    elif case == "untracked-plugin-file":
        (repo / "orca-plugin" / "untracked-note.txt").write_text("Untracked\n", encoding="utf-8")
    elif case == "uncommitted-lower-version":
        older, newer = "0.9.0", "0.10.0"
        release["commit"] = set_version(repo, newer)
        release["version"] = newer
        path = repo / manifest_path
        manifest = json.loads(path.read_text(encoding="utf-8"))
        manifest["version"] = older
        path.write_text(json.dumps(manifest), encoding="utf-8")
    elif case in ("bump", "lower", "bump-and-edit"):
        older, newer = "0.9.0", "0.10.0"
        release_version, head_version = (newer, older) if case == "lower" else (older, newer)
        if version != release_version:
            release["commit"] = set_version(repo, release_version)
            release["version"] = release_version
        if case == "bump-and-edit":
            (repo / "orca-plugin" / "README.md").write_text("Edit with version bump\n", encoding="utf-8")
        set_version(repo, head_version)
    elif case in ("prerelease", "prerelease-bump", "lower-than-prerelease",
                  "numeric-prerelease", "alphanumeric-prerelease", "duplicate-precedence"):
        release_version, head_version = {
            "prerelease": ("0.3.0-beta.1", None),
            "prerelease-bump": ("0.3.0-beta.1", "0.3.0"),
            "lower-than-prerelease": ("0.3.0-beta.1", "0.3.0-alpha"),
            "numeric-prerelease": ("0.3.0-beta.9", "0.3.0-beta.10"),
            "alphanumeric-prerelease": ("0.3.0--a", "0.3.0-99"),
            "duplicate-precedence": ("0.3.0+build.01", "0.3.0+build.02"),
        }[case]
        release["commit"] = set_version(repo, release_version)
        release["version"] = release_version
        if head_version is not None:
            head_commit = set_version(repo, head_version)
            if case == "duplicate-precedence":
                plugin["releases"].insert(0, dict(release, commit=head_commit, version=head_version))
    elif case == "invalid-head-version":
        set_version(repo, "1.2")
    elif case == "invalid-release-version":
        release["version"] = "1.2"
    elif case == "leading-zero-core":
        release["version"] = "1.02.0"
    elif case == "leading-zero-prerelease":
        release["version"] = "1.2.0-alpha.01"
    elif case == "empty-version":
        release["version"] = ""
    elif case == "all-commits-missing":
        release["commit"] = missing_commit
    elif case in ("missing-commit", "shallow-missing-commit", "shallow-all-commits-present"):
        older, newer = "0.9.0", "0.10.0"
        if version != older:
            release.update(commit=set_version(repo, older), version=older)
        newest = dict(release, commit=set_version(repo, newer), version=newer)
        if case == "missing-commit":
            newest["commit"] = missing_commit
        plugin["releases"] = [newest] if case == "shallow-all-commits-present" else [newest, release]
        if case.startswith("shallow-"):
            shallow = scratch / f"{case}-clone"
            git(root, "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth=1",
                "--", repo.as_uri(), shallow)
            repo = shallow
            catalog_path = repo / "orca-catalog.json"
    elif case == "non-commit":
        release["commit"] = git(repo, "rev-parse", f"HEAD:{manifest_path}")
    elif case == "non-ancestor":
        (repo / "orca-plugin" / "README.md").write_text("Off-branch edit\n", encoding="utf-8")
        release["commit"] = commit(repo, "Edit the plugin off the release branch")
        git(repo, "checkout", "--quiet", "--detach", "HEAD^")
    elif case == "release-version-mismatch":
        release["version"] = "0.0.0" if version != "0.0.0" else "0.0.1"
    elif case in ("ordered-releases", "out-of-order-releases", "out-of-order-prerelease"):
        older, newer = ("0.3.0-beta.1", "0.3.0") if case == "out-of-order-prerelease" else ("0.9.0", "0.10.0")
        older_release = dict(release, commit=set_version(repo, older), version=older)
        newer_release = dict(release, commit=set_version(repo, newer), version=newer)
        plugin["releases"] = (
            [newer_release, older_release] if case == "ordered-releases" else [older_release, newer_release]
        )
    elif case == "duplicate-version":
        plugin["releases"].append(release)
    elif case in ("wrong-shape", "stub-denied-wrong-shape"):
        catalog["catalogVersion"] = 1
    elif case == "wrong-id":
        plugin["id"] = "wrong.plugin-id"
    elif case == "wrong-source":
        plugin["source"]["path"] = "."
    elif case == "wrong-hash":
        output = subprocess.check_output(
            (orca, "plugin", "release-entry", repo / "orca-plugin", "--json"), text=True
        )
        release = json.loads(output)["result"]["entry"]
        digest = release["contentHash"]
        release["contentHash"] = ("1" if digest[0] == "0" else "0") + digest[1:]
        plugin["releases"] = [release]

    catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
    run_env = env if env is not None else (None if with_orca else offline_env)
    result = subprocess.run(
        ("bash", root / "tests/orca-catalog-check.sh", repo),
        capture_output=True, text=True, env=run_env,
    )
    notices = [line for line in result.stdout.splitlines() if line.startswith("NOTE:")]
    skips = [line for line in result.stdout.splitlines()
             if line.startswith("SKIP Orca catalog history checks")]
    runtime_skips = [line for line in result.stdout.splitlines()
                     if line.startswith("SKIP ") and message in line]
    if expected == "note":
        passed = (result.returncode == 0 and len(notices) == 1 and notices[0].startswith(note)
                  and message in notices[0] and not skips and not result.stderr)
    elif expected == "fail":
        passed = (result.returncode == 1 and not notices and not skips
                  and any(line.startswith("FAIL ") and message in line
                          for line in result.stderr.splitlines()))
    elif expected == "skip":
        passed = (result.returncode == 0 and not notices and len(skips) == 1
                  and message in skips[0] and not result.stderr)
    elif expected == "skip-runtime":
        passed = (result.returncode == 77 and not notices and not skips
                  and len(runtime_skips) == 1 and not result.stderr)
    else:
        passed = result.returncode == 0 and not notices and not skips and not result.stderr
    if passed:
        print(f"PASS {case}")
    else:
        failures += 1
        print(f"FAIL {case}: expected {expected} {message!r}; got exit {result.returncode}, "
              f"stdout={result.stdout!r}, stderr={result.stderr!r}", file=sys.stderr)


# Cloning over file:// packs loose objects once, avoiding repeated full copies.
seed = scratch / "seed"
git(root, "clone", "--quiet", "--no-checkout", "--", root.as_uri(), seed)

check("unreleased", "note", "docs/compatibility.md")
check("uncommitted-plugin-edit", "note", "docs/compatibility.md")
check("untracked-plugin-file", "note", "docs/compatibility.md")
check("uncommitted-lower-version", "fail", "is lower than")
check("bump", "note", "docs/compatibility.md")
check("lower", "fail", "is lower than")
check("prerelease", "pass")
check("prerelease-bump", "note", "docs/compatibility.md")
check("lower-than-prerelease", "fail", "is lower than")
check("bump-and-edit", "note", "docs/compatibility.md")
check("numeric-prerelease", "note", "docs/compatibility.md")
check("alphanumeric-prerelease", "fail", "is lower than")
check("invalid-head-version", "fail", "expected a valid SemVer version")
check("invalid-release-version", "fail", "expected a valid SemVer version")
check("leading-zero-core", "fail", "expected a valid SemVer version")
check("leading-zero-prerelease", "fail", "expected a valid SemVer version")
check("empty-version", "fail", "release versions must be non-empty and unique")
check("missing-commit", "fail", missing_commit)
check("all-commits-missing", "skip", missing_history)
check("shallow-missing-commit", "skip", missing_history)
check("shallow-all-commits-present", "pass")
check("non-commit", "fail", "is not a commit")
check("non-ancestor", "fail", "is not an ancestor of HEAD")
check("release-version-mismatch", "fail", "does not match")
check("ordered-releases", "pass")
check("out-of-order-releases", "fail", "newest first")
check("out-of-order-prerelease", "fail", "newest first")
check("duplicate-version", "fail", "release versions must be non-empty and unique")
check("duplicate-precedence", "fail", "release versions must be non-empty and unique")
check("wrong-shape", "fail", "expected catalogVersion 2")
check("wrong-id", "fail", "plugin id must")
check("wrong-source", "fail", "expected git source")
check("clean", "pass")
orca_denied = False
if orca is None:
    print("SKIP wrong-hash (orca not on PATH)")
elif orca_runtime_access_denied(orca):
    orca_denied = True
    print("SKIP wrong-hash (orca cannot reach its runtime: runtime_access_denied)")
else:
    check("wrong-hash", "fail", "newest release differs from Orca release-entry output", with_orca=True)

denied_env = stub_orca_env(
    "denied",
    1,
    '{"ok":false,"error":{"code":"runtime_access_denied","message":"Permission denied"}}',
)
not_running_env = stub_orca_env(
    "not-running",
    0,
    '{"ok":true,"result":{"runtime":{"state":"not_running","reachable":false}}}',
)
other_error_env = stub_orca_env(
    "other-error",
    1,
    '{"ok":false,"error":{"code":"internal_error"}}',
)
check("stub-denied-clean", "skip-runtime", "runtime_access_denied", env=denied_env)
check("stub-denied-wrong-shape", "fail", "expected catalogVersion 2", env=denied_env)
check("stub-not-running-fail", "fail", "plugin validate", env=not_running_env)
check("stub-other-error-fail", "fail", "plugin validate", env=other_error_env)


def check_suite_skip(name, target_dir, script_rel, expected_code, expected_text, env=None):
    global failures
    run_env = offline_env if env is None else env
    result = subprocess.run(
        ("bash", target_dir / script_rel),
        capture_output=True, text=True,
        env=dict(run_env, ODD_FLOW_CATALOG_SKIP_PROBE="1"),
    )
    if (result.returncode == expected_code and expected_text in result.stdout
            and not result.stderr):
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name}: expected exit {expected_code} with {expected_text!r}; "
              f"got exit {result.returncode}, stdout={result.stdout!r}, stderr={result.stderr!r}",
              file=sys.stderr)


if not os.environ.get("ODD_FLOW_CATALOG_SKIP_PROBE"):
    nogit = scratch / "no-git-copy"
    (nogit / "tests").mkdir(parents=True)
    shutil.copy2(root / "orca-catalog.json", nogit / "orca-catalog.json")
    shutil.copytree(root / "orca-plugin", nogit / "orca-plugin")
    shutil.copy2(root / "tests/orca-catalog-check.sh", nogit / "tests/orca-catalog-check.sh")
    shutil.copy2(root / "tests/orca-catalog-paths-check.sh", nogit / "tests/orca-catalog-paths-check.sh")
    check_suite_skip(
        "no-git-catalog-check", nogit, "tests/orca-catalog-check.sh",
        0, "SKIP Orca catalog history checks (no git history in this checkout)",
    )
    check_suite_skip(
        "no-git-paths-check", nogit, "tests/orca-catalog-paths-check.sh",
        77, "SKIP Orca catalog path checks (no git history in this checkout)",
    )

    shallow_suite = scratch / "shallow-suite-clone"
    git(root, "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth=1",
        "--", root.as_uri(), shallow_suite)
    shutil.copy2(root / "tests/orca-catalog-paths-check.sh", shallow_suite / "tests/orca-catalog-paths-check.sh")
    check_suite_skip(
        "shallow-paths-check", shallow_suite, "tests/orca-catalog-paths-check.sh",
        77, "SKIP Orca catalog path checks (shallow git clone)",
    )

    denied_suite = scratch / "denied-suite-clone"
    git(root, "clone", "--quiet", "--no-hardlinks", "--no-checkout", "--", seed, denied_suite)
    git(denied_suite, "-c", "advice.detachedHead=false", "checkout", "--quiet", "--detach", git(root, "rev-parse", "HEAD"))
    shutil.copy2(root / "tests/orca-catalog-check.sh", denied_suite / "tests/orca-catalog-check.sh")
    shutil.copy2(root / "tests/orca-catalog-paths-check.sh", denied_suite / "tests/orca-catalog-paths-check.sh")
    check_suite_skip(
        "runtime-access-denied-paths-check", denied_suite, "tests/orca-catalog-paths-check.sh",
        77, "runtime_access_denied", env=denied_env,
    )

if failures:
    sys.exit(1)
if orca_denied:
    sys.exit(77)
sys.exit(0)
PY
