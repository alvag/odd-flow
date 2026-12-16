#!/usr/bin/env python3
"""Launch and release odd-flow role workers on herdr-core (hc)."""

import argparse
import glob
from itertools import combinations, product
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace

# Isolated mode omits the script directory. Always import sibling odd-flow scripts.
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
import pane
import profile
import surface


NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$", re.ASCII)
HC_TIMEOUT_SECS = 30
HC_EXIT_FINISHED = 11
DEFAULT_MAX_TAB_PANES = 4
MAX_OVERFLOW_TABS = 16
MAX_TAB_PANES_ENV = "ODD_FLOW_HC_MAX_TAB_PANES"
HERDR_APP_CLI_ENV = "HERDR_APP_CLI_COMMAND"
HERDR_APP_TIMEOUT_SECS = 5
HERDR_APP_KEEP_RETRY_SECS = 2
HERDR_APP_KEEP_POLL_SECS = 0.1
GIT_TOPLEVEL_TIMEOUT_SECS = 10
MANIFEST_KEYS = ("spec_file", "name", "role", "cwd", "report_file", "hidden", "fallback")
ORPHAN_HINT = "; check hc ls --all for an orphan terminal before retrying"
HC_PARENT_REASONS = {
    "unset": "HC_TERMINAL_ID is unset",
    "malformed": "HC_TERMINAL_ID is malformed",
    "missing": "hc CLI is missing",
    "exec_error": "failed to execute hc CLI",
    "timeout": "hc get timed out",
    "exit_error": "hc get exited non-zero",
    "invalid": "hc get returned an invalid response",
    "finished": "hc terminal is already finished",
}


def is_inside_dir(path, directory):
    real_path = os.path.realpath(path)
    real_dir = os.path.realpath(directory)
    try:
        return os.path.commonpath([real_dir, real_path]) == real_dir
    except ValueError:
        return False


def build_prompt(base_role, spec_file, report_file):
    return (
        f"# Role: {base_role}\n\n"
        f"Read {spec_file} and follow it completely.\n"
        f"Write your full final report in the role's Return format to {report_file} using your file tool (never heredocs).\n"
        f"If you need an answer mid-turn (ambiguity, missing edit surface, or a decision), write `status: interaction_required` and `question:` (a closed set of options with labels and descriptions) to {report_file} and end your turn.\n"
        f"Do not run `orca orchestration`, `hc send`, or interactive ask tools; end your turn normally once {report_file} is written."
    )


_TOML_MCP_SERVERS = r"""(?:"mcp_servers"|'mcp_servers'|mcp_servers)[ \t]*\.[ \t]*(?:"engram"|'engram'|engram)"""
CODEX_MCP_ENGRAM_TABLE = re.compile(
    r"^[ \t]*\[[ \t]*" + _TOML_MCP_SERVERS + r"(?:[ \t]*\.[^\r\n#\]]*)?[ \t]*\][ \t]*(?:#[^\r\n]*)?\r?$",
    re.MULTILINE,
)
CODEX_MCP_ENGRAM_KEY = re.compile(
    r"^[ \t]*" + _TOML_MCP_SERVERS + r"(?:[ \t]*\.[^\r\n#=]*)?[ \t]*=", re.MULTILINE
)
TOML_TABLE_START = re.compile(r"^[ \t]*\[", re.MULTILINE)


def _toml_declares_mcp_engram(text):
    if CODEX_MCP_ENGRAM_TABLE.search(text):
        return True
    # A dotted key only lands in mcp_servers at the top level, before the first table header.
    first_table = TOML_TABLE_START.search(text)
    return bool(CODEX_MCP_ENGRAM_KEY.search(text if first_table is None else text[: first_table.start()]))


def codex_mcp_engram_configured(cwd):
    """Report whether a Codex config file Codex loads for cwd declares an engram MCP server.

    Overriding mcp_servers.engram.enabled when no such server exists makes Codex reject
    the incomplete server entry, so the override is added only when one is declared.
    """
    codex_home = os.environ.get("CODEX_HOME", "").strip()
    candidates = [
        Path(os.path.abspath(codex_home)) / "config.toml" if codex_home else Path.home() / ".codex" / "config.toml"
    ]
    # Codex loads .codex/config.toml from cwd up to the project root (the nearest ancestor with .git).
    real_cwd = Path(os.path.realpath(cwd))
    for directory in (real_cwd, *real_cwd.parents):
        candidates.append(directory / ".codex" / "config.toml")
        if os.path.lexists(directory / ".git"):
            break
    else:
        candidates[1:] = [real_cwd / ".codex" / "config.toml"]

    for config_path in candidates:
        try:
            text = config_path.read_text(encoding="utf-8")
        except (OSError, ValueError):
            continue
        if _toml_declares_mcp_engram(text):
            return True
    return False


def build_child_argv(agent, model, effort, prompt, mcp_engram=False):
    if agent == "antigravity":
        return (
            ["agy"]
            + (["--model", model] if model else [])
            + (["--effort", effort] if effort else [])
            + ["-i", prompt]
        )
    if agent == "claude":
        return (
            ["claude"]
            + (["--model", model] if model else [])
            + (["--effort", effort] if effort else [])
            + ["--settings", str(profile.CLAUDE_WORKER_SETTINGS), prompt]
        )
    if agent == "codex":
        return (
            ["codex", "--no-daemon"]
            + (["-m", model] if model else [])
            + (["-c", f"model_reasoning_effort={effort}"] if effort else [])
            + ["-c", "check_for_update_on_startup=false", "-c", "plugins.engram@engram.enabled=false"]
            + (["-c", "mcp_servers.engram.enabled=false"] if mcp_engram else [])
            + [prompt]
        )
    if agent == "pi":
        return (
            ["pi"]
            + (["--model", model] if model else [])
            + (["--thinking", effort] if effort else [])
            + [prompt]
        )
    if model or effort:
        raise profile.ProfileError(f"unsupported hc agent '{agent}' with model/effort")
    return [agent, prompt]


def _run(argv, timeout, env=None):
    return subprocess.run(
        argv,
        stdin=subprocess.DEVNULL,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def _detail(proc):
    return proc.stderr.strip() or proc.stdout.strip() or f"exit status {proc.returncode}"


def run_hc(hc_cmd, *args):
    try:
        return _run([*hc_cmd, *args], HC_TIMEOUT_SECS)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"hc {args[0]} timed out (limit: {exc.timeout}s)") from exc
    except OSError as exc:
        raise RuntimeError(f"hc {args[0]} failed: {exc}") from exc


def hc_ls(hc_cmd, *label_filters):
    """Return the terminals listed by hc ls, optionally restricted to the given labels."""
    args = ["ls", "--json"]
    for label in label_filters:
        args += ["--label", label]
    proc = run_hc(hc_cmd, *args)
    if proc.returncode != 0:
        raise RuntimeError(f"hc ls failed (exit {proc.returncode}): {_detail(proc)}")
    try:
        terminals = json.loads(proc.stdout)["terminals"]
    except (ValueError, KeyError, TypeError) as exc:
        raise RuntimeError(f"hc ls returned an invalid response: {exc}") from exc
    if not isinstance(terminals, list):
        raise RuntimeError("hc ls returned an invalid response: 'terminals' is not a list")
    return terminals


def herdr_app_command():
    """Command argv prefix for herdr-app, or None when disabled or missing."""
    if HERDR_APP_CLI_ENV in os.environ:
        value = os.environ[HERDR_APP_CLI_ENV]
        # POSIX splitting would eat the backslashes of a Windows path.
        if os.name == "nt":
            return [value.strip()] if value.strip() else None
        return shlex.split(value) or None
    found = shutil.which("herdr-app")
    return [found] if found else None


class HerdrAppPlacer:
    """Stack parent-tab workers right-then-down via herdr-app when that tab is active."""

    # Everything a malformed or failing herdr-app reply can raise.
    ERRORS = (RuntimeError, ValueError, LookupError, TypeError)

    def __init__(self, hc_cmd, tid, parent_space, parent_tab):
        self.hc_cmd = hc_cmd
        self.tid = tid
        self.parent_space = parent_space
        self.parent_tab = parent_tab
        self.herdr_cmd = herdr_app_command()
        self.stack = None
        self.orig_pane = None

    def _app(self, *args):
        try:
            proc = _run([*self.herdr_cmd, *args], HERDR_APP_TIMEOUT_SECS)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise RuntimeError(f"herdr-app {args[0]} failed: {exc}") from exc
        if proc.returncode != 0:
            raise RuntimeError(f"herdr-app {' '.join(args[:2])} failed: {_detail(proc)}")
        return proc.stdout

    def _focused_pane(self):
        """Pane focused in the parent's tab, or None when the user is elsewhere."""
        status = json.loads(self._app("status"))
        if (status["space"], status["tab"]) != (self.parent_space, self.parent_tab):
            return None
        pane_id = status["focused_pane"]
        return pane_id.strip() or None if isinstance(pane_id, str) else None

    def _stack_below_parent(self):
        """Terminals already beside the parent in its tab, bottom-most last."""
        for space in json.loads(self._app("ls"))["spaces"]:
            if space["id"] != self.parent_space:
                continue
            for tab in space["tabs"]:
                if tab["id"] == self.parent_tab:
                    return [t["terminal"] for t in tab["terminals"] if t["terminal"] != self.tid]
        raise RuntimeError("parent tab not found in herdr-app ls")

    def begin(self, placement):
        """Return True when the next worker is placed by herdr-app instead of hc labels."""
        visible, space, tab, layout_warning = placement
        if (
            self.herdr_cmd is None
            or not visible
            or layout_warning is not None
            or not tab
            or (space, tab) != (self.parent_space, self.parent_tab)
        ):
            return False
        try:
            focused = self._focused_pane()
            if focused is None:
                return False
            if self.stack is None:
                self.stack = self._stack_below_parent()
        except self.ERRORS:
            return False
        if self.orig_pane is None:
            self.orig_pane = focused
        return True

    def _restore_focus(self):
        """Restore the original pane; return a warning when the restore itself fails."""
        # Skipped when the status read fails or the user already left the parent tab.
        try:
            if self._focused_pane() is None:
                return None
        except self.ERRORS:
            return None
        try:
            self._app("do", "pane.focus", "--pane", self.orig_pane)
        except RuntimeError as exc:
            return str(exc)
        return None

    def _fallback_hc_label(self, result, warning):
        try:
            proc = run_hc(
                self.hc_cmd,
                "label", "--json", "--", result["terminal"],
                f"herdr.space={self.parent_space}", f"herdr.tab={self.parent_tab}",
            )
            if proc.returncode != 0:
                raise RuntimeError(f"hc label failed (exit {proc.returncode}): {_detail(proc)}")
        except RuntimeError as exc:
            result.update(visible=False, space=None, tab=None, layout_warning=f"{warning}; {exc}")
        else:
            result["layout_warning"] = warning

    def place(self, result):
        address = result["terminal"]
        anchor = self.stack[-1] if self.stack else self.tid
        direction = "down" if self.stack else "right"
        deadline = time.monotonic() + HERDR_APP_KEEP_RETRY_SECS
        try:
            self._app("do", "pane.focus", "--terminal", anchor)
            while True:
                try:
                    self._app("do", "terminal.keep", "--terminal", address, "--place", direction)
                    break
                except RuntimeError as exc:
                    # A fresh terminal is not registered with herdr-app for a moment.
                    if "no running terminal" not in str(exc) or time.monotonic() >= deadline:
                        raise
                    time.sleep(HERDR_APP_KEEP_POLL_SECS)
        except RuntimeError as exc:
            restore_warning = self._restore_focus()
            self._fallback_hc_label(result, "; ".join(filter(None, (str(exc), restore_warning))))
            return
        restore_warning = self._restore_focus()
        if restore_warning:
            result["layout_warning"] = restore_warning
        self.stack.append(address)


def resolve_max_tab_panes(cli_value):
    if cli_value is not None:
        source, raw = "--max-tab-panes", cli_value.strip()
    else:
        source, raw = MAX_TAB_PANES_ENV, os.environ.get(MAX_TAB_PANES_ENV, "").strip()
        if not raw:
            return DEFAULT_MAX_TAB_PANES
    if not re.fullmatch(r"\d+", raw) or int(raw) < 1:
        raise profile.ProfileError(f"{source} must be a positive integer (>= 1), got {raw!r}")
    return int(raw)


def prepare_worker(entry, profiles):
    name = entry["name"]
    if not NAME_RE.fullmatch(name):
        raise profile.ProfileError(
            f"invalid worker --name {name!r} (must match ^[a-z0-9][a-z0-9_-]{{0,31}}$)"
        )

    spec_file = entry["spec_file"]
    report_file = entry["report_file"]
    abs_cwd = os.path.abspath(entry["cwd"] if entry["cwd"] is not None else os.getcwd())
    abs_spec_file = os.path.abspath(spec_file)

    abs_report_file = None
    if report_file is not None:
        if not report_file.strip():
            raise profile.ProfileError("--report-file must not be empty")
        abs_report_file = os.path.abspath(report_file)
        if is_inside_dir(abs_report_file, abs_cwd):
            raise profile.ProfileError(
                f"--report-file {report_file!r} must be outside --cwd {abs_cwd!r}"
            )
        if os.path.lexists(abs_report_file):
            raise profile.ProfileError(
                f"--report-file {report_file!r} already exists; a fresh per-turn path is required"
            )

    role_name = pane.resolve_open_role(SimpleNamespace(role=entry["role"], spec_file=spec_file))
    base_role = pane.role_base(role_name)

    try:
        spec_text = Path(abs_spec_file).read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise profile.ProfileError(f"cannot read spec file {spec_file!r}: {exc}") from exc

    is_writer = base_role == "write" or surface.is_writer(spec_text)
    surface_entries = []
    if is_writer:
        try:
            surface_entries = surface.check(spec_text)
        except surface.SurfaceError as exc:
            raise profile.ProfileError(str(exc)) from exc

    resolved = profile.resolve_role(profiles, role_name, use_fallback=bool(entry.get("fallback")), _hc_tid=None)
    if not resolved.get("configured", True):
        raise profile.ProfileError(
            f"role '{role_name}' is not configured in profile '{resolved['profile'] or 'none'}'"
        )

    agent = resolved["agent"]
    model = resolved["model"]
    effort = resolved["effort"]
    # Validate agent/model/effort compatibility before probing hc or creating directories.
    build_child_argv(agent, model, effort, "")

    return {
        "name": name,
        "abs_cwd": abs_cwd,
        "abs_spec_file": abs_spec_file,
        "abs_report_file": abs_report_file,
        "hidden": bool(entry["hidden"]),
        "role_name": role_name,
        "base_role": base_role,
        "is_writer": is_writer,
        "surface_entries": surface_entries,
        "agent": agent,
        "model": model,
        "effort": effort,
        "mcp_engram": agent == "codex" and codex_mcp_engram_configured(abs_cwd),
        "notice": resolved["notice"],
        "used_fallback": bool(resolved.get("used_fallback")),
    }


def resolve_parent_context():
    tid, reason, info = profile.hc_status()
    if tid is None:
        detail = HC_PARENT_REASONS.get(reason, reason)
        raise RuntimeError(f"no active hc parent terminal ({reason}: {detail})")
    hc_cmd = profile.hc_command()
    if hc_cmd is None:
        raise RuntimeError("hc CLI is missing")
    labels = info.get("labels") if isinstance(info, dict) else None
    labels = labels if isinstance(labels, dict) else {}
    parent_space = str(labels.get("herdr.space") or "").strip() or None
    parent_tab = str(labels.get("herdr.tab") or "").strip() or None
    return tid, hc_cmd, parent_space, parent_tab


def allocate_report_files(workers, tid):
    for worker in workers:
        if worker["abs_report_file"] is not None:
            continue
        report_name = f"{worker['name']}-{secrets.token_hex(4)}-report.md"
        abs_report_file = os.path.abspath(
            os.path.join(tempfile.gettempdir(), "odd-flow", f"hc-{tid}", report_name)
        )
        if is_inside_dir(abs_report_file, worker["abs_cwd"]):
            raise profile.ProfileError(
                f"allocated report file {abs_report_file!r} is inside --cwd {worker['abs_cwd']!r}; pass --report-file outside --cwd"
            )
        worker["abs_report_file"] = abs_report_file


class TabLayoutPlanner:
    """Assign herdr.space and herdr.tab labels within a configurable per-tab pane cap."""

    def __init__(self, hc_cmd, tid, parent_space, parent_tab, max_tab_panes):
        self.hc_cmd = hc_cmd
        self.tid = tid
        self.parent_space = parent_space
        self.parent_tab = parent_tab
        self.max_tab_panes = max_tab_panes
        self.tab_counts = {}
        self.probe_error = None

    def _count(self, tab, *, floor_one=False):
        if tab not in self.tab_counts:
            terminals = hc_ls(
                self.hc_cmd, f"herdr.space={self.parent_space}", f"herdr.tab={tab}"
            )
            self.tab_counts[tab] = max(1, len(terminals)) if floor_one else len(terminals)
        return self.tab_counts[tab]

    def assign(self, hidden):
        if hidden or not self.parent_space:
            return False, None, None, None
        if not self.parent_tab:
            return True, self.parent_space, None, None
        if self.probe_error is not None:
            return True, self.parent_space, self.parent_tab, self.probe_error

        try:
            candidates = [self.parent_tab] + [
                f"odd-workers-{self.tid}-{idx}" for idx in range(1, MAX_OVERFLOW_TABS + 1)
            ]
            for tab in candidates:
                if self._count(tab, floor_one=tab == self.parent_tab) < self.max_tab_panes:
                    self.tab_counts[tab] += 1
                    return True, self.parent_space, tab, None
        except RuntimeError as exc:
            self.probe_error = str(exc)
            return True, self.parent_space, self.parent_tab, self.probe_error

        warning = (
            f"all {MAX_OVERFLOW_TABS} overflow tabs reached max_tab_panes={self.max_tab_panes}; "
            "omitted herdr.tab to open a new tab"
        )
        return True, self.parent_space, None, warning


def spawn_worker(worker, hc_cmd, tid, placement, placer):
    use_herdr_app = placer.begin(placement)
    visible, space, tab, layout_warning = placement
    abs_report_file = worker["abs_report_file"]
    os.makedirs(os.path.dirname(abs_report_file), exist_ok=True)

    prompt = build_prompt(worker["base_role"], worker["abs_spec_file"], abs_report_file)
    child_argv = build_child_argv(
        worker["agent"], worker["model"], worker["effort"], prompt, mcp_engram=worker["mcp_engram"]
    )

    run_args = ["run", "--bg", "--json", "--name", worker["name"], "--cwd", worker["abs_cwd"]]
    if visible and not use_herdr_app:
        run_args += ["--label", f"herdr.space={space}"]
        if tab:
            run_args += ["--label", f"herdr.tab={tab}"]

    try:
        proc = run_hc(hc_cmd, *run_args, "--", *child_argv)
        if proc.returncode != 0:
            raise RuntimeError(f"hc run failed (exit {proc.returncode}): {_detail(proc)}")
        address = json.loads(proc.stdout)["address"].strip()
    except (ValueError, LookupError, AttributeError, TypeError) as exc:
        raise RuntimeError(f"hc run returned an invalid response: {exc}{ORPHAN_HINT}") from exc
    if not address:
        raise RuntimeError(f"hc run returned an empty address{ORPHAN_HINT}")

    result = {
        "terminal": address,
        "name": worker["name"],
        "parent": tid,
        "role": worker["role_name"],
        "agent": worker["agent"],
        "model": worker["model"],
        "effort": worker["effort"],
        "notice": worker["notice"],
        "spec_file": worker["abs_spec_file"],
        "report_file": abs_report_file,
        "visible": visible,
        "space": space,
        "tab": tab,
        "argv": child_argv,
    }
    if worker["used_fallback"]:
        result["used_fallback"] = True
    if layout_warning:
        result["layout_warning"] = layout_warning
    if use_herdr_app:
        placer.place(result)
    return result


def print_worker_text(result):
    print(result["notice"])
    print(
        f"terminal: {result['terminal']} "
        f"(name: {result['name']}, visible: {'yes' if result['visible'] else 'no'})"
    )
    if result.get("layout_warning"):
        print(f"layout_warning: {result['layout_warning']}")
    print(f"report_file: {result['report_file']}")


def load_manifest(manifest_path, default_cwd, default_hidden):
    try:
        doc = json.loads(Path(manifest_path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise profile.ProfileError(f"cannot read manifest {manifest_path!r}: {exc}") from exc

    items = doc.get("workers") if isinstance(doc, dict) else doc
    if not isinstance(items, list) or not items:
        raise profile.ProfileError(f"manifest {manifest_path!r} must contain a non-empty worker list")

    entries = []
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            raise profile.ProfileError(f"manifest worker[{idx}] must be an object")
        extra = set(item) - set(MANIFEST_KEYS)
        if extra:
            raise profile.ProfileError(f"manifest worker[{idx}] has unknown keys: {sorted(extra)}")
        for key in MANIFEST_KEYS[:2]:
            if key not in item:
                raise profile.ProfileError(f"manifest worker[{idx}] '{key}' must be a non-empty string")
        for key in MANIFEST_KEYS[:5]:
            if key in item and (not isinstance(item[key], str) or not item[key].strip()):
                raise profile.ProfileError(f"manifest worker[{idx}] '{key}' must be a non-empty string")
        if "hidden" in item and type(item["hidden"]) is not bool:
            raise profile.ProfileError(f"manifest worker[{idx}] 'hidden' must be a boolean")
        if "fallback" in item and type(item["fallback"]) is not bool:
            raise profile.ProfileError(f"manifest worker[{idx}] 'fallback' must be a boolean")
        entries.append({
            "spec_file": item["spec_file"],
            "name": item["name"],
            "role": item.get("role"),
            "cwd": item.get("cwd", default_cwd),
            "report_file": item.get("report_file"),
            "hidden": item.get("hidden", bool(default_hidden)),
            "fallback": item.get("fallback", False),
        })
    return entries


def _git_toplevel(cwd):
    try:
        proc = _run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            GIT_TOPLEVEL_TIMEOUT_SECS,
            env={**os.environ, "LC_ALL": "C", "LANGUAGE": "C"},
        )
    except FileNotFoundError as exc:
        real_cwd = Path(os.path.realpath(cwd))
        if any(os.path.lexists(path / ".git") for path in (real_cwd, *real_cwd.parents)):
            raise profile.ProfileError(
                f"cannot determine git repository root for {cwd!r}: git executable is missing"
            ) from exc
        return str(real_cwd)
    except (OSError, subprocess.SubprocessError) as exc:
        raise profile.ProfileError(
            f"cannot determine git repository root for {cwd!r}: {exc}"
        ) from exc

    if proc.returncode == 0 and proc.stdout.strip():
        return os.path.realpath(proc.stdout.strip())
    if proc.returncode == 128 and "not a git repository" in proc.stderr.lower():
        return os.path.realpath(cwd)
    raise profile.ProfileError(
        f"cannot determine git repository root for {cwd!r}: {_detail(proc)}"
    )


def _surface_fixed_prefix(entry):
    prefix = []
    for seg in re.split(r"[/\\]", entry):
        if seg in {"", "."}:
            continue
        if glob.has_magic(seg):
            break
        prefix.append(seg.casefold())
    return tuple(prefix)


def check_disjoint_writer_surfaces(workers):
    writers = [worker for worker in workers if worker["is_writer"]]
    if len(writers) < 2:
        return
    roots = {}
    for worker in writers:
        roots.setdefault(_git_toplevel(worker["abs_cwd"]), []).append(worker)

    for root, group in roots.items():
        for w1, w2 in combinations(group, 2):
            for e1, e2 in product(w1["surface_entries"], w2["surface_entries"]):
                p1, p2 = _surface_fixed_prefix(e1), _surface_fixed_prefix(e2)
                shared = min(len(p1), len(p2))
                if p1[:shared] == p2[:shared]:
                    raise profile.ProfileError(
                        f"overlapping writer surfaces in {root!r}: "
                        f"{w1['name']!r} ({e1!r}) conflicts with {w2['name']!r} ({e2!r})"
                    )


def check_live_names(hc_cmd, workers):
    try:
        terminals = hc_ls(hc_cmd)
    except RuntimeError:
        return
    live_names = {term.get("name") for term in terminals if isinstance(term, dict)}
    for worker in workers:
        if worker["name"] in live_names:
            raise profile.ProfileError(
                f"worker name {worker['name']!r} collides with an existing live hc terminal"
            )


def start_workers(entries, max_tab_panes_arg):
    """Validate every entry, then spawn them in order.

    Returns (parent terminal, max_tab_panes, launched results, failure payload or None).
    """
    max_tab_panes = resolve_max_tab_panes(max_tab_panes_arg)
    profiles = profile.load_profiles()
    workers = [prepare_worker(entry, profiles) for entry in entries]
    names = [worker["name"] for worker in workers]
    for name in names:
        if names.count(name) > 1:
            raise profile.ProfileError(f"duplicate worker name {name!r} in manifest")
    reports = [os.path.realpath(w["abs_report_file"]) for w in workers if w["abs_report_file"]]
    for first, second in combinations(reports, 2):
        if is_inside_dir(first, second) or is_inside_dir(second, first):
            raise profile.ProfileError(f"report_file {first!r} and {second!r} are equal or nested")

    check_disjoint_writer_surfaces(workers)
    tid, hc_cmd, parent_space, parent_tab = resolve_parent_context()
    check_live_names(hc_cmd, workers)
    allocate_report_files(workers, tid)

    planner = TabLayoutPlanner(hc_cmd, tid, parent_space, parent_tab, max_tab_panes)
    placements = [planner.assign(worker["hidden"]) for worker in workers]
    placer = HerdrAppPlacer(hc_cmd, tid, parent_space, parent_tab)

    launched = []
    for idx, (worker, placement) in enumerate(zip(workers, placements)):
        try:
            launched.append(spawn_worker(worker, hc_cmd, tid, placement, placer))
        except (OSError, RuntimeError) as exc:
            return tid, max_tab_panes, launched, {
                "error": str(exc),
                "launched": launched,
                "failed": {
                    "name": worker["name"],
                    "role": worker["role_name"],
                    "spec_file": worker["abs_spec_file"],
                    "report_file": worker["abs_report_file"],
                },
                "not_started": [rem["name"] for rem in workers[idx + 1:]],
            }
    return tid, max_tab_panes, launched, None


def cmd_launch(args):
    entry = {
        "spec_file": args.spec_file,
        "name": args.name,
        "role": args.role,
        "cwd": args.cwd,
        "report_file": args.report_file,
        "hidden": args.hidden,
        "fallback": args.fallback,
    }
    _, _, launched, failure = start_workers([entry], args.max_tab_panes)
    if failure:
        raise RuntimeError(failure["error"])
    if args.json:
        print(json.dumps(launched[0]))
    else:
        print_worker_text(launched[0])
    return 0


def cmd_batch(args):
    entries = load_manifest(args.manifest, args.cwd, args.hidden)
    tid, max_tab_panes, launched, failure = start_workers(entries, args.max_tab_panes)
    if failure:
        launched_addrs = ", ".join(item["terminal"] for item in launched)
        already = f" (already launched: {launched_addrs})" if launched_addrs else ""
        print(
            f"odd-flow: batch failed at worker {failure['failed']['name']!r}{already}: {failure['error']}",
            file=sys.stderr,
        )
        if args.json:
            print(json.dumps(failure))
        return 1
    if args.json:
        print(json.dumps({"parent": tid, "max_tab_panes": max_tab_panes, "workers": launched}))
    else:
        for result in launched:
            print_worker_text(result)
    return 0


def cmd_release(args):
    terminal = args.terminal
    if not profile.HC_TERMINAL_RE.fullmatch(terminal):
        raise profile.ProfileError(f"invalid hc terminal id {terminal!r}")

    caller_tid = os.environ.get("HC_TERMINAL_ID", "").strip()
    if not caller_tid:
        raise profile.ProfileError("HC_TERMINAL_ID is unset")
    if not profile.HC_TERMINAL_RE.fullmatch(caller_tid):
        raise profile.ProfileError(f"HC_TERMINAL_ID is malformed {caller_tid!r}")
    if terminal == caller_tid:
        raise profile.ProfileError(f"refusing to release parent terminal {caller_tid!r}")

    hc_cmd = profile.hc_command()
    if hc_cmd is None:
        raise RuntimeError("hc CLI is missing")

    get_proc = run_hc(hc_cmd, "get", "--json", "--", terminal)
    if get_proc.returncode != 0:
        raise RuntimeError(f"hc get {terminal} failed (exit {get_proc.returncode}): {_detail(get_proc)}")
    try:
        data = json.loads(get_proc.stdout)
        resolved = data["address"].strip()
        parent = data.get("parent")
    except (ValueError, LookupError, AttributeError, TypeError) as exc:
        raise RuntimeError(f"hc get {terminal} returned an invalid response: {exc}") from exc
    if not profile.HC_TERMINAL_RE.fullmatch(resolved):
        raise RuntimeError(f"hc get {terminal} returned invalid address {resolved!r}")
    if resolved == caller_tid:
        raise profile.ProfileError(f"refusing to release parent terminal {caller_tid!r}")
    if not isinstance(parent, str) or parent.strip() != caller_tid:
        raise profile.ProfileError(f"refusing to release {resolved!r}: not a child of {caller_tid!r}")

    kill_proc = run_hc(hc_cmd, "kill", "--json", "--", resolved)
    if kill_proc.returncode not in (0, HC_EXIT_FINISHED):
        raise RuntimeError(f"hc kill {resolved} failed (exit {kill_proc.returncode}): {_detail(kill_proc)}")
    killed = kill_proc.returncode == 0

    rm_proc = run_hc(hc_cmd, "rm", "--json", "--", resolved)
    if rm_proc.returncode != 0:
        raise RuntimeError(f"hc rm {resolved} failed (exit {rm_proc.returncode}): {_detail(rm_proc)}")

    if args.json:
        print(json.dumps({"terminal": resolved, "killed": killed, "removed": True}))
    else:
        state = "killed" if killed else "already finished"
        print(f"released: {resolved} ({state}, removed)")
    return 0


def main(argv=None):
    profile.configure_cli_output()
    parser = argparse.ArgumentParser(prog="hc_worker.py", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--cwd", help="working directory for the child terminals (default: current directory)")
    common.add_argument("--hidden", action="store_true", help="do not attach parent herdr.space or herdr.tab labels")
    common.add_argument("--max-tab-panes", help=f"max live panes per tab before overflow (default: {DEFAULT_MAX_TAB_PANES})")
    common.add_argument("--json", action="store_true", help="emit JSON on stdout")

    launch = sub.add_parser("launch", parents=[common], help="start a role worker as an hc child terminal")
    launch.add_argument("--spec-file", required=True, help="spec file built by spec.py build")
    launch.add_argument("--name", required=True, help="worker terminal name")
    launch.add_argument("--role", help="worker role (required for review-* roles)")
    launch.add_argument("--report-file", help="scratch report file path outside --cwd")
    launch.add_argument("--fallback", action="store_true", help="launch the role's configured fallback instead")
    launch.set_defaults(func=cmd_launch)

    batch = sub.add_parser("batch", parents=[common], help="validate and start multiple role workers as hc child terminals")
    batch.add_argument(
        "--manifest",
        required=True,
        help='JSON manifest file (array or {"workers": [...]}; keys: spec_file, name, optional role, cwd, report_file, hidden, fallback)',
    )
    batch.set_defaults(func=cmd_batch)

    release = sub.add_parser("release", help="kill and remove a finished or running hc worker terminal")
    release.add_argument("terminal", help="hc terminal address or id")
    release.add_argument("--json", action="store_true", help="emit JSON on stdout")
    release.set_defaults(func=cmd_release)

    args = parser.parse_args(argv)
    try:
        return args.func(args) or 0
    except profile.ProfileError as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 2
    except (OSError, RuntimeError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
