#!/usr/bin/env python3
"""Compare installed odd-flow files with the checkout holding this script."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import stat
import subprocess
import unicodedata

SCHEMA = "odd-flow.install-check/v1"
VERSION = re.compile(r"([0-9]+)\.([0-9]+)\.([0-9]+)")
SEMVER_NUMBER = r"0|[1-9][0-9]*"
SEMVER_PRERELEASE = rf"(?:{SEMVER_NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
ORCA_VERSION = re.compile(
    rf"({SEMVER_NUMBER})\.({SEMVER_NUMBER})\.({SEMVER_NUMBER})"
    rf"(?:-{SEMVER_PRERELEASE}(?:\.{SEMVER_PRERELEASE})*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
)
OUTPUT_SPACE = re.compile(r"[\s\x00-\x1f\x7f-\x9f]+")
HUMAN_OUTPUT_SPACE = re.compile(r"(?:[^\S ]|[\x00-\x1f\x7f-\x9f])+")
HOOKS_MIN_VERSION = (0, 4, 0)
PLUGIN_LIST_TIMEOUT_SECS = 30
CLI_PROBE_TIMEOUT_SECS = 5
ANTIGRAVITY_PLUGIN = ".gemini/config/plugins/odd-flow"
T3_LABEL = "T3 Code Antigravity profile"
ORCA_PLUGIN_SUFFIX = ".odd-flow-profiles"
MANIFEST_BY_RUNTIME = {
    "claude": ".claude-plugin/plugin.json",
    "codex": ".codex-plugin/plugin.json",
    "antigravity": ".antigravity-plugin/plugin.json",
    "orca": "orca-plugin/orca-plugin.json",
}
SHIPPED_DIRS = ("skills", "scripts", "hooks")
SHIPPED_FILES = (
    "hooks.json",
    MANIFEST_BY_RUNTIME["claude"],
    ".claude-plugin/marketplace.json",
    MANIFEST_BY_RUNTIME["codex"],
    MANIFEST_BY_RUNTIME["antigravity"],
    ".agents/plugins/marketplace.json",
)
LABELS = {
    "claude": "Claude Code",
    "codex": "Codex",
    "antigravity": "Antigravity",
    "orca": "ODD Flow Orca plugin",
}


class CheckError(Exception):
    pass


def version_parts(value, *, orca=False):
    pattern = ORCA_VERSION if orca else VERSION
    match = pattern.fullmatch(value) if isinstance(value, str) else None
    if match is None:
        raise CheckError("invalid plugin version")
    return tuple(map(int, match.groups()))


def directory(path):
    try:
        resolved = path.resolve(strict=True)
        if "worker-tokens" in resolved.parts:
            raise CheckError("unexpected plugin directory")
        if not stat.S_ISDIR(resolved.stat().st_mode):
            raise CheckError("plugin path is not a directory")
        return resolved
    except FileNotFoundError:
        return None


def shipped_file(root, relative):
    path = root / relative
    resolved = path.resolve(strict=True)
    if resolved != path or not stat.S_ISREG(path.stat().st_mode):
        raise CheckError("shipped path is not a regular file")
    return path


def manifest_version(root, runtime):
    try:
        data = json.loads(shipped_file(root, MANIFEST_BY_RUNTIME[runtime]).read_bytes())
        version = data["version"]
    except (OSError, ValueError, TypeError, KeyError, RuntimeError):
        raise CheckError("cannot read plugin manifest version") from None
    version_parts(version, orca=runtime == "orca")
    return version


def raise_walk_error(error):
    raise error


def shipped_tree_files(root, *, allow_missing=False):
    files = set()
    for name in SHIPPED_DIRS:
        directory_path = root / name
        try:
            resolved = directory(directory_path)
        except CheckError:
            raise CheckError("cannot read shipped files") from None
        if resolved is None and allow_missing:
            continue
        if resolved != directory_path:
            raise CheckError("cannot read shipped directory")
        for parent, dirs, names in os.walk(directory_path, onerror=raise_walk_error):
            dirs[:] = [child for child in dirs if child != "__pycache__"]
            files.update(
                (Path(parent) / child).relative_to(root).as_posix()
                for child in names if child != ".DS_Store" and not child.endswith(".pyc")
            )
    return files


def checkout_hashes(root):
    return {
        relative: hashlib.sha256(shipped_file(root, relative).read_bytes()).digest()
        for relative in sorted(shipped_tree_files(root).union(SHIPPED_FILES))
    }


def list_plugins(cli):
    resolved = shutil.which(cli)
    if resolved is None:
        return []
    try:
        result = subprocess.run(
            [resolved if os.name == "nt" else cli, "plugin", "list", "--json"],
            capture_output=True, stdin=subprocess.DEVNULL,
            check=True, timeout=PLUGIN_LIST_TIMEOUT_SECS,
        )
        data = json.loads(result.stdout)
        if cli == "orca":
            if data["ok"] is not True:
                raise ValueError
            data = data["result"]["plugins"]
            if isinstance(data, list):
                data = [entry for entry in data
                        if isinstance(entry, dict) and isinstance(entry.get("pluginKey"), str)]
        key = "id" if cli == "claude" else "pluginKey"
        if not isinstance(data, list) or not all(isinstance(entry.get(key), str) for entry in data):
            raise ValueError
        return data
    except subprocess.TimeoutExpired as error:
        raise CheckError(f"plugin list timed out (limit: {error.timeout}s)") from None
    except (OSError, subprocess.CalledProcessError, ValueError, TypeError, KeyError, AttributeError):
        raise CheckError("cannot read plugin list") from None


def load_init():
    return runpy.run_path(Path(__file__).with_name("init.py"))


def installations(runtime, claude_cache_entries=None, codex_retained=None, init=None):
    if runtime == "claude":
        for entry in list_plugins(runtime):
            if entry["id"] == "odd-flow@odd-flow":
                if "readFromFolder" in entry:
                    path, version = entry.get("readFromFolder"), entry.get("folderVersion")
                    if claude_cache_entries is not None:
                        claude_cache_entries.append(entry)
                else:
                    path, version = entry.get("installPath"), entry.get("version")
                if not isinstance(path, str) or not Path(path).is_absolute():
                    raise CheckError("invalid plugin folder in plugin list")
                version_parts(version)
                yield Path(path), version
    elif runtime == "codex":
        init_ns = init if init is not None else load_init()
        cache = directory(init_ns["config_dir"]("codex") / "plugins/cache/odd-flow/odd-flow")
        if cache is not None:
            versions = sorted(
                (path for path in cache.iterdir() if VERSION.fullmatch(path.name) and path.is_dir()),
                key=lambda path: version_parts(path.name),
            )
            if versions:
                if codex_retained is not None:
                    codex_retained.extend(versions[:-1])
                yield versions[-1], None
    else:
        yield Path.home() / ANTIGRAVITY_PLUGIN, None


def status(runtime, state, **details):
    return {"runtime": runtime, "status": state, **details}


def unreadable(runtime, error, fallback):
    reason = str(error) if isinstance(error, CheckError) else fallback
    return status(runtime, "unreadable", reason=reason)


def compare_install(runtime, path, version, root, hashes):
    try:
        install = directory(path)
        if install is None:
            return status(runtime, "not installed")
        installed_version = version if version is not None else manifest_version(install, runtime)
        expected_version = manifest_version(root, runtime)
        differing = shipped_tree_files(install, allow_missing=True).difference(hashes)
        for relative, expected in hashes.items():
            try:
                actual = hashlib.sha256(shipped_file(install, relative).read_bytes()).digest()
            except FileNotFoundError:
                actual = None
            if actual != expected:
                differing.add(relative)
        state = "in sync"
        if installed_version != expected_version:
            state = "version differs"
        elif differing:
            state = "files differ"
        return status(
            runtime, state, path=str(path), version=installed_version,
            expected_version=expected_version, files_differ=sorted(differing),
        )
    except (CheckError, OSError, RuntimeError) as error:
        return unreadable(runtime, error, "cannot read shipped files")


def sanitize_human_output(value):
    value = "".join(char for char in value if unicodedata.category(char) != "Cf")
    return HUMAN_OUTPUT_SPACE.sub(" ", value).strip()


def powershell_quoted_path(path):
    """Single-quote a path for PowerShell, doubling ASCII and curly single quotes."""
    return "'" + re.sub("['‘’‚‛]", r"\g<0>\g<0>", str(path)) + "'"


def shell_quoted_path(root):
    path = str(root)
    visible = path.replace(" ", "")
    if sanitize_human_output(visible) != visible:
        return "<odd-flow checkout path>"
    if os.name == "nt":
        return powershell_quoted_path(path)
    return shlex.quote(path)


def catalog_version(root):
    try:
        data = json.loads(shipped_file(root, "orca-catalog.json").read_bytes())
        plugin, = data["plugins"]
        # Publishing places the newest release first.
        release = plugin["releases"][0]
        version = release["version"]
        version_parts(version, orca=True)
    except (CheckError, OSError, ValueError, TypeError, KeyError, IndexError, RuntimeError):
        raise CheckError("cannot read newest release from orca-catalog.json") from None
    commit = release.get("commit")
    return version, commit if isinstance(commit, str) and commit else None


def check_orca(root):
    try:
        entries = [entry for entry in list_plugins("orca")
                   if entry["pluginKey"].endswith(ORCA_PLUGIN_SUFFIX)]
    except CheckError as error:
        yield unreadable("orca", error, "cannot read Orca plugin state")
        return
    if not entries:
        yield status("orca", "not installed")
        return
    for entry in entries:
        source = entry.get("source")
        source = source if isinstance(source, dict) else {}
        kind = source.get("kind")
        folder = not isinstance(kind, str) or kind in ("", "local-path")
        details = {"plugin_key": entry["pluginKey"], "source": "folder" if folder else "catalog"}
        commit = source.get("resolvedCommit")
        if isinstance(commit, str) and commit:
            details["source_commit"] = commit
        version, plugin_status = entry.get("version"), entry.get("status")
        if isinstance(plugin_status, str) and re.fullmatch(r"[a-z-]+", plugin_status):
            details["plugin_status"] = plugin_status
            error = entry.get("error")
            if plugin_status != "running" and isinstance(error, str):
                error = OUTPUT_SPACE.sub(" ", error).strip()
                if error:
                    details["plugin_error"] = error
        try:
            version_parts(version, orca=True)
            details["version"] = version
            if "plugin_status" not in details:
                raise CheckError("invalid Orca plugin status")
            if folder:
                expected = manifest_version(root, "orca")
            else:
                expected, expected_commit = catalog_version(root)
                if expected_commit is not None:
                    details["expected_commit"] = expected_commit
            state = "in sync" if version == expected else "version differs"
            if state == "in sync" and "expected_commit" in details and "source_commit" in details:
                if details["source_commit"] != details["expected_commit"]:
                    state = "commit differs"
            yield status("orca", state, expected_version=expected, **details)
        except CheckError as error:
            yield {**unreadable("orca", error, "cannot read Orca plugin state"), **details}


def count_session_state():
    try:
        helpers = runpy.run_path(Path(__file__).with_name("profile.py"))
        files = helpers["list_session_state"](helpers["discover_plugin_data_dirs"]())
        return {category: len(paths) for category, paths in files.items()}
    except Exception:
        # State diagnostics must not prevent the install report or change its exit code.
        return {"status": "unreadable", "reason": "cannot scan session state directories"}


def probe_cli_version(cli):
    resolved = shutil.which(cli)
    if resolved is None:
        return None, {"status": "not installed"}
    target = resolved if os.name == "nt" else cli
    try:
        result = subprocess.run(
            [target, "--version"],
            capture_output=True,
            stdin=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=True,
            timeout=CLI_PROBE_TIMEOUT_SECS,
        )
    except subprocess.TimeoutExpired as error:
        return None, {"status": "unreadable", "reason": f"version check timed out (limit: {error.timeout}s)"}
    except (OSError, subprocess.CalledProcessError):
        return None, {"status": "unreadable", "reason": "cannot read version"}
    for token in (result.stdout or "").split():
        if ORCA_VERSION.fullmatch(token):
            return resolved, {"status": "installed", "version": token}
    return None, {"status": "unreadable", "reason": "invalid version output"}


def probe_hc_core(resolved):
    if os.name != "nt":
        # On Unix, `hc server status` auto-starts a stopped core, so keep it unread.
        return {"core": "unknown", "core_reason": "not checked on this platform"}
    try:
        result = subprocess.run(
            [resolved, "server", "status", "--json"],
            capture_output=True,
            stdin=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=CLI_PROBE_TIMEOUT_SECS,
        )
    except subprocess.TimeoutExpired as error:
        return {"core": "unknown", "core_reason": f"timed out (limit: {error.timeout}s)"}
    except OSError:
        return {"core": "unknown", "core_reason": "cannot read core status"}
    if result.returncode != 0:
        return {"core": "stopped"}
    try:
        data = json.loads(result.stdout)
    except (ValueError, TypeError):
        return {"core": "unknown", "core_reason": "cannot read core status"}
    if not isinstance(data, dict):
        return {"core": "unknown", "core_reason": "cannot read core status"}
    if data.get("running") is False:
        return {"core": "stopped"}
    if data.get("running") is True or "pid" in data or "core" in data or "version" in data:
        return {"core": "running"}
    return {"core": "unknown", "core_reason": "cannot read core status"}


def check_hc():
    try:
        resolved, info = probe_cli_version("hc")
        if info["status"] != "installed":
            return info
        return {**info, **probe_hc_core(resolved)}
    except Exception:
        # Host diagnostics must not prevent the install report or change its exit code.
        return {"status": "unreadable", "reason": "cannot probe hc"}


def check_herdr_app():
    try:
        _, info = probe_cli_version("herdr-app")
        return info
    except Exception:
        return {"status": "unreadable", "reason": "cannot probe herdr-app"}


def t3_link_command(plugin):
    install = Path.home() / ANTIGRAVITY_PLUGIN
    if os.name == "nt":
        # Directory junctions link without admin privileges on Windows, where Git Bash ln -s copies.
        return (
            f"New-Item -ItemType Directory -Force -Path {powershell_quoted_path(plugin.parent)} | Out-Null; "
            f"New-Item -ItemType Junction -Path {powershell_quoted_path(plugin)} "
            f"-Target {powershell_quoted_path(install)}"
        )
    mkdir = shlex.join(["mkdir", "-p", str(plugin.parent)])
    link = shlex.join(["ln", "-s", str(install), str(plugin)])
    return f"{mkdir} && {link}"


def is_t3_link(path):
    if os.path.islink(path):
        return True
    isjunction = getattr(os.path, "isjunction", None)
    if isjunction is not None:
        return isjunction(path)
    if os.name == "nt":
        return getattr(os.lstat(path), "st_reparse_tag", 0) == getattr(
            stat, "IO_REPARSE_TAG_MOUNT_POINT", 0xA0000003
        )
    return False


def same_path(left, right):
    try:
        return os.path.samefile(left, right)
    except OSError:
        return False


def t3_antigravity_profile(profile):
    """Return the odd-flow link state of one T3 Code Antigravity profile."""
    plugin = profile / "config/plugins/odd-flow"
    row = {"path": str(plugin)}
    if not os.path.lexists(plugin):
        return {**row, "status": "missing", "command": t3_link_command(plugin)}
    if not plugin.exists():
        return {**row, "status": "broken", "reason": "dangling link"}
    if not is_t3_link(plugin) and not same_path(plugin, Path.home() / ANTIGRAVITY_PLUGIN):
        return {**row, "status": "broken", "reason": "not a link", "command": t3_link_command(plugin)}
    if not (plugin / "hooks.json").is_file():
        return {**row, "status": "broken", "reason": "no hooks.json"}
    return {**row, "status": "linked"}


def check_t3_antigravity(warnings):
    try:
        profiles = Path.home() / ".t3/userdata/providers/antigravity"
        if not profiles.exists():
            return []
        rows = [t3_antigravity_profile(path) for path in sorted(profiles.iterdir()) if path.is_dir()]
    except (OSError, RuntimeError):
        # Host diagnostics must not prevent the install report or change its exit code.
        return {"status": "unreadable", "reason": "cannot read T3 Code profiles"}
    for row in rows:
        action = "run in PowerShell" if os.name == "nt" else "run"
        if row["status"] == "missing":
            warnings.append(f"{T3_LABEL}: odd-flow is not linked, so its hooks and skill do not load there; "
                            f'{action}: {row["command"]}')
        elif row["status"] == "broken":
            warning = f'{T3_LABEL}: odd-flow link is broken ({row["reason"]}) [{row["path"]}]'
            if "command" in row:
                warning += (
                    f'; remove that copy or move it out of config/plugins first, '
                    f'then {action}: {row["command"]}'
                )
            warnings.append(warning)
    return rows


def print_t3_antigravity(rows):
    if isinstance(rows, dict):
        print(f'{T3_LABEL}s: unreadable ({sanitize_human_output(rows["reason"])})')
        return
    for row in rows:
        reason = f' ({row["reason"]})' if "reason" in row else ""
        print(f'{T3_LABEL}: {row["status"]}{reason} [{sanitize_human_output(row["path"])}]')


def resolve_persistent_mode(init):
    """Return (mode, source) that init would resolve without session-only overrides."""
    profile = runpy.run_path(init["PROFILE_SCRIPT"])
    session_vars = (var for var, _ in profile["SESSION_VARS"])
    saved = dict(os.environ)
    try:
        # resolve_mode runs profile.py in a child process that inherits this environment.
        for var in (profile["MODE_ENV"], "ODD_PROFILE", *session_vars):
            os.environ.pop(var, None)
        return init["resolve_mode"](None)
    finally:
        os.environ.update(saved)


def check_init_blocks(warnings):
    try:
        init = load_init()
        mode, source, profile_source = init["resolve_mode_state"](None)
    except Exception:
        # Init-block diagnostics must not prevent the install report or change its exit code.
        return {"status": "unreadable", "reason": "cannot resolve orchestrator mode"}
    try:
        blocks = {name: init["rendered_block"](name).rstrip("\n") for name in init["CORE_BLOCKS"]}
    except (OSError, UnicodeError):
        return {"status": "unreadable", "reason": "cannot read checkout core blocks"}

    session = {}
    if init["is_session_only"](source, profile_source):
        session = {"session_only": True, "session_mode": mode, "session_mode_source": source}
        try:
            mode, source = resolve_persistent_mode(init)
        except Exception:
            mode = None
            session["persistent_mode_error"] = "cannot resolve persistent orchestrator mode"

    rows = []
    init_script = Path(__file__).resolve().with_name("init.py")
    for runtime in init["TARGETS"]:
        rerun = shlex.join(["python3", str(init_script), "plan", "--runtime", runtime])
        reason = None
        try:
            path = Path(init["target_path"](runtime, None))
            current = init["read_current"](path)
        except init["SymlinkError"]:
            reason = "instructions file is a symlink"
        except init["InitError"]:
            reason = "instructions file is not a regular file"
        except (OSError, UnicodeError, RuntimeError):
            reason = "cannot read instructions file"
        else:
            try:
                match = init["existing_block"](current)
            except init["InitError"] as error:
                reason = str(error)
        if reason is not None:
            rows.append(status(runtime, "unreadable", reason=reason))
            advice = "fix the file" if session else f"fix the file, then re-run /odd-flow init: {rerun}"
            warnings.append(f"{LABELS[runtime]} init block: unreadable ({reason}); {advice}")
            continue
        if match is None:
            rows.append(status(runtime, "not installed"))
            continue
        installed = next(
            (name for name, block in blocks.items()
             if match[0].replace("\r\n", "\n").rstrip("\n") == block),
            "unknown",
        )
        details = {"path": str(path), "installed_mode": installed}
        if mode is None:
            rows.append(status(runtime, "installed", **details))
            continue
        if installed == mode:
            rows.append(status(runtime, "in sync", **details))
            continue
        baseline = "persistent" if session else "resolved"
        if installed == "unknown":
            state = "block differs"
            problem = f"matches no mode asset, and the {baseline} mode is {mode}"
        else:
            state = "mode differs"
            problem = f"installed for {installed} mode, but the {baseline} mode is {mode}"
        rows.append(status(runtime, state, expected_mode=mode, **details))
        advice = (f'the current {session["session_mode"]} mode is session-only' if session
                  else f"re-run /odd-flow init: {rerun}")
        warnings.append(f"{LABELS[runtime]} init block: {problem}; {advice}")
    expected = {} if mode is None else {"expected_mode": mode, "mode_source": source}
    return {**expected, **session, "runtimes": rows}


def print_init_blocks(blocks):
    if blocks.get("status") == "unreadable":
        print(f'Init blocks: unreadable ({sanitize_human_output(blocks["reason"])})')
        return
    rows = [row for row in blocks["runtimes"] if row["status"] != "not installed"]
    print("Init blocks:" if rows else "Init blocks: none installed")
    if blocks.get("session_only"):
        line = (f'  Current mode: {blocks["session_mode"]} '
                f'({sanitize_human_output(blocks["session_mode_source"])}) is session-only')
        if "persistent_mode_error" in blocks:
            line += "; persistent mode could not be resolved"
        elif "expected_mode" in blocks:
            line += (f'; comparing against persistent mode: {sanitize_human_output(blocks["expected_mode"])} '
                     f'({sanitize_human_output(blocks["mode_source"])})')
        print(line)
    for row in rows:
        line = f'  {LABELS[row["runtime"]]}: {row["status"]}'
        if "reason" in row:
            line += f' ({sanitize_human_output(row["reason"])})'
        if "path" in row:
            line += f' [{sanitize_human_output(row["path"])}]'
        if "installed_mode" in row:
            details = [f'installed mode: {row["installed_mode"]}']
            if "expected_mode" in row:
                details.append(f'expected mode: {row["expected_mode"]}')
            line += " (" + "; ".join(details) + ")"
        print(line)


def check_claude_cache(entries, root, hashes, warnings):
    """Compare Claude Code's cached copy with the checkout when it uses a folder marketplace."""
    rows, seen = [], []
    for entry in entries:
        try:
            install_path = entry.get("installPath")
            if not isinstance(install_path, str) or not Path(install_path).is_absolute():
                continue
            cache = directory(Path(install_path))
            if cache is None or same_path(cache, entry["readFromFolder"]) or hashes is None:
                continue
            if any(same_path(cache, other) for other in seen):
                continue
            seen.append(cache)
            try:
                version = entry.get("version")
                version_parts(version)
            except CheckError:
                version = None
            row = compare_install("claude", cache, version, root, hashes)
        except (CheckError, OSError, RuntimeError) as error:
            row = unreadable("claude", error, "cannot read plugin directory")
        row.pop("runtime")
        rows.append(row)
    refresh = ("claude plugin marketplace update odd-flow; "
               "claude plugin uninstall odd-flow@odd-flow --scope user --keep-data; "
               "claude plugin install odd-flow@odd-flow --scope user")
    for row in rows:
        if row["status"] in ("version differs", "files differ"):
            warnings.append("Claude Code cache: the ODD Flow Orca panel can run a stale profile.py "
                            f"from this copy; refresh it by running, in order: {refresh}")
        elif row["status"] == "unreadable":
            warnings.append(f'Claude Code cache: unreadable ({row["reason"]}); the ODD Flow Orca panel '
                            f"may run a stale profile.py from it; check it, then refresh it by running, in order: {refresh}")
    return rows


def print_claude_cache(rows):
    for row in rows:
        if row["status"] == "unreadable":
            print(f'Claude Code cache: unreadable ({sanitize_human_output(row["reason"])})')
            continue
        line = f'Claude Code cache: {row["status"]} [{sanitize_human_output(row["path"])}]'
        details = [f'odd-flow {row["version"]}']
        if row["status"] == "version differs":
            details.append(f'checkout odd-flow {row["expected_version"]}')
        line += " (" + "; ".join(details) + ")"
        if row["files_differ"]:
            prefix = ": " if row["status"] == "files differ" else ": files differ: "
            line += prefix + ", ".join(map(sanitize_human_output, row["files_differ"]))
        print(line)


def check(root):
    report = {"schema": SCHEMA, "installs": [], "warnings": []}
    rows = report["installs"]
    try:
        hashes = checkout_hashes(root)
    except (CheckError, OSError, RuntimeError):
        hashes = None

    cache_entries = []
    codex_retained = []
    for runtime in ("claude", "codex", "antigravity"):
        start = len(rows)
        try:
            for path, version in installations(runtime, cache_entries, codex_retained):
                if hashes is None:
                    rows.append(status(runtime, "unreadable", reason="cannot read checkout files"))
                else:
                    rows.append(compare_install(runtime, path, version, root, hashes))
        except (CheckError, OSError, RuntimeError) as error:
            rows.append(unreadable(runtime, error, "cannot read plugin directory"))
        if start == len(rows):
            rows.append(status(runtime, "not installed"))
    for old_path in codex_retained:
        report["warnings"].append(
            f"Codex cache: older version {old_path.name} retained [{old_path}]"
        )

    orca = list(check_orca(root))
    if any("expected_version" in row for row in orca):
        for row in rows:
            if "version" in row and version_parts(row["version"]) < HOOKS_MIN_VERSION:
                report["warnings"].append(
                    f'{LABELS[row["runtime"]]} {row["version"]}: '
                    "the Orca tokened marker requires odd-flow hooks 0.4.0 or newer."
                )
    if sum(row.get("plugin_status", "disabled") != "disabled" for row in orca) > 1:
        report["warnings"].append(
            "More than one ODD Flow Orca plugin copy is enabled; each copy runs a worker and a prompt hook."
        )
    rows.extend(orca)
    if hashes is None:
        report["reason"] = "cannot read checkout files"
    report["session_state"] = count_session_state()
    report["hc"] = check_hc()
    report["herdr_app"] = check_herdr_app()
    if t3_antigravity := check_t3_antigravity(report["warnings"]):
        report["t3_antigravity"] = t3_antigravity
    report["init_blocks"] = check_init_blocks(report["warnings"])
    if claude_cache := check_claude_cache(cache_entries, root, hashes, report["warnings"]):
        report["claude_cache"] = claude_cache
    return report


def format_hc_core(hc):
    core = hc.get("core")
    if core == "unknown":
        reason = hc.get("core_reason", "cannot read core status")
        if reason == "not checked on this platform":
            return "core: not checked"
        return f"core: unknown, {sanitize_human_output(reason)}"
    return f"core: {sanitize_human_output(core)}"


def format_host_cli(label, entry, detail=None):
    status_value = entry.get("status")
    if status_value == "not installed":
        return f"{label}: not installed"
    if status_value == "unreadable":
        return f'{label}: unreadable ({sanitize_human_output(entry["reason"])})'
    text = f'{label}: {sanitize_human_output(entry["version"])}'
    return f"{text} ({detail})" if detail else text


def print_report(report, root):
    for row in report["installs"]:
        label = LABELS[row["runtime"]]
        name = f'{label} [{sanitize_human_output(row["plugin_key"])}]' if "plugin_key" in row else label
        line = f'{name}: {row["status"]}'
        if "reason" in row:
            line += f' ({sanitize_human_output(row["reason"])})'
        if "path" in row:
            line += f' [{sanitize_human_output(row["path"])}]'
        details = []
        if "version" in row:
            component = label if row["runtime"] == "orca" else "odd-flow"
            details.append(f'{component} {row["version"]}')
            if "expected_version" in row and row["version"] != row["expected_version"]:
                baseline = "catalog" if row.get("source") == "catalog" else "checkout"
                details.append(f'{baseline} {component} {row["expected_version"]}')
        if "plugin_status" in row:
            details.append(f'Orca status: {row["plugin_status"]}')
        if "source" in row:
            details.append(f'source: {row["source"]}')
        if (row.get("source") == "catalog" and "expected_version" in row
                and ("source_commit" not in row or "expected_commit" not in row)):
            details.append("commit: unknown")
        elif "source_commit" in row:
            details.append(f'commit: {sanitize_human_output(row["source_commit"])}')
        if row["status"] == "commit differs":
            details.append(f'catalog commit: {sanitize_human_output(row["expected_commit"])}')
        if "plugin_error" in row:
            error = sanitize_human_output(row["plugin_error"])
            if len(error) > 200:
                error = error[:200] + "..."
            if error:
                details.append(error)
        if details:
            line += " (" + "; ".join(details) + ")"
        if row.get("files_differ"):
            prefix = ": " if row["status"] == "files differ" else ": files differ: "
            line += prefix + ", ".join(map(sanitize_human_output, row["files_differ"]))
        print(line)
        if (row["runtime"] == "antigravity" and row["status"] in ("version differs", "files differ", "unreadable")
                and row.get("reason") != "cannot read checkout files"):
            print(f'Hint: to reinstall for Antigravity, run `agy plugin install {shell_quoted_path(root)}`. '
                  r"On Windows, close Antigravity sessions and editors that have %USERPROFILE%\.gemini open first. "
                  'If the rename fails with "Access is denied", the folder may still be in use.')
    if "reason" in report:
        print(f'Checkout: unreadable ({sanitize_human_output(report["reason"])})')
    print_init_blocks(report["init_blocks"])
    if "claude_cache" in report:
        print_claude_cache(report["claude_cache"])
    for warning in report["warnings"]:
        source, sep, message = warning.partition(": ")
        label, _, version = source.rpartition(" ")
        if sep and VERSION.fullmatch(version):
            warning = f"{label} (odd-flow {version}): {message}"
        print(f"Warning: {sanitize_human_output(warning)}")
    print("Compared: files under skills/, scripts/, and hooks/ in both trees, hooks.json, "
          "and runtime manifests. Other files (including .git, untracked extras outside "
          "shipped paths, Python bytecode, and .DS_Store) are ignored. "
          "Orca reports its listed version, state, and any error for a non-running plugin.")
    state = report["session_state"]
    if state.get("status") == "unreadable":
        print(f'Session state: unreadable ({sanitize_human_output(state["reason"])})')
    else:
        print(f'Session state: {state["session_bindings"]} session binding(s), '
              f'{state["prompt_sessions"]} prompt-hook record(s), '
              f'{state["session_modes"]} mode-notice record(s)')
    hc = report["hc"]
    hc_detail = format_hc_core(hc) if hc.get("status") == "installed" else None
    print(f'{format_host_cli("hc", hc, hc_detail)}; {format_host_cli("herdr-app", report["herdr_app"])}')
    if "t3_antigravity" in report:
        print_t3_antigravity(report["t3_antigravity"])


def main():
    runpy.run_path(Path(__file__).with_name("profile.py"))["configure_cli_output"]()
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--json", action="store_true", help="print one JSON report")
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[3]
    report = check(root)
    if args.json:
        print(json.dumps(report))
    else:
        print_report(report, root)
    states = {row["status"] for row in report["installs"]}
    if "unreadable" in states or "reason" in report:
        return 3
    return int(bool({"version differs", "files differ", "commit differs"} & states))


if __name__ == "__main__":
    raise SystemExit(main())
