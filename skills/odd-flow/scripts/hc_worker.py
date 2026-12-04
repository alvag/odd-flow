#!/usr/bin/env python3
"""Launch and release odd-flow role workers on herdr-core (hc)."""

import argparse
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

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


def cmd_launch(args):
    if not NAME_RE.fullmatch(args.name):
        raise profile.ProfileError(
            f"invalid worker --name {args.name!r} (must match ^[a-z0-9][a-z0-9_-]{{0,31}}$)"
        )

    abs_cwd = os.path.abspath(args.cwd if args.cwd is not None else os.getcwd())
    abs_spec_file = os.path.abspath(args.spec_file)

    abs_report_file = None
    if args.report_file is not None:
        if not args.report_file.strip():
            raise profile.ProfileError("--report-file must not be empty")
        abs_report_file = os.path.abspath(args.report_file)
        if is_inside_dir(abs_report_file, abs_cwd):
            raise profile.ProfileError(
                f"--report-file {args.report_file!r} must be outside --cwd {abs_cwd!r}"
            )
        if os.path.isdir(abs_report_file):
            raise profile.ProfileError(f"--report-file {args.report_file!r} is a directory")
        if os.path.lexists(abs_report_file):
            raise profile.ProfileError(
                f"--report-file {args.report_file!r} already exists; a fresh per-turn path is required"
            )

    role_name = pane.resolve_open_role(args)
    base_role = pane.role_base(role_name)

    try:
        spec_text = Path(abs_spec_file).read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise profile.ProfileError(f"cannot read spec file {args.spec_file!r}: {exc}") from exc

    if base_role == "write" or surface.is_writer(spec_text):
        try:
            surface.check(spec_text)
        except surface.SurfaceError as exc:
            raise profile.ProfileError(str(exc)) from exc

    role = profile.resolve_role(profile.load_profiles(), role_name, _hc_tid=None)
    if not role.get("configured", True):
        raise profile.ProfileError(
            f"role '{role_name}' is not configured in profile '{role['profile'] or 'none'}'"
        )

    agent = role["agent"]
    model = role["model"]
    effort = role["effort"]
    # Validate agent/model/effort compatibility before probing hc or creating directories.
    build_child_argv(agent, model, effort, "")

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

    if abs_report_file is None:
        report_name = f"{args.name}-{secrets.token_hex(4)}-report.md"
        abs_report_file = os.path.abspath(
            os.path.join(tempfile.gettempdir(), "odd-flow", f"hc-{tid}", report_name)
        )
        if is_inside_dir(abs_report_file, abs_cwd):
            raise profile.ProfileError(
                f"allocated report file {abs_report_file!r} is inside --cwd {abs_cwd!r}; pass --report-file outside --cwd"
            )

    try:
        os.makedirs(os.path.dirname(abs_report_file), exist_ok=True)
    except OSError as exc:
        raise RuntimeError(f"cannot create report directory for {abs_report_file!r}: {exc}") from exc

    prompt = build_prompt(base_role, abs_spec_file, abs_report_file)
    child_argv = build_child_argv(agent, model, effort, prompt)

    visible = bool(parent_space and not args.hidden)
    space = parent_space if visible else None
    tab = parent_tab if visible else None

    hc_argv = [
        *hc_cmd,
        "run",
        "--bg",
        "--json",
        "--name",
        args.name,
        "--cwd",
        abs_cwd,
    ]
    if visible:
        hc_argv += ["--label", f"herdr.space={space}"]
        if tab:
            hc_argv += ["--label", f"herdr.tab={tab}"]
    hc_argv += ["--", *child_argv]

    proc = run_hc(hc_argv, "run", worker_name=args.name)
    if proc.returncode != 0:
        raise RuntimeError(f"hc run failed (exit {proc.returncode}): {_proc_error_detail(proc)}")

    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        detail = proc.stderr.strip() or str(exc)
        raise RuntimeError(
            _orphan_diagnostic(f"hc run returned invalid JSON: {detail}", args.name, proc.stdout)
        ) from exc

    if not isinstance(data, dict):
        raise RuntimeError(
            _orphan_diagnostic("hc run returned invalid JSON: expected an object", args.name, proc.stdout)
        )
    address = data.get("address")
    if not isinstance(address, str) or not address.strip():
        raise RuntimeError(
            _orphan_diagnostic("hc run response missing 'address'", args.name, proc.stdout)
        )
    address = address.strip()

    result = {
        "terminal": address,
        "name": args.name,
        "parent": tid,
        "role": role_name,
        "agent": agent,
        "model": model,
        "effort": effort,
        "notice": role["notice"],
        "spec_file": abs_spec_file,
        "report_file": abs_report_file,
        "visible": visible,
        "space": space,
        "tab": tab,
        "argv": child_argv,
    }
    if args.json:
        print(json.dumps(result))
    else:
        print(result["notice"])
        print(f"terminal: {address} (name: {args.name}, visible: {'yes' if visible else 'no'})")
        print(f"report_file: {abs_report_file}")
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
    if address.strip() == caller_tid:
        raise profile.ProfileError(f"refusing to release parent terminal {caller_tid!r}")
    parent = data.get("parent")
    if not isinstance(parent, str) or parent.strip() != caller_tid:
        raise profile.ProfileError(f"refusing to release {terminal!r}: not a child of {caller_tid!r}")

    kill_proc = run_hc([*hc_cmd, "kill", "--json", "--", terminal], "kill")
    if kill_proc.returncode == 0:
        killed = True
    elif kill_proc.returncode == HC_EXIT_FINISHED:
        killed = False
    else:
        raise RuntimeError(f"hc kill {terminal} failed (exit {kill_proc.returncode}): {_proc_error_detail(kill_proc)}")

    rm_proc = run_hc([*hc_cmd, "rm", "--json", "--", terminal], "rm")
    if rm_proc.returncode != 0:
        raise RuntimeError(f"hc rm {terminal} failed (exit {rm_proc.returncode}): {_proc_error_detail(rm_proc)}")

    result = {"terminal": terminal, "killed": killed, "removed": True}
    if args.json:
        print(json.dumps(result))
    else:
        state = "killed" if killed else "already finished"
        print(f"released: {terminal} ({state}, removed)")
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
    launch.add_argument("--json", action="store_true", help="emit JSON on stdout")
    launch.set_defaults(func=cmd_launch)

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
