#!/usr/bin/env python3
"""Launch and release odd-flow role workers on herdr-core (hc)."""

import argparse
import glob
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
STDOUT_SNIPPET_LIMIT = 200
DEFAULT_MAX_TAB_PANES = 4
MAX_OVERFLOW_TABS = 16
MAX_TAB_PANES_ENV = "ODD_FLOW_HC_MAX_TAB_PANES"
HERDR_APP_CLI_ENV = "HERDR_APP_CLI_COMMAND"
HERDR_APP_TIMEOUT_SECS = 5
HERDR_APP_KEEP_TIMEOUT_SECS = 2.0
HERDR_APP_KEEP_POLL_SECS = 0.1
HERDR_APP_PENDING_SETTLE_SECS = 0.5
GIT_TOPLEVEL_TIMEOUT_SECS = 10
MANIFEST_WORKER_KEYS = frozenset({"spec_file", "name", "role", "cwd", "report_file", "hidden"})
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


def build_child_argv(agent, model, effort, prompt):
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
            + ["-c", "check_for_update_on_startup=false", prompt]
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


def _stdout_snippet(raw, limit=STDOUT_SNIPPET_LIMIT):
    if isinstance(raw, bytes):
        raw = raw.decode("utf-8", errors="replace")
    if not isinstance(raw, str):
        return ""
    text = raw.strip()
    if not text:
        return ""
    if len(text) > limit:
        return text[:limit] + "..."
    return text


def _proc_error_detail(proc):
    return proc.stderr.strip() or proc.stdout.strip() or f"exit status {proc.returncode}"


def _stripped_label(labels, key):
    raw = labels.get(key) if isinstance(labels, dict) else None
    return raw.strip() if isinstance(raw, str) and raw.strip() else None


def _orphan_diagnostic(reason, worker_name, raw_stdout=None):
    snippet = _stdout_snippet(raw_stdout)
    msg = (
        f"{reason}; check `hc ls --all` for worker {worker_name!r} "
        "and release any spawned orphan terminal before retrying"
    )
    if snippet:
        msg += f" (raw stdout: {snippet})"
    return msg


def run_hc(argv, action, *, worker_name=None):
    try:
        return subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=HC_TIMEOUT_SECS,
        )
    except subprocess.TimeoutExpired as exc:
        base = f"hc {action} timed out (limit: {exc.timeout}s)"
        if action == "run" and worker_name:
            raise RuntimeError(_orphan_diagnostic(base, worker_name, exc.stdout)) from exc
        raise RuntimeError(base) from exc
    except OSError as exc:
        raise RuntimeError(f"hc {action} failed: {exc}") from exc


def herdr_app_command():
    """Command argv prefix for herdr-app, or None when disabled or missing."""
    if HERDR_APP_CLI_ENV in os.environ:
        raw = os.environ[HERDR_APP_CLI_ENV].strip()
        if not raw:
            return None
        try:
            parts = shlex.split(raw)
        except ValueError:
            return None
        return parts or None
    found = shutil.which("herdr-app")
    return [found] if found else None


def run_herdr_app(argv):
    """Run a herdr-app command cleanly, returning (CompletedProcess | None, error_message | None)."""
    try:
        proc = subprocess.run(
            argv,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=HERDR_APP_TIMEOUT_SECS,
        )
        return proc, None
    except subprocess.TimeoutExpired as exc:
        return None, f"herdr-app timed out (limit: {exc.timeout}s)"
    except OSError as exc:
        return None, f"herdr-app failed: {exc}"


def _herdr_app_error(proc, err):
    if err:
        return err
    return _proc_error_detail(proc)


def _inspect_herdr_app_status(herdr_cmd, parent_space, parent_tab):
    """Return (in_parent_tab, orig_pane, error_message)."""
    proc, err = run_herdr_app([*herdr_cmd, "status"])
    if err or proc.returncode != 0:
        return False, None, f"herdr-app status failed: {_herdr_app_error(proc, err)}"
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        return False, None, f"herdr-app status returned invalid JSON: {exc}"
    if not isinstance(data, dict):
        return False, None, "herdr-app status returned non-object JSON"
    if data.get("space") != parent_space or data.get("tab") != parent_tab:
        return False, None, None
    focused_pane = data.get("focused_pane")
    if not isinstance(focused_pane, str) or not focused_pane.strip():
        return False, None, "herdr-app status missing focused_pane"
    return True, focused_pane.strip(), None


def _read_herdr_app_ls(herdr_cmd):
    proc, err = run_herdr_app([*herdr_cmd, "ls"])
    if err or proc.returncode != 0:
        return None, f"herdr-app ls failed: {_herdr_app_error(proc, err)}"
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        return None, f"herdr-app ls returned invalid JSON: {exc}"
    if not isinstance(data, dict):
        return None, "herdr-app ls returned non-object JSON"
    return data, None


def _find_tab_terminals(ls_data, parent_space, parent_tab):
    spaces = ls_data.get("spaces") if isinstance(ls_data, dict) else None
    if not isinstance(spaces, list):
        return None
    for space in spaces:
        if not isinstance(space, dict):
            continue
        space_id = space.get("id") if isinstance(space.get("id"), str) else space.get("space")
        if space_id != parent_space:
            continue
        tabs = space.get("tabs")
        if not isinstance(tabs, list):
            return None
        for tab in tabs:
            if not isinstance(tab, dict):
                continue
            tab_id = tab.get("id") if isinstance(tab.get("id"), str) else tab.get("tab")
            if tab_id != parent_tab:
                continue
            terminals = tab.get("terminals")
            return terminals if isinstance(terminals, list) else None
    return None


def _sub_agents_contain(sub_agents, address):
    if not isinstance(sub_agents, list):
        return False
    for item in sub_agents:
        if isinstance(item, str):
            if item == address:
                return True
        elif isinstance(item, dict):
            if item.get("terminal") == address or item.get("address") == address or item.get("id") == address:
                return True
            if _sub_agents_contain(item.get("sub_agents"), address):
                return True
    return False


def _ls_contains_address(ls_data, address):
    spaces = ls_data.get("spaces") if isinstance(ls_data, dict) else None
    if not isinstance(spaces, list):
        return False
    for space in spaces:
        if not isinstance(space, dict):
            continue
        tabs = space.get("tabs")
        if not isinstance(tabs, list):
            continue
        for tab in tabs:
            if not isinstance(tab, dict):
                continue
            terminals = tab.get("terminals")
            if not isinstance(terminals, list):
                continue
            for entry in terminals:
                if not isinstance(entry, dict):
                    continue
                if entry.get("terminal") == address or _sub_agents_contain(entry.get("sub_agents"), address):
                    return True
    return False


class HerdrAppPlacer:
    """Stack parent-tab workers right-then-down via herdr-app when that tab is active."""

    def __init__(self, hc_cmd, tid, parent_space, parent_tab):
        self.hc_cmd = hc_cmd
        self.tid = tid
        self.parent_space = parent_space
        self.parent_tab = parent_tab
        self.herdr_cmd = herdr_app_command()
        self.right_col = None
        self.orig_pane = None

    def can_place_before_spawn(self, placement):
        visible, space, tab, layout_warning = placement
        if (
            self.herdr_cmd is None
            or not visible
            or layout_warning is not None
            or not self.parent_space
            or not self.parent_tab
            or space != self.parent_space
            or tab != self.parent_tab
        ):
            return False, None

        in_tab, focused_pane, _ = _inspect_herdr_app_status(
            self.herdr_cmd, self.parent_space, self.parent_tab
        )
        if not in_tab:
            return False, None

        ls_data, ls_err = _read_herdr_app_ls(self.herdr_cmd)
        if ls_err is not None:
            return False, None
        tab_terminals = _find_tab_terminals(ls_data, self.parent_space, self.parent_tab)
        if not isinstance(tab_terminals, list):
            return False, None
        if not any(isinstance(entry, dict) and entry.get("terminal") == self.tid for entry in tab_terminals):
            return False, None

        discovered = [
            entry["terminal"]
            for entry in tab_terminals
            if isinstance(entry, dict)
            and isinstance(entry.get("terminal"), str)
            and entry["terminal"].strip()
            and entry["terminal"] != self.tid
        ]
        if self.right_col is None:
            self.right_col = discovered
        else:
            for addr in discovered:
                if addr not in self.right_col:
                    self.right_col.append(addr)
        if self.orig_pane is None:
            self.orig_pane = focused_pane
        return True, self.orig_pane

    def _fallback_hc_label(self, result, warning):
        argv = [
            *self.hc_cmd,
            "label",
            "--json",
            "--",
            result["terminal"],
            f"herdr.space={self.parent_space}",
            f"herdr.tab={self.parent_tab}",
        ]
        try:
            proc = run_hc(argv, "label")
        except RuntimeError as exc:
            label_err = str(exc)
        else:
            label_err = (
                None
                if proc.returncode == 0
                else f"hc label failed (exit {proc.returncode}): {_proc_error_detail(proc)}"
            )

        if label_err is None:
            result["visible"] = True
            result["space"] = self.parent_space
            result["tab"] = self.parent_tab
        else:
            result["visible"] = False
            result["space"] = None
            result["tab"] = None
            warning = f"{warning}; {label_err}" if warning else label_err

        if warning:
            result["layout_warning"] = warning

    def _wait_pending_keep_settle(self, stdout_text, orig_pane):
        """Wait for async terminal.keep focus shift before restoring; return True if user left tab."""
        try:
            keep_data = json.loads(stdout_text)
        except ValueError:
            return False
        if not isinstance(keep_data, dict) or keep_data.get("pending") is not True:
            return False
        raw_pane = keep_data.get("pane")
        if not isinstance(raw_pane, str):
            return False
        new_pane = raw_pane.strip()
        if not new_pane or new_pane == orig_pane:
            return False

        settle_deadline = time.monotonic() + HERDR_APP_PENDING_SETTLE_SECS
        while True:
            in_tab, current_pane, status_err = _inspect_herdr_app_status(
                self.herdr_cmd, self.parent_space, self.parent_tab
            )
            if not in_tab:
                return status_err is None
            if current_pane == new_pane:
                return False
            remaining = settle_deadline - time.monotonic()
            if remaining <= 0:
                return False
            time.sleep(min(HERDR_APP_KEEP_POLL_SECS, remaining))

    def _restore_focus_if_in_tab(self, orig_pane):
        """Restore orig_pane focus only when parent tab is active; return True if user left."""
        in_tab, _, status_err = _inspect_herdr_app_status(
            self.herdr_cmd, self.parent_space, self.parent_tab
        )
        if in_tab:
            run_herdr_app([*self.herdr_cmd, "do", "pane.focus", "--pane", orig_pane])
            return False
        return status_err is None

    def place(self, result, orig_pane):
        address = result["terminal"]
        anchor = self.right_col[-1] if self.right_col else self.tid
        direction = "down" if self.right_col else "right"
        deadline = time.monotonic() + HERDR_APP_KEEP_TIMEOUT_SECS

        # Poll herdr-app ls without changing focus until the child is registered or deadline expires.
        while True:
            ls_data, _ = _read_herdr_app_ls(self.herdr_cmd)
            if ls_data is not None and _ls_contains_address(ls_data, address):
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(HERDR_APP_KEEP_POLL_SECS, remaining))

        needs_restore = False
        user_left = False
        warning = None
        try:
            while True:
                in_tab, _, status_err = _inspect_herdr_app_status(
                    self.herdr_cmd, self.parent_space, self.parent_tab
                )
                if not in_tab:
                    if status_err is None:
                        user_left = True
                    else:
                        warning = status_err
                    break

                needs_restore = True
                focus_proc, focus_err = run_herdr_app(
                    [*self.herdr_cmd, "do", "pane.focus", "--terminal", anchor]
                )
                if focus_err or focus_proc.returncode != 0:
                    warning = f"herdr-app pane.focus failed: {_herdr_app_error(focus_proc, focus_err)}"
                    break

                keep_proc, keep_err = run_herdr_app(
                    [*self.herdr_cmd, "do", "terminal.keep", "--terminal", address, "--place", direction]
                )
                if not keep_err and keep_proc.returncode == 0:
                    if self._wait_pending_keep_settle(keep_proc.stdout, orig_pane):
                        user_left = True
                    self.right_col.append(address)
                    result["visible"] = True
                    result["space"] = self.parent_space
                    result["tab"] = self.parent_tab
                    return

                detail = _herdr_app_error(keep_proc, keep_err)
                remaining = deadline - time.monotonic()
                if "no running terminal" in detail.lower() and remaining > 0:
                    if self._restore_focus_if_in_tab(orig_pane):
                        user_left = True
                        needs_restore = False
                        break
                    needs_restore = False
                    time.sleep(min(HERDR_APP_KEEP_POLL_SECS, remaining))
                    continue

                warning = f"herdr-app terminal.keep failed: {detail}"
                break
        finally:
            if needs_restore and not user_left:
                self._restore_focus_if_in_tab(orig_pane)

        self._fallback_hc_label(result, warning)


def resolve_max_tab_panes(cli_value):
    if cli_value is not None:
        source, raw = "--max-tab-panes", cli_value
    else:
        env_raw = os.environ.get(MAX_TAB_PANES_ENV, "").strip()
        if not env_raw:
            return DEFAULT_MAX_TAB_PANES
        source, raw = MAX_TAB_PANES_ENV, env_raw
    if isinstance(raw, bool):
        raise profile.ProfileError(f"{source} must be a positive integer (>= 1)")
    if isinstance(raw, int):
        val = raw
    elif isinstance(raw, str):
        text = raw.strip()
        if not re.fullmatch(r"[+-]?\d+", text):
            raise profile.ProfileError(f"{source} must be a positive integer (>= 1), got {raw!r}")
        val = int(text)
    else:
        raise profile.ProfileError(f"{source} must be a positive integer (>= 1)")
    if val < 1:
        raise profile.ProfileError(f"{source} must be a positive integer (>= 1), got {raw!r}")
    return val


def prepare_worker(spec_file, name, *, role=None, cwd=None, report_file=None, hidden=False, profiles=None):
    if not NAME_RE.fullmatch(name):
        raise profile.ProfileError(
            f"invalid worker --name {name!r} (must match ^[a-z0-9][a-z0-9_-]{{0,31}}$)"
        )

    abs_cwd = os.path.abspath(cwd if cwd is not None else os.getcwd())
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
        if os.path.isdir(abs_report_file):
            raise profile.ProfileError(f"--report-file {report_file!r} is a directory")
        if os.path.lexists(abs_report_file):
            raise profile.ProfileError(
                f"--report-file {report_file!r} already exists; a fresh per-turn path is required"
            )

    role_name = pane.resolve_open_role(SimpleNamespace(role=role, spec_file=spec_file))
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

    if profiles is None:
        profiles = profile.load_profiles()
    resolved = profile.resolve_role(profiles, role_name, _hc_tid=None)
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
        "hidden": bool(hidden),
        "role_name": role_name,
        "base_role": base_role,
        "is_writer": is_writer,
        "surface_entries": surface_entries,
        "agent": agent,
        "model": model,
        "effort": effort,
        "notice": resolved["notice"],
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
    parent_space = _stripped_label(labels, "herdr.space")
    parent_tab = _stripped_label(labels, "herdr.tab")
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

    def _probe_tab(self, tab, *, floor_one=False):
        if tab in self.tab_counts:
            return self.tab_counts[tab]
        if self.probe_error is not None:
            return None
        argv = [
            *self.hc_cmd,
            "ls",
            "--json",
            "--label",
            f"herdr.space={self.parent_space}",
            "--label",
            f"herdr.tab={tab}",
        ]
        try:
            proc = run_hc(argv, "ls")
        except RuntimeError as exc:
            self.probe_error = str(exc)
            return None
        if proc.returncode != 0:
            self.probe_error = f"hc ls failed (exit {proc.returncode}): {_proc_error_detail(proc)}"
            return None
        try:
            data = json.loads(proc.stdout)
        except ValueError as exc:
            detail = proc.stderr.strip() or str(exc)
            self.probe_error = f"hc ls returned invalid JSON: {detail}"
            return None
        terminals = data.get("terminals") if isinstance(data, dict) else None
        if not isinstance(terminals, list):
            self.probe_error = "hc ls response missing 'terminals' list"
            return None
        count = len(terminals)
        if floor_one:
            count = max(1, count)
        self.tab_counts[tab] = count
        return count

    def assign(self, hidden):
        visible = bool(self.parent_space and not hidden)
        if not visible:
            return False, None, None, None
        if not self.parent_tab:
            return True, self.parent_space, None, None

        parent_count = self._probe_tab(self.parent_tab, floor_one=True)
        if parent_count is None:
            return True, self.parent_space, self.parent_tab, self.probe_error
        if parent_count < self.max_tab_panes:
            self.tab_counts[self.parent_tab] = parent_count + 1
            return True, self.parent_space, self.parent_tab, None

        for idx in range(1, MAX_OVERFLOW_TABS + 1):
            overflow_tab = f"odd-workers-{self.tid}-{idx}"
            count = self._probe_tab(overflow_tab)
            if count is None:
                return True, self.parent_space, self.parent_tab, self.probe_error
            if count < self.max_tab_panes:
                self.tab_counts[overflow_tab] = count + 1
                return True, self.parent_space, overflow_tab, None

        warning = (
            f"all {MAX_OVERFLOW_TABS} overflow tabs reached max_tab_panes={self.max_tab_panes}; "
            "omitted herdr.tab to open a new tab"
        )
        return True, self.parent_space, None, warning


def spawn_worker(worker, hc_cmd, tid, placement, *, placer=None):
    use_herdr_app, orig_pane = (
        placer.can_place_before_spawn(placement) if placer is not None else (False, None)
    )
    visible, space, tab, layout_warning = placement
    abs_report_file = worker["abs_report_file"]
    try:
        os.makedirs(os.path.dirname(abs_report_file), exist_ok=True)
    except OSError as exc:
        raise RuntimeError(f"cannot create report directory for {abs_report_file!r}: {exc}") from exc

    prompt = build_prompt(worker["base_role"], worker["abs_spec_file"], abs_report_file)
    child_argv = build_child_argv(worker["agent"], worker["model"], worker["effort"], prompt)

    hc_argv = [
        *hc_cmd,
        "run",
        "--bg",
        "--json",
        "--name",
        worker["name"],
        "--cwd",
        worker["abs_cwd"],
    ]
    if visible and not use_herdr_app:
        hc_argv += ["--label", f"herdr.space={space}"]
        if tab:
            hc_argv += ["--label", f"herdr.tab={tab}"]
    hc_argv += ["--", *child_argv]

    proc = run_hc(hc_argv, "run", worker_name=worker["name"])
    if proc.returncode != 0:
        raise RuntimeError(f"hc run failed (exit {proc.returncode}): {_proc_error_detail(proc)}")

    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        detail = proc.stderr.strip() or str(exc)
        raise RuntimeError(
            _orphan_diagnostic(f"hc run returned invalid JSON: {detail}", worker["name"], proc.stdout)
        ) from exc

    if not isinstance(data, dict):
        raise RuntimeError(
            _orphan_diagnostic("hc run returned invalid JSON: expected an object", worker["name"], proc.stdout)
        )
    address = data.get("address")
    if not isinstance(address, str) or not address.strip():
        raise RuntimeError(
            _orphan_diagnostic("hc run response missing 'address'", worker["name"], proc.stdout)
        )
    address = address.strip()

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
    if layout_warning:
        result["layout_warning"] = layout_warning
    if use_herdr_app:
        placer.place(result, orig_pane)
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


def cmd_launch(args):
    max_tab_panes = resolve_max_tab_panes(args.max_tab_panes)
    worker = prepare_worker(
        args.spec_file,
        args.name,
        role=args.role,
        cwd=args.cwd,
        report_file=args.report_file,
        hidden=args.hidden,
    )
    tid, hc_cmd, parent_space, parent_tab = resolve_parent_context()
    allocate_report_files([worker], tid)
    planner = TabLayoutPlanner(hc_cmd, tid, parent_space, parent_tab, max_tab_panes)
    placement = planner.assign(worker["hidden"])
    placer = HerdrAppPlacer(hc_cmd, tid, parent_space, parent_tab)
    result = spawn_worker(worker, hc_cmd, tid, placement, placer=placer)
    if args.json:
        print(json.dumps(result))
    else:
        print_worker_text(result)
    return 0


def _require_non_empty_str(entry, key, index):
    val = entry.get(key)
    if not isinstance(val, str) or not val.strip():
        raise profile.ProfileError(f"manifest worker[{index}] '{key}' must be a non-empty string")
    return val


def load_manifest(manifest_path, default_cwd, default_hidden):
    try:
        raw_text = Path(manifest_path).read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise profile.ProfileError(f"cannot read manifest {manifest_path!r}: {exc}") from exc
    try:
        doc = json.loads(raw_text)
    except ValueError as exc:
        raise profile.ProfileError(f"invalid manifest JSON {manifest_path!r}: {exc}") from exc

    if isinstance(doc, dict):
        extra_top = set(doc) - {"workers"}
        if extra_top or "workers" not in doc:
            raise profile.ProfileError(
                f"manifest {manifest_path!r} object must contain only 'workers'"
            )
        items = doc["workers"]
    else:
        items = doc

    if not isinstance(items, list) or not items:
        raise profile.ProfileError(f"manifest {manifest_path!r} must contain a non-empty worker list")

    entries = []
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            raise profile.ProfileError(f"manifest worker[{idx}] must be an object")
        extra = set(item) - MANIFEST_WORKER_KEYS
        if extra:
            raise profile.ProfileError(f"manifest worker[{idx}] has unknown keys: {sorted(extra)}")
        spec_file = _require_non_empty_str(item, "spec_file", idx)
        name = _require_non_empty_str(item, "name", idx)
        role = _require_non_empty_str(item, "role", idx) if "role" in item else None
        cwd = _require_non_empty_str(item, "cwd", idx) if "cwd" in item else default_cwd
        report_file = _require_non_empty_str(item, "report_file", idx) if "report_file" in item else None
        if "hidden" in item:
            if type(item["hidden"]) is not bool:
                raise profile.ProfileError(f"manifest worker[{idx}] 'hidden' must be a boolean")
            hidden = item["hidden"]
        else:
            hidden = bool(default_hidden)
        entries.append({
            "spec_file": spec_file,
            "name": name,
            "role": role,
            "cwd": cwd,
            "report_file": report_file,
            "hidden": hidden,
        })
    return entries


def _git_toplevel(cwd):
    try:
        proc = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=GIT_TOPLEVEL_TIMEOUT_SECS,
        )
    except FileNotFoundError as exc:
        real_cwd = os.path.realpath(cwd)
        cur = Path(real_cwd)
        for ancestor in (cur, *cur.parents):
            if os.path.lexists(ancestor / ".git"):
                raise profile.ProfileError(
                    f"cannot determine git repository root for {cwd!r}: git executable is missing"
                ) from exc
        return real_cwd
    except subprocess.TimeoutExpired as exc:
        raise profile.ProfileError(
            f"cannot determine git repository root for {cwd!r}: git rev-parse timed out after {exc.timeout}s"
        ) from exc
    except (OSError, subprocess.SubprocessError) as exc:
        raise profile.ProfileError(
            f"cannot determine git repository root for {cwd!r}: {exc}"
        ) from exc

    if proc.returncode == 0 and proc.stdout.strip():
        return os.path.realpath(proc.stdout.strip())
    if proc.returncode == 128 and "not a git repository" in proc.stderr.lower():
        return os.path.realpath(cwd)
    detail = _proc_error_detail(proc) if proc.returncode != 0 else "empty git rev-parse output"
    raise profile.ProfileError(
        f"cannot determine git repository root for {cwd!r}: {detail}"
    )


def _surface_fixed_prefix(entry):
    parts = [
        part.casefold()
        for part in re.split(r"[/\\]", entry)
        if part not in {"", "."}
    ]
    prefix = []
    for seg in parts:
        if glob.has_magic(seg):
            break
        prefix.append(seg)
    return tuple(prefix)


def _prefixes_overlap(p1, p2):
    n = min(len(p1), len(p2))
    return p1[:n] == p2[:n]


def check_disjoint_writer_surfaces(workers):
    groups = {}
    root_cache = {}
    for worker in workers:
        if not worker["is_writer"]:
            continue
        cwd = worker["abs_cwd"]
        if cwd not in root_cache:
            root_cache[cwd] = _git_toplevel(cwd)
        root = root_cache[cwd]
        groups.setdefault(root, []).append(worker)

    for root, writers in groups.items():
        if len(writers) < 2:
            continue
        prefixed = [
            (w, [(entry, _surface_fixed_prefix(entry)) for entry in w["surface_entries"]])
            for w in writers
        ]
        for i in range(len(prefixed)):
            w1, entries1 = prefixed[i]
            for j in range(i + 1, len(prefixed)):
                w2, entries2 = prefixed[j]
                for e1, p1 in entries1:
                    for e2, p2 in entries2:
                        if _prefixes_overlap(p1, p2):
                            raise profile.ProfileError(
                                f"overlapping writer surfaces in {root!r}: "
                                f"{w1['name']!r} ({e1!r}) conflicts with {w2['name']!r} ({e2!r})"
                            )


def check_live_names(hc_cmd, workers):
    try:
        proc = run_hc([*hc_cmd, "ls", "--json"], "ls")
    except RuntimeError:
        return
    if proc.returncode != 0:
        return
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return
    terminals = data.get("terminals") if isinstance(data, dict) else None
    if not isinstance(terminals, list):
        return
    live_names = {
        term["name"]
        for term in terminals
        if isinstance(term, dict) and isinstance(term.get("name"), str) and term["name"]
    }
    for worker in workers:
        if worker["name"] in live_names:
            raise profile.ProfileError(
                f"worker name {worker['name']!r} collides with an existing live hc terminal"
            )


def cmd_batch(args):
    max_tab_panes = resolve_max_tab_panes(args.max_tab_panes)
    raw_entries = load_manifest(args.manifest, args.cwd, args.hidden)

    profiles = profile.load_profiles()
    workers = []
    seen_names = set()
    seen_reports = set()
    for entry in raw_entries:
        worker = prepare_worker(
            entry["spec_file"],
            entry["name"],
            role=entry["role"],
            cwd=entry["cwd"],
            report_file=entry["report_file"],
            hidden=entry["hidden"],
            profiles=profiles,
        )
        if worker["name"] in seen_names:
            raise profile.ProfileError(f"duplicate worker name {worker['name']!r} in manifest")
        seen_names.add(worker["name"])
        if worker["abs_report_file"] is not None:
            real_rf = os.path.realpath(worker["abs_report_file"])
            if real_rf in seen_reports:
                raise profile.ProfileError(
                    f"duplicate report_file {worker['abs_report_file']!r} in manifest"
                )
            seen_reports.add(real_rf)
        workers.append(worker)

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
            launched.append(spawn_worker(worker, hc_cmd, tid, placement, placer=placer))
        except (OSError, RuntimeError) as exc:
            launched_addrs = ", ".join(item["terminal"] for item in launched)
            already = f" (already launched: {launched_addrs})" if launched_addrs else ""
            print(
                f"odd-flow: batch failed at worker {worker['name']!r}{already}: {exc}",
                file=sys.stderr,
            )
            if args.json:
                payload = {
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
                print(json.dumps(payload))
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

    get_proc = run_hc([*hc_cmd, "get", "--json", "--", terminal], "get")
    if get_proc.returncode != 0:
        raise RuntimeError(f"hc get {terminal} failed (exit {get_proc.returncode}): {_proc_error_detail(get_proc)}")
    try:
        data = json.loads(get_proc.stdout)
    except ValueError as exc:
        detail = get_proc.stderr.strip() or str(exc)
        raise RuntimeError(f"hc get {terminal} returned invalid JSON: {detail}") from exc
    if not isinstance(data, dict):
        raise RuntimeError(f"hc get {terminal} returned invalid JSON: expected an object")
    address = data.get("address")
    if not isinstance(address, str) or not address.strip():
        raise RuntimeError(f"hc get {terminal} response missing 'address'")
    resolved = address.strip()
    if not profile.HC_TERMINAL_RE.fullmatch(resolved):
        raise RuntimeError(f"hc get {terminal} returned invalid address {resolved!r}")
    if resolved == caller_tid:
        raise profile.ProfileError(f"refusing to release parent terminal {caller_tid!r}")
    parent = data.get("parent")
    if not isinstance(parent, str) or parent.strip() != caller_tid:
        raise profile.ProfileError(f"refusing to release {resolved!r}: not a child of {caller_tid!r}")

    kill_proc = run_hc([*hc_cmd, "kill", "--json", "--", resolved], "kill")
    if kill_proc.returncode == 0:
        killed = True
    elif kill_proc.returncode == HC_EXIT_FINISHED:
        killed = False
    else:
        raise RuntimeError(f"hc kill {resolved} failed (exit {kill_proc.returncode}): {_proc_error_detail(kill_proc)}")

    rm_proc = run_hc([*hc_cmd, "rm", "--json", "--", resolved], "rm")
    if rm_proc.returncode != 0:
        raise RuntimeError(f"hc rm {resolved} failed (exit {rm_proc.returncode}): {_proc_error_detail(rm_proc)}")

    result = {"terminal": resolved, "killed": killed, "removed": True}
    if args.json:
        print(json.dumps(result))
    else:
        state = "killed" if killed else "already finished"
        print(f"released: {resolved} ({state}, removed)")
    return 0


def main(argv=None):
    profile.configure_cli_output()
    parser = argparse.ArgumentParser(prog="hc_worker.py", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    launch = sub.add_parser("launch", help="start a role worker as an hc child terminal")
    launch.add_argument("--spec-file", required=True, help="spec file built by spec.py build")
    launch.add_argument("--name", required=True, help="worker terminal name")
    launch.add_argument("--role", help="worker role (required for review-* roles)")
    launch.add_argument("--cwd", help="working directory for the child terminal (default: current directory)")
    launch.add_argument("--report-file", help="scratch report file path outside --cwd")
    launch.add_argument("--hidden", action="store_true", help="do not attach parent herdr.space or herdr.tab labels")
    launch.add_argument("--max-tab-panes", help=f"max live panes per tab before overflow (default: {DEFAULT_MAX_TAB_PANES})")
    launch.add_argument("--json", action="store_true", help="emit JSON on stdout")
    launch.set_defaults(func=cmd_launch)

    batch = sub.add_parser("batch", help="validate and start multiple role workers as hc child terminals")
    batch.add_argument(
        "--manifest",
        required=True,
        help='JSON manifest file (array or {"workers": [...]}; keys: spec_file, name, optional role, cwd, report_file, hidden)',
    )
    batch.add_argument("--cwd", help="default working directory for workers (default: current directory)")
    batch.add_argument("--hidden", action="store_true", help="default hidden mode for workers")
    batch.add_argument("--max-tab-panes", help=f"max live panes per tab before overflow (default: {DEFAULT_MAX_TAB_PANES})")
    batch.add_argument("--json", action="store_true", help="emit JSON on stdout")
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
