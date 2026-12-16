#!/usr/bin/env python3
"""Resolve odd-flow role profiles for the current agent session.

Profiles live in $ODD_FLOW_HOME/profiles.json (default ~/.config/odd-flow).
A session binding written by `use` or `session-mode` lives in
$ODD_FLOW_HOME/sessions/<key>.json, keyed by the agent's own session id, or by
the Orca pane as a fallback.

Each profile runs the orchestrator in one of two peer modes, organic (default)
or full-delegation, stored in the file's top-level `workflow` map. The map sits
beside `profiles` because a profile's keys are roles only.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager, nullcontext
import difflib
import errno
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

BASE_ROLES = ("explore", "write", "verify", "review", "refute")
OPTIONAL_ROLES = ("advise",)
PROMPT_ROLES = BASE_ROLES + OPTIONAL_ROLES
LENSES = ("risk", "resilience", "readability", "reliability")
ROLES = BASE_ROLES + OPTIONAL_ROLES + tuple(f"review-{lens}" for lens in LENSES) + ("review-second",)
ENTRY_FIELDS = ("agent", "model", "effort")
ROLE_ENTRY_FIELDS = ENTRY_FIELDS + ("fallback",)
INDEPENDENT_ROLES = ("verify", "review", "refute") + tuple(f"review-{lens}" for lens in LENSES) + ("review-second",)
MODES = ("organic", "full-delegation")
DEFAULT_MODE = "organic"
MODE_ENV = "ODD_ORCHESTRATOR_MODE"
WORKFLOW_FIELDS = ("orchestratorMode",)
# Claude Code exposes no model list; when Orca lists none either, these ids are suggestions, reported as unverified.
CLAUDE_MODELS = ("claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5")
CLAUDE_EFFORTS = ("low", "medium", "high", "xhigh", "max")
# Orca lists xhigh for some Antigravity models, but worker-start refuses it.
ANTIGRAVITY_EFFORTS = ("low", "medium", "high")
ORCA_MODELS_TIMEOUT_SECS = 30
ORCA_HANDLE_RE = re.compile(r"[A-Za-z0-9_:.-]{1,200}")
HC_TERMINAL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$")
T3_THREAD_RE = re.compile(r"[A-Za-z0-9_:.%-]{1,200}")
# odd-flow agent -> (T3 Code driver kind, that driver's effort option id).
T3_DRIVERS = {
    "claude": ("claudeAgent", "effort"),
    "codex": ("codex", "reasoningEffort"),
    "antigravity": ("antigravity", "thought_level"),
}
RECORD_NAME_RE = re.compile(r"[0-9a-f]{64}")
_UNSET = object()
CODEX_LAUNCHER_WINDOWS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "codex-worker.ps1")
CLAUDE_WORKER_SETTINGS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude-worker-settings.json")

# First present variable wins, except between runtimes (see runtime_session). The agent
# column is the Orca agent id of the runtime that sets the variable; the pane key
# identifies no agent and only applies when no runtime variable is present.
SESSION_VARS = (
    ("CLAUDE_CODE_SESSION_ID", "claude"),
    ("CODEX_THREAD_ID", "codex"),
    ("CODEX_SESSION_ID", "codex"),
    ("ANTIGRAVITY_CONVERSATION_ID", "antigravity"),
    ("ORCA_PANE_KEY", None),
)


class ProfileError(Exception):
    pass


# Marks an unmapped NTSTATUS from a relative open, so state errors name the path only once.
class _UnmappedNtStatusError(OSError):
    def __init__(self, *args, ntstatus=None):
        super().__init__(*args)
        self.ntstatus = ntstatus


def home_dir():
    return os.environ.get("ODD_FLOW_HOME") or os.path.join(
        os.path.expanduser("~"), ".config", "odd-flow"
    )


def profiles_path():
    return os.path.join(home_dir(), "profiles.json")


RUNTIME_EXECUTABLES = {"claude": "claude", "codex": "codex", "agy": "antigravity", "antigravity": "antigravity"}
SCRIPT_HOSTS = ("node", "bun", "deno")


_ancestor_runtimes = None


def ancestor_runtimes():
    """Runtime agent ids of this process's ancestors, nearest first; empty without ps.

    Looked up once per process, so every session_key() call of one command agrees
    even if a later ps call would fail.
    """
    global _ancestor_runtimes
    if _ancestor_runtimes is None:
        _ancestor_runtimes = []
        if os.name != "nt":
            try:
                listing = subprocess.run(["ps", "-ww", "-A", "-o", "pid=,ppid=,command="], capture_output=True,
                                         text=True, errors="replace", timeout=2, check=True).stdout
            except (OSError, subprocess.SubprocessError):
                listing = ""
            table = {}
            for line in listing.splitlines():
                fields = line.split(None, 2)
                if len(fields) >= 2 and fields[0].isascii() and fields[0].isdigit() \
                        and fields[1].isascii() and fields[1].isdigit():
                    table[int(fields[0])] = (int(fields[1]), fields[2] if len(fields) == 3 else "")
            pid, seen = os.getppid(), set()
            while pid in table and pid not in seen:
                seen.add(pid)
                parent, command = table[pid]
                agent = process_runtime(pid, command)
                if agent:
                    _ancestor_runtimes.append(agent)
                pid = parent
    return _ancestor_runtimes


def process_runtime(pid, command):
    """Agent id of the runtime a process runs, judged by argv[0] (argv[1] under a script host)."""
    if str(pid) == os.environ.get("CLAUDE_PID", "").strip():
        return "claude"
    # ps prints argv unquoted, so a path with spaces splits; such paths name no runtime here.
    argv = command.split()
    names = [os.path.basename(arg).lower() for arg in argv[:2]]
    if names and names[0] in SCRIPT_HOSTS:
        names = names[1:]
    return RUNTIME_EXECUTABLES.get(names[0]) if names else None


def runtime_session():
    """Return (variable, value, agent) of the runtime this process runs under.

    A runtime launched from another one's shell inherits the outer session id too.
    When ids of two runtimes are present, the nearest runtime ancestor process decides;
    without one (or on Windows), the first variable in SESSION_VARS order wins.
    """
    present = {}
    for var, agent in SESSION_VARS:
        value = os.environ.get(var, "").strip()
        if agent and value and agent not in present:
            present[agent] = (var, value, agent)
    if len(present) > 1:
        for agent in ancestor_runtimes():
            if agent in present:
                return present[agent]
    return next(iter(present.values()), (None, None, None))


def session_key():
    """Return (variable, value, agent) for the session: the active runtime's id, else the pane key."""
    found = runtime_session()
    if found[0]:
        return found
    for var, agent in SESSION_VARS:
        value = os.environ.get(var, "").strip()
        if agent is None and value:
            return var, value, agent
    return None, None, None


def current_agent():
    """Orca agent id of the runtime this session runs in, if known."""
    _, _, agent = session_key()
    return agent or os.environ.get("ODD_FLOW_AGENT", "").strip() or None


def orca_terminal():
    """Handle of the Orca terminal this session runs in, or None.

    Orca addresses worker reports to the launching terminal's mailbox; without
    this handle `orchestration worker-start` fails with no_active_sender_terminal.
    """
    handle = os.environ.get("ORCA_TERMINAL_HANDLE", "").strip()
    # The handle reaches the session context through the SessionStart hook;
    # anything outside a plain identifier is treated as no terminal.
    # Structured chats carry a synthetic structworker_ handle that no terminal verb accepts.
    if handle.startswith("structworker_"):
        return None
    return handle if ORCA_HANDLE_RE.fullmatch(handle) else None


def orca_chat():
    """Agent session id when running in an Orca chat session without a terminal, or None."""
    if orca_terminal():
        return None
    if os.environ.get("ORCA_STRUCTURED_SESSION", "").strip() != "1":
        return None
    session_id = os.environ.get("ORCA_AGENT_SESSION_ID", "").strip()
    return session_id if ORCA_HANDLE_RE.fullmatch(session_id) else None


def hc_command():
    """Command argv prefix for herdr-core (`hc`), or None when not installed."""
    override = os.environ.get("HC_CLI_COMMAND", "").strip()
    if override:
        return [override]
    found = shutil.which("hc")
    return [found] if found else None


def hc_status():
    """Probe the current herdr-core (`hc`) terminal; return (terminal_id, reason, info_dict)."""
    tid = os.environ.get("HC_TERMINAL_ID", "").strip()
    if not tid:
        return None, "unset", None
    if not HC_TERMINAL_RE.fullmatch(tid):
        return None, "malformed", None
    cmd = hc_command()
    if cmd is None:
        return None, "missing", None
    try:
        proc = subprocess.run(
            [*cmd, "get", "--json", "--", tid],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=3,
        )
    except subprocess.TimeoutExpired:
        return None, "timeout", None
    except OSError:
        return None, "exec_error", None
    if proc.returncode != 0:
        return None, "exit_error", None
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return None, "invalid", None
    if not isinstance(data, dict):
        return None, "invalid", None
    address = data.get("address")
    if not isinstance(address, str) or not address.strip():
        return None, "invalid", None
    if data.get("state") == "finished":
        return None, "finished", None
    return tid, "ok", data


def hc_terminal():
    """Terminal id of the active herdr-core (`hc`) terminal, or None."""
    return hc_status()[0]


def t3_thread(hc_tid):
    """Id of the T3 Code thread that launches workers, or None when Orca or hc does."""
    if orca_terminal() or orca_chat() or hc_tid:
        return None
    thread = os.environ.get("T3CODE_THREAD_ID", "").strip()
    # Like the Orca handle, the id reaches the session context.
    return thread if T3_THREAD_RE.fullmatch(thread) else None


def t3_target(agent, model, effort):
    """`target` for T3 Code's delegate_task, or None when native subagents or no driver apply."""
    if agent == current_agent() or agent not in T3_DRIVERS:
        return None
    driver, effort_option = T3_DRIVERS[agent]
    target = {"driverKind": driver}
    if model:
        target["model"] = model
    if effort:
        target["options"] = {effort_option: effort}
    return target


def orca_line(mode=None, *, has_hc=False, has_t3=False):
    handle = orca_terminal()
    if handle:
        return f"orca: terminal {handle}; workers launch through Orca"
    chat = orca_chat()
    if chat:
        return f"orca: chat session {chat}; workers start with worker-start without opening a terminal"
    if has_hc:
        suffix = "workers launch through hc"
    elif has_t3:
        suffix = "workers launch through T3 Code"
    else:
        fallback = "subagents" if mode == "full-delegation" else "subagents or inline"
        suffix = f"workers fall back to {fallback}"
    raw = os.environ.get("ORCA_TERMINAL_HANDLE", "").strip()
    if raw.startswith("structworker_") and raw != "structworker_" and ORCA_HANDLE_RE.fullmatch(raw):
        return f"orca: no Orca terminal (chat handle without an active chat session); {suffix}"
    if raw:
        return f"orca: ORCA_TERMINAL_HANDLE is malformed (ignored); {suffix}"
    return f"orca: no Orca terminal (ORCA_TERMINAL_HANDLE unset); {suffix}"


def hc_line(mode=None, *, hc_state=None, has_t3=False):
    tid, reason, _ = hc_status() if hc_state is None else hc_state
    if reason == "unset":
        return None
    has_orca = bool(orca_terminal() or orca_chat())
    if reason == "ok":
        if has_orca:
            return f"hc: terminal {tid}; Orca is active so workers launch through Orca"
        return f"hc: terminal {tid}; workers launch through hc"
    if has_orca:
        return f"hc: HC_TERMINAL_ID ignored ({reason}); workers launch through Orca"
    if has_t3:
        return f"hc: HC_TERMINAL_ID ignored ({reason}); workers launch through T3 Code"
    fallback = "subagents" if mode == "full-delegation" else "subagents or inline"
    return f"hc: HC_TERMINAL_ID ignored ({reason}); workers fall back to {fallback}"


def session_file(value):
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", value)
    return os.path.join(home_dir(), "sessions", f"{safe}.json")


def write_json_atomic(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2)
            handle.write("\n")
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def _state_path_error(exc, path, *, winerror=None):
    if isinstance(exc, _UnmappedNtStatusError):
        return exc
    if winerror is not None:
        return OSError(exc.errno, exc.strerror, str(path), winerror)
    return OSError(exc.errno, exc.strerror, str(path))


def _has_file_ancestor(path):
    # Windows may report a path beneath a regular file as missing.
    return any(parent.is_file() for parent in Path(path).parents)


def remove_session_file(path, *, dir_fd=None, label="session binding"):
    """Remove a state file; return False if missing, raise ProfileError on failure."""
    if os.name == "nt" and dir_fd is not None:
        kernel32, handle, scanned = dir_fd
        scanned_id, cutoff = scanned[path]
        return _remove_pinned_windows_file(kernel32, handle, path, scanned_id, cutoff, label)
    try:
        os.unlink(os.path.basename(path) if dir_fd is not None else path, dir_fd=dir_fd)
    except FileNotFoundError as exc:
        if os.name == "nt" and dir_fd is None and _has_file_ancestor(path):
            raise ProfileError(f"{path}: cannot remove {label}: parent is not a directory") from exc
        return False
    except OSError as exc:
        detail = _state_path_error(exc, path) if dir_fd is not None else exc
        raise ProfileError(f"{path}: cannot remove {label}: {detail}") from exc
    return True


def read_raw():
    """Return (text, document) of the profiles file; ("", None) when it does not exist."""
    path = profiles_path()
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except FileNotFoundError as exc:
        if _has_file_ancestor(path):
            raise ProfileError(f"{path}: cannot read profiles: parent is not a directory") from exc
        return "", None
    except OSError as exc:
        hint = ""
        if exc.errno == errno.EPERM:
            hint = (". A terminal sandbox or OS permissions may block reads outside the workspace."
                    " Re-run the command outside the sandbox.")
        raise ProfileError(f"{path}: cannot read profiles: {exc}{hint}") from exc
    except UnicodeDecodeError as exc:
        raise ProfileError(f"{path}: cannot read profiles: not UTF-8 ({exc})") from exc
    try:
        return text, json.loads(text)
    except (ValueError, RecursionError) as exc:
        raise ProfileError(f"{path}: invalid JSON: {exc}") from exc


def load_profiles():
    """Return the validated profile document, or an empty one when no file exists."""
    path = profiles_path()
    _, doc = read_raw()
    if doc is None:
        return {"default": None, "profiles": {}, "workflow": {}, "path": path, "exists": False}
    return validate_doc(doc, path)


def validate_fallback(fb, where):
    if not isinstance(fb, dict):
        raise ProfileError(f"{where}: 'fallback' must be an object")
    extra = set(fb) - set(ENTRY_FIELDS)
    if extra:
        raise ProfileError(f"{where}: 'fallback' has unknown fields {sorted(extra)}")
    if not fb:
        raise ProfileError(f"{where}: 'fallback' must specify 'agent' or 'model'")
    for field in ENTRY_FIELDS:
        if field in fb and (not isinstance(fb[field], str) or not fb[field].strip()):
            raise ProfileError(f"{where}: fallback '{field}' must be a non-empty string")
    if "effort" in fb and "model" not in fb:
        raise ProfileError(f"{where}: fallback 'effort' requires 'model'")


def validate_doc(doc, path):
    """Validate a raw profile document; return its normalized view."""
    if not isinstance(doc, dict):
        raise ProfileError(f"{path}: top level must be an object")
    profiles = doc.get("profiles", {})
    if not isinstance(profiles, dict):
        raise ProfileError(f"{path}: 'profiles' must be an object")
    for name, roles in profiles.items():
        if not isinstance(roles, dict):
            raise ProfileError(f"{path}: profile '{name}' must be an object")
        for role, entry in roles.items():
            where = f"{path}: profile '{name}', role '{role}'"
            if role not in ROLES:
                raise ProfileError(f"{where}: unknown role (known: {', '.join(ROLES)})")
            if not isinstance(entry, dict):
                raise ProfileError(f"{where}: must be an object")
            extra = set(entry) - set(ROLE_ENTRY_FIELDS)
            if extra:
                raise ProfileError(f"{where}: unknown fields {sorted(extra)}")
            for field in ENTRY_FIELDS:
                if field in entry and (not isinstance(entry[field], str) or not entry[field].strip()):
                    raise ProfileError(f"{where}: '{field}' must be a non-empty string")
            if "effort" in entry and "model" not in entry:
                raise ProfileError(f"{where}: 'effort' requires 'model'")
            if "fallback" in entry:
                validate_fallback(entry["fallback"], where)
    default = doc.get("default")
    if default is not None and not isinstance(default, str):
        raise ProfileError(f"{path}: 'default' must be a string")
    if default is not None and default not in profiles:
        raise ProfileError(f"{path}: default profile '{default}' is not defined")
    workflow = doc.get("workflow", {})
    if not isinstance(workflow, dict):
        raise ProfileError(f"{path}: 'workflow' must be an object")
    for name, entry in workflow.items():
        where = f"{path}: workflow '{name}'"
        if name not in profiles:
            raise ProfileError(f"{where}: profile is not defined")
        if not isinstance(entry, dict):
            raise ProfileError(f"{where}: must be an object")
        extra = set(entry) - set(WORKFLOW_FIELDS)
        if extra:
            raise ProfileError(f"{where}: unknown fields {sorted(extra)}")
        mode = entry.get("orchestratorMode", DEFAULT_MODE)
        if mode not in MODES:
            raise ProfileError(f"{where}: unknown orchestratorMode '{mode}' (known: {', '.join(MODES)})")
    return {"default": default, "profiles": profiles, "workflow": workflow, "path": path, "exists": True}


def read_session():
    """Return (data, var) of this session's binding file; data is {} when there is none."""
    var, value, _ = session_key()
    if not value:
        return {}, var
    path = session_file(value)
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError as exc:
        if _has_file_ancestor(path):
            raise ProfileError(f"{path}: unreadable session binding: parent is not a directory") from exc
        return {}, var
    except UnicodeDecodeError as exc:
        raise ProfileError(f"{path}: unreadable session binding: not UTF-8 ({exc})") from exc
    except (OSError, ValueError, RecursionError) as exc:
        raise ProfileError(f"{path}: unreadable session binding: {exc}") from exc
    if not isinstance(data, dict):
        raise ProfileError(f"{path}: session binding must be an object")
    name, mode = data.get("profile"), data.get("mode")
    if name is not None and (not isinstance(name, str) or not name):
        raise ProfileError(f"{path}: session binding has an invalid profile")
    if mode is not None and mode not in MODES:
        raise ProfileError(f"{path}: session binding has unknown mode '{mode}' (known: {', '.join(MODES)})")
    if name is None and mode is None:
        raise ProfileError(f"{path}: session binding has no profile")
    return data, var


def read_binding():
    data, var = read_session()
    if not data.get("profile"):
        return None
    return data["profile"], f"session ({var})"


def write_session(data):
    """Write this session's binding, or remove it when it holds nothing."""
    var, value, _ = session_key()
    if not value:
        raise ProfileError("no session id found (Claude, Codex, Antigravity or ORCA_PANE_KEY); launch with ODD_PROFILE instead")
    path = session_file(value)
    data = {k: v for k, v in data.items() if k in ("profile", "mode") and v}
    if not data:
        remove_session_file(path)
        return var
    try:
        write_json_atomic(path, {**data, "key": var, "updated_at": int(time.time())})
    except OSError as exc:
        raise ProfileError(f"cannot write session binding: {exc}") from exc
    return var


def selected_profile(doc):
    """Return (name, source). name is None when no profile applies."""
    binding = read_binding()
    if binding:
        name, source = binding
    elif os.environ.get("ODD_PROFILE", "").strip():
        name, source = os.environ["ODD_PROFILE"].strip(), "env ODD_PROFILE"
    elif doc["default"]:
        name, source = doc["default"], "file default"
    else:
        return None, "none"
    if name not in doc["profiles"]:
        known = ", ".join(sorted(doc["profiles"])) or "none"
        raise ProfileError(f"profile '{name}' from {source} is not defined in {doc['path']} (known: {known})")
    return name, source


def env_mode():
    """Return (mode, source) from ODD_ORCHESTRATOR_MODE, or None when it is unset or blank."""
    env = os.environ.get(MODE_ENV, "").strip()
    if not env:
        return None
    if env not in MODES:
        raise ProfileError(f"{MODE_ENV}: unknown mode '{env}' (known: {', '.join(MODES)})")
    return env, f"env {MODE_ENV}"


def resolve_mode(doc, name):
    """Return (mode, source) of the orchestrator mode for the selected profile name.

    Order: the ODD_ORCHESTRATOR_MODE override, this session's `session-mode`,
    the profile's `workflow` entry, then organic. An unknown value fails rather
    than falling back, so a typo never silently runs the other mode.
    """
    env = env_mode()
    if env:
        return env
    data, var = read_session()
    if data.get("mode"):
        return data["mode"], f"session ({var})"
    entry = doc["workflow"].get(name) if name else None
    if entry and "orchestratorMode" in entry:
        return entry["orchestratorMode"], f"profile {name}"
    return DEFAULT_MODE, "default"


def mode_reference(mode):
    return f"references/mode-{mode}.md"


def mode_line(doc, name):
    mode, source = resolve_mode(doc, name)
    return f"mode: {mode} ({source}); rules: {mode_reference(mode)}"


def shell_quote(value):
    """Single-quote a value for the shell of an Orca terminal, always, so the command reads the same everywhere.

    Orca terminals run PowerShell on Windows and a POSIX shell elsewhere.
    """
    if sys.platform == "win32":
        # PowerShell also ends a single-quoted string at a typographic single quote.
        return "'" + re.sub("['\u2018\u2019\u201a\u201b]", lambda m: m.group() * 2, value) + "'"
    return "'" + value.replace("'", "'\\''") + "'"


def launch_arg(label, value):
    """Quote a model or effort for a launch command, refusing on Windows what cannot pass intact.

    Windows rebuilds a command line for each native program, and Windows PowerShell 5.1
    neither escapes an embedded '"' nor keeps a trailing '\\' from escaping the closing
    quote, so such a value could add flags to the worker or swallow the ones after it.
    """
    if sys.platform == "win32" and re.search(r'["\\\s]', value):
        raise ProfileError(
            f"{label} {value!r} must not contain a double quote, a backslash or whitespace on Windows"
        )
    return shell_quote(value)


def terminal_command(agent, model, effort):
    """Command for `orca terminal create` when the agent cannot use `worker-start --agent`.

    Only Codex on Windows needs one: its workspace-write sandbox cannot reach Orca's
    named pipe there, so codex-worker.ps1 selects --approve-for-me and sets the network
    override that lets it reach Orca. Elsewhere Codex starts with `worker-start --agent codex`.
    """
    if agent != "codex" or sys.platform != "win32":
        return None
    args = [launch_arg(label, arg) for label, arg in (("model", model), ("effort", effort)) if arg]
    # Windows clients refuse every script by default, and RemoteSigned refuses
    # one extracted from a downloaded archive.
    launcher = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]
    return " ".join(launcher + [shell_quote(CODEX_LAUNCHER_WINDOWS)] + args)


# Agents whose CLI Orca can start in a split pane with --model and --effort flags.
SPLIT_CLIS = {"claude": "claude", "antigravity": "agy"}


def _build_target(agent, model, effort, *, chat, hc_tid, terminal=False):
    """Launch fields shared by a role's primary entry and its fallback."""
    flags = ["--agent", agent]
    if model:
        flags += ["--model", model]
        if effort:
            flags += ["--effort", effort]
    non_chat = terminal or not chat
    command = terminal_command(agent, model, effort if model else None) if non_chat else None
    split_command = command
    if non_chat and agent in SPLIT_CLIS:
        split_command = SPLIT_CLIS[agent]
        if model:
            split_command += f" --model {launch_arg('model', model)}"
            if effort:
                split_command += f" --effort {launch_arg('effort', effort)}"
        if agent == "claude":
            split_command += f" --settings {shell_quote(CLAUDE_WORKER_SETTINGS)}"
    target = {
        "flags": flags,
        "launch": "terminal" if command else "worker-start",
        "terminal_command": command,
        "split_command": split_command,
    }
    if t3_thread(hc_tid) and (t3 := t3_target(agent, model, effort)):
        target["t3_target"] = t3
    return target


def _role_agent_model(roles, role, author=None):
    """Agent and model a role would launch with, without probing the runtime."""
    if author is not None:
        agent, sep, model = author.partition("/")
        agent, model = agent.strip(), model.strip()
        if not agent or (sep and not model):
            raise ProfileError(f"invalid --author '{author}': expected <agent>[/<model>]")
        return agent, (model if sep else None)
    entry = roles.get(role)
    if entry is None and role.startswith("review-"):
        entry = roles.get("review")
    if isinstance(entry, dict):
        return entry.get("agent") or current_agent(), entry.get("model")
    return current_agent(), None


def _writer_match_detail(writer_agent, writer_model, target_agent, target_model):
    """Return 'matches writer (<agent> / <model>)' when target shares the writer identity, else None."""
    if writer_agent is not None and target_agent == writer_agent and (
        target_model == writer_model or target_model is None or writer_model is None
    ):
        return f"matches writer ({writer_agent} / {writer_model or 'agent default model'})"
    return None


def _evaluate_fallback(roles, role, primary_agent, primary_model, fb, *, author=None):
    fb_agent = fb.get("agent") or primary_agent
    fb_model, fb_effort = fb.get("model"), fb.get("effort")
    summary = {"agent": fb_agent, "model": fb_model, "effort": fb_effort}
    if (fb_agent, fb_model) == (primary_agent, primary_model):
        return {**summary, "usable": False, "reason": "same agent and model as primary"}
    if role in INDEPENDENT_ROLES:
        writer_agent, writer_model = _role_agent_model(roles, "write", author=author)
        if writer_agent is None:
            return {**summary, "usable": False, "reason": "writer agent is unknown; cannot verify independence"}
        if detail := _writer_match_detail(writer_agent, writer_model, fb_agent, fb_model):
            return {**summary, "usable": False, "reason": f"{detail}; independent role cannot use it"}
    return {**summary, "usable": True}


def resolve_role(doc, role, *, selection=None, _hc_tid=_UNSET, use_fallback=False, author=None, terminal=False):
    if role not in ROLES:
        raise ProfileError(f"unknown role '{role}' (known: {', '.join(ROLES)})")
    name, source = selected_profile(doc) if selection is None else selection
    roles = doc["profiles"].get(name, {}) if name else {}
    if author is not None:
        _role_agent_model(roles, "write", author=author)
    entry = roles.get(role)
    entry_role = role
    if role in OPTIONAL_ROLES and entry is None:
        if use_fallback:
            raise ProfileError(f"role '{role}' is not configured in profile '{name or 'none'}'")
        if terminal:
            raise ProfileError(
                f"role '{role}' has no terminal launcher command (not configured in profile '{name or 'none'}'); only Codex on Windows uses one"
            )
        chat = orca_chat()
        hc_tid = hc_terminal() if _hc_tid is _UNSET else _hc_tid
        result = {
            "role": role,
            "profile": name,
            "profile_source": source,
            "configured": False,
            "entry_role": None,
            "agent": None,
            "model": None,
            "effort": None,
            "flags": [],
            "notice": f"profile: {name or 'none'} ({source}) | {role} -> unset (skip)",
            "launch": None,
            "terminal_command": None,
            "orca_terminal": orca_terminal(),
            "split_command": None,
        }
        if chat:
            result["orca_chat"] = chat
        if hc_tid:
            result["hc_terminal"] = hc_tid
        if thread := t3_thread(hc_tid):
            result["t3_thread"] = thread
        return result
    if entry is None and role.startswith("review-"):
        entry, entry_role = roles.get("review"), "review"
    from_profile = (entry is not None) if role in OPTIONAL_ROLES else bool(entry)
    entry = dict(entry or {})
    agent = entry.get("agent") or current_agent()
    if not agent:
        raise ProfileError(
            f"cannot determine the agent for role '{role}': add it to the profile or set ODD_FLOW_AGENT"
        )
    fb = entry.get("fallback")
    fb_summary = _evaluate_fallback(roles, role, agent, entry.get("model"), fb, author=author) if fb else None
    if use_fallback:
        if fb_summary is None:
            raise ProfileError(f"role '{role}' has no fallback configured")
        if not fb_summary["usable"]:
            raise ProfileError(f"fallback for '{role}' cannot be used: {fb_summary['reason']}")
    chat = orca_chat()
    hc_tid = hc_terminal() if _hc_tid is _UNSET else _hc_tid
    if use_fallback:
        target_agent, target_model, target_effort = (fb_summary[key] for key in ENTRY_FIELDS)
    else:
        target_agent, target_model, target_effort = agent, entry.get("model"), entry.get("effort")
    independence_warning = None
    if role in INDEPENDENT_ROLES and (name is not None or author is not None):
        writer_agent, writer_model = _role_agent_model(roles, "write", author=author)
        if detail := _writer_match_detail(writer_agent, writer_model, target_agent, target_model):
            independence_warning = f"{detail}; role is not independent"
    target = _build_target(target_agent, target_model, target_effort, chat=chat, hc_tid=hc_tid, terminal=terminal)
    if terminal and not target["terminal_command"]:
        raise ProfileError(
            f"role '{role}' has no terminal launcher command ({target_agent} on {sys.platform}); only Codex on Windows uses one"
        )
    parts = [agent, entry.get("model") or "agent default model"]
    if entry.get("effort"):
        parts.append(f"effort {entry['effort']}")
    if use_fallback:
        fb_parts = [target_agent, target_model or "agent default model"]
        if target_effort:
            fb_parts.append(f"effort {target_effort}")
        notice = (
            f"profile: {name or 'none'} ({source}) | {role} role fallback -> {' / '.join(fb_parts)}"
            f" (primary: {' / '.join(parts)})"
        )
    else:
        notice = (
            f"profile: {name or 'none'} ({source}) | {role} -> " + " / ".join(parts)
            + ("" if from_profile else " (role not in profile)")
        )
    result = {
        "role": role,
        "profile": name,
        "profile_source": source,
        **({"configured": True} if role in OPTIONAL_ROLES else {}),
        "entry_role": entry_role if from_profile else None,
        "agent": target_agent,
        "model": target_model,
        "effort": target_effort,
        "flags": target["flags"],
        "notice": notice,
        "launch": target["launch"],
        "terminal_command": target["terminal_command"],
        "orca_terminal": orca_terminal(),
        "split_command": target["split_command"],
    }
    if use_fallback:
        result["used_fallback"] = True
        result["primary"] = {"agent": agent, "model": entry.get("model"), "effort": entry.get("effort")}
    elif fb_summary is not None:
        result["fallback"] = fb_summary
    if chat:
        result["orca_chat"] = chat
    if hc_tid:
        result["hc_terminal"] = hc_tid
    if independence_warning:
        result["independence_warning"] = independence_warning
    if thread := t3_thread(hc_tid):
        result["t3_thread"] = thread
        if "t3_target" in target:
            result["t3_target"] = target["t3_target"]
    return result


def fallback_text(fb):
    parts = [fb["agent"], fb["model"] or "agent default model"]
    if fb["effort"]:
        parts.append(f"effort {fb['effort']}")
    return " / ".join(parts)


def cmd_resolve(args):
    result = resolve_role(
        load_profiles(), args.role, use_fallback=args.fallback, author=args.author, terminal=args.terminal
    )
    if args.json:
        print(json.dumps(result))
    else:
        print(result["notice"])
        if warning := result.get("independence_warning"):
            print(f"warning: {warning}")
        if result["flags"]:
            print(" ".join(result["flags"]))
        if result["terminal_command"]:
            print(f"launch: terminal ({result['terminal_command']})")
        if fb := result.get("fallback"):
            print(f"fallback: {fallback_text(fb)}" if fb["usable"] else f"fallback: unavailable ({fb['reason']})")


def cmd_use(args):
    doc = load_profiles()
    if args.name not in doc["profiles"]:
        known = ", ".join(sorted(doc["profiles"])) or "none"
        raise ProfileError(f"profile '{args.name}' is not defined in {doc['path']} (known: {known})")
    # Binding a profile drops a session mode override, so the new profile's own mode applies.
    var = write_session({"profile": args.name})
    note = " (bound to the Orca pane, not the conversation)" if var == "ORCA_PANE_KEY" else ""
    print(f"profile: {args.name} bound to this session via {var}{note}")
    print(mode_line(doc, args.name))


def cmd_session_mode(args):
    doc = load_profiles()
    if not session_key()[1]:
        raise ProfileError("no session id found (Claude, Codex, Antigravity or ORCA_PANE_KEY); launch with ODD_ORCHESTRATOR_MODE instead")
    data, _ = read_session()
    var = write_session({**data, "mode": args.mode})
    note = " (bound to the Orca pane, not the conversation)" if var == "ORCA_PANE_KEY" else ""
    print(f"mode: {args.mode} bound to this session via {var}{note}")
    name, _ = selected_profile(doc)
    print(mode_line(doc, name))


def cmd_clear(_args):
    var, value, _ = session_key()
    if not value:
        print("no session id found; nothing to clear")
        return
    path = session_file(value)
    if remove_session_file(path):
        print(f"session binding removed ({var})")
    else:
        print("no session binding for this session")


def cmd_list(args):
    doc = load_profiles()
    if not args.json and not doc["exists"]:
        print(f"no profiles file at {doc['path']}; every role uses the current agent and its own model")
        return
    profiles = []
    for name in sorted(doc["profiles"]):
        profiles.append({
            "name": name,
            "default": name == doc["default"],
            "mode": doc["workflow"].get(name, {}).get("orchestratorMode", DEFAULT_MODE),
            "roles": doc["profiles"][name],
        })
    if args.json:
        print(json.dumps({
            "path": doc["path"] if doc["exists"] else None,
            "default": doc["default"],
            "profiles": profiles,
        }))
    else:
        for profile in profiles:
            marker = " (default)" if profile["default"] else ""
            roles = ", ".join(sorted(profile["roles"])) or "no roles"
            print(f"{profile['name']}{marker}: {roles} | mode: {profile['mode']}")


def cmd_show(args):
    if args.author is not None:
        _role_agent_model({}, "write", author=args.author)
    doc = load_profiles()
    var, _, _ = session_key()
    name, source = selected_profile(doc)
    profile_roles = doc["profiles"].get(name, {}) if name else {}
    shown_roles = BASE_ROLES + tuple(role for role in OPTIONAL_ROLES if role in profile_roles)
    if args.json:
        mode, mode_source = resolve_mode(doc, name)
        hc_tid = hc_status()[0]
        roles = {}
        for role in shown_roles:
            entry = resolve_role(doc, role, selection=(name, source), _hc_tid=hc_tid, author=args.author)
            roles[role] = {field: entry[field] for field in ENTRY_FIELDS}
            if "fallback" in entry:
                roles[role]["fallback"] = entry["fallback"]
            if "independence_warning" in entry:
                roles[role]["independence_warning"] = entry["independence_warning"]
        hidden_warnings = {}
        for role in INDEPENDENT_ROLES:
            if role not in shown_roles and role in profile_roles:
                try:
                    entry = resolve_role(doc, role, selection=(name, source), _hc_tid=hc_tid, author=args.author)
                    if "independence_warning" in entry:
                        hidden_warnings[role] = entry["independence_warning"]
                except ProfileError:
                    pass
        payload = {
            "profile": name,
            "source": source,
            "session_key": var,
            "agent": current_agent(),
            "mode": mode,
            "mode_source": mode_source,
            "rules": mode_reference(mode),
            "roles": roles,
            "orca_terminal": orca_terminal(),
        }
        if hidden_warnings:
            payload["independence_warnings"] = hidden_warnings
        if chat := orca_chat():
            payload["orca_chat"] = chat
        if hc_tid:
            payload["hc_terminal"] = hc_tid
        if thread := t3_thread(hc_tid):
            payload["t3_thread"] = thread
        print(json.dumps(payload))
        return
    print(f"profile: {name or 'none'} ({source}); session key: {var or 'none'}; agent: {current_agent() or 'unknown'}")
    print(mode_line(doc, name))
    hc_state = hc_status()
    hc_tid = hc_state[0]
    for role in shown_roles:
        try:
            resolved = resolve_role(doc, role, _hc_tid=hc_tid, author=args.author)
            line = "  " + resolved["notice"].split(" | ", 1)[1]
            if fb := resolved.get("fallback"):
                detail = fallback_text(fb) if fb["usable"] else f"{fallback_text(fb)} - unusable: {fb['reason']}"
                line += f" (fallback: {detail})"
            if warning := resolved.get("independence_warning"):
                line += f" - warning: {warning}"
            print(line)
        except ProfileError as exc:
            print(f"  {role} -> error: {exc}")
    for role in INDEPENDENT_ROLES:
        if role not in shown_roles and role in profile_roles:
            try:
                resolved = resolve_role(doc, role, selection=(name, source), _hc_tid=hc_tid, author=args.author)
                if warning := resolved.get("independence_warning"):
                    print(f"  warning: {role} {warning}")
            except ProfileError as exc:
                print(f"  {role} -> error: {exc}")
    mode = resolve_mode(doc, name)[0]
    thread = t3_thread(hc_tid)
    print(orca_line(mode, has_hc=bool(hc_tid), has_t3=bool(thread)))
    extra = hc_line(mode, hc_state=hc_state, has_t3=bool(thread))
    if extra is not None:
        print(extra)
    if thread:
        print(f"t3: thread {thread}; roles on another agent go through delegate_task, "
              "roles on the session's agent go to native subagents")


def mode_state():
    """Return the resolved orchestrator mode dict for the active session."""
    # The override is the first source, so it answers even when the profiles file is invalid.
    override = env_mode()
    if override:
        mode, source = override
        try:
            name, profile_source = selected_profile(load_profiles())
        except ProfileError:
            name, profile_source = None, None  # an invalid file must not hide the override
    else:
        doc = load_profiles()
        name, profile_source = selected_profile(doc)
        mode, source = resolve_mode(doc, name)
    return {
        "mode": mode,
        "source": source,
        "profile": name,
        "rules": mode_reference(mode),
        "profile_source": profile_source,
    }


def cmd_mode(args):
    state = mode_state()
    if args.json:
        print(json.dumps(state))
    else:
        print(f"mode: {state['mode']} ({state['source']}); rules: {state['rules']}")


PATH_AGENT_CLIS = (
    ("claude", "claude"),
    ("codex", "codex"),
    ("agy", "antigravity"),
    ("pi", "pi"),
)


def orca_agents():
    """Agent ids Orca reports as installed, in Orca's order."""
    try:
        out = subprocess.run(
            [os.environ.get("ORCA_CLI_COMMAND", "orca"), "agent", "installed", "--json"],
            capture_output=True, timeout=30, check=True,
        ).stdout
        # A Windows subprocess reader thread cannot propagate decoding errors.
        data = json.loads(out.decode("utf-8"))
    except (OSError, subprocess.SubprocessError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ProfileError(f"cannot list Orca agents: {exc}") from exc
    items = data.get("result", data)
    if isinstance(items, dict):
        items = items.get("agents", [])
    return [item["id"] for item in items if isinstance(item, dict) and item.get("id")]


def installed_agents():
    """Return (source, agent_ids, orca_error) from Orca, or from PATH when Orca cannot answer."""
    try:
        return "orca", orca_agents(), None
    except ProfileError as exc:
        # Malformed output from an existing Orca process still fails closed rather than masking corruption.
        if isinstance(exc.__cause__, (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired)):
            agents = [agent for cli, agent in PATH_AGENT_CLIS if shutil.which(cli)]
            return "path", agents, str(exc)
        raise


def _fallback_warnings(doc):
    warnings = []
    for name, roles in sorted(doc["profiles"].items()):
        for role, entry in sorted(roles.items()):
            fb = entry.get("fallback")
            if not fb:
                continue
            primary_agent, primary_model = _role_agent_model(roles, role)
            summary = _evaluate_fallback(roles, role, primary_agent, primary_model, fb)
            if not summary["usable"]:
                warnings.append(f"{name}.{role}.fallback: unusable: {summary['reason']}")
    return warnings


def _worker_tokens_warning():
    try:
        hook_path = Path(__file__).resolve().parents[3] / "scripts" / "prompt-submit.py"
        spec = importlib.util.spec_from_file_location("odd_flow_prompt_submit", hook_path)
        if spec is None or spec.loader is None:
            raise OSError(f"cannot create module spec for {hook_path}")
        hook = importlib.util.module_from_spec(spec)
        prev = sys.dont_write_bytecode
        sys.dont_write_bytecode = True
        try:
            spec.loader.exec_module(hook)
        finally:
            sys.dont_write_bytecode = prev
    except Exception as exc:
        return f"worker-tokens check skipped: {exc}"
    try:
        tokens_dir = hook.worker_tokens_path()
    except ValueError as exc:
        return f"worker-tokens: {exc}"
    try:
        hook.check_worker_tokens_dir(tokens_dir)
    except FileNotFoundError:
        return None
    except (ValueError, OSError) as exc:
        if os.name == "nt":
            hint = "fix: see orca-plugin/README.md#worker-dispatch-prompts"
        else:
            hint = f"fix: chmod 700 {shell_quote(str(tokens_dir))}"
        return f"{exc} ({hint})"
    return None


def _antigravity_rule_warning(doc, source):
    if source != "orca":
        return None
    agy_roles = []
    for name, roles in sorted(doc["profiles"].items()):
        for role, entry in sorted(roles.items()):
            if entry.get("agent") == "antigravity":
                agy_roles.append(f"{name}.{role}")
            if entry.get("fallback", {}).get("agent") == "antigravity":
                agy_roles.append(f"{name}.{role}.fallback")
    if not agy_roles:
        return None
    if os.name == "nt":
        rule_body = r"regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\r\n]*"
    else:
        rule_body = "regex:orca orchestration (brief|send|check|ask|reply|task-update)"
    preferred = f"command({rule_body})"
    accepted = {preferred, f"unsandboxed({rule_body})"}
    settings_path = Path.home() / ".gemini" / "antigravity-cli" / "settings.json"
    try:
        with open(settings_path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        reason = "settings file missing"
    except (OSError, UnicodeDecodeError, ValueError, RecursionError) as exc:
        reason = f"cannot read settings: {exc}"
    else:
        perms = data.get("permissions") if isinstance(data, dict) else None
        allow = perms.get("allow") if isinstance(perms, dict) else None
        if isinstance(allow, list) and any(isinstance(item, str) and item in accepted for item in allow):
            return None
        reason = "rule not configured"
    return (
        f"Antigravity lifecycle allow rule ({reason}) for {', '.join(agy_roles)}; "
        f"add {json.dumps(preferred)} to permissions.allow in {settings_path}"
    )


def cmd_check(_args):
    doc = load_profiles()
    source, agent_ids, orca_error = installed_agents()
    installed = set(agent_ids)
    missing_detail = "is not installed or enabled in Orca" if source == "orca" else "is not installed on PATH"
    problems = [
        f"{name}.{role}: agent '{entry['agent']}' {missing_detail}"
        for name, roles in sorted(doc["profiles"].items())
        for role, entry in sorted(roles.items())
        if entry.get("agent") and entry["agent"] not in installed
    ] + [
        f"{name}.{role}.fallback: agent '{entry['fallback']['agent']}' {missing_detail}"
        for name, roles in sorted(doc["profiles"].items())
        for role, entry in sorted(roles.items())
        if entry.get("fallback", {}).get("agent") and entry["fallback"]["agent"] not in installed
    ]
    listed = ", ".join(sorted(a for a in installed if a))
    if source == "orca":
        print(f"Orca agents: {listed}")
    else:
        print(f"PATH agents: {listed}")
        print(f"Orca unavailable: {orca_error}")
    if problems:
        print("\n".join(problems))
    else:
        print("all profile agents are available (models are only checked at launch)")
    warnings = _fallback_warnings(doc)
    if token_warning := _worker_tokens_warning():
        warnings.append(token_warning)
    if agy_warning := _antigravity_rule_warning(doc, source):
        warnings.append(agy_warning)
    for warning in warnings:
        print(f"warning: {warning}")
    if problems:
        sys.exit(1)


def codex_models():
    """Listed models and their efforts from Codex's own models cache, or None if unreadable."""
    path = os.path.join(
        os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex"),
        "models_cache.json",
    )
    try:
        with open(path, encoding="utf-8") as handle:
            cache = json.load(handle)
    except (OSError, ValueError):
        return None
    models = cache.get("models") if isinstance(cache, dict) else None
    if not isinstance(models, list):
        return None
    result = []
    for model in models:
        if not isinstance(model, dict) or not isinstance(model.get("slug"), str) or not model["slug"]:
            continue
        if model.get("visibility", "list") != "list":
            continue
        levels = model.get("supported_reasoning_levels")
        efforts = [level["effort"] for level in levels if isinstance(level, dict)
                   and isinstance(level.get("effort"), str) and level["effort"]] if isinstance(levels, list) else []
        result.append({"id": model["slug"], "efforts": efforts})
    return result


def orca_models(agent):
    """Models Orca lists for an agent as {"id", "efforts"} dicts, or None when it gives no usable list."""
    argv = [os.environ.get("ORCA_CLI_COMMAND", "orca"), "agent", "models", "--agent", agent, "--json"]
    try:
        # A file, not a pipe: after a timeout kill, Windows run() reads pipes to EOF, so a surviving descendant would stall it.
        with tempfile.TemporaryFile() as out:
            subprocess.run(argv, stdout=out, stderr=subprocess.DEVNULL, timeout=ORCA_MODELS_TIMEOUT_SECS, check=True)
            out.seek(0)
            data = json.loads(out.read().decode("utf-8"))
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    result = data.get("result") if isinstance(data, dict) else None
    entries = result.get("models") if isinstance(result, dict) else None
    if not isinstance(entries, list):
        return None
    entries = [entry for entry in entries if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"]]
    listed = {entry["id"] for entry in entries}
    models = []
    for entry in entries:
        target = entry.get("resolvedModel")
        if isinstance(target, str) and target != entry["id"] and target in listed:
            continue
        levels = entry.get("efforts")
        efforts = [level["value"] for level in levels if isinstance(level, dict)
                   and isinstance(level.get("value"), str) and level["value"]] if isinstance(levels, list) else []
        if entry.get("effortsKnown") is False:
            efforts = []
        if agent == "antigravity":
            efforts = [effort for effort in efforts if effort in ANTIGRAVITY_EFFORTS]
        models.append({"id": entry["id"], "efforts": efforts})
    return models or None


def discover():
    """Agents available to launch and the models each one is known to accept.

    Uses Orca when it can answer, otherwise falls back to known CLIs on PATH.
    With Orca, models come from `orca agent models` when it lists some, all queried
    together within one time limit; otherwise (and under PATH discovery) from Codex's
    models cache or the built-in Claude list. `verified` is true when the models come
    from Orca or the agent's own data, false for the built-in Claude list, and null
    when there is no source at all.
    """
    try:
        source, agents, orca_error = installed_agents()
    except ProfileError as exc:
        return {"discovery": "orca", "agents": [], "orca_error": str(exc)}
    result = {"discovery": source, "agents": []}
    if orca_error is not None:
        result["orca_error"] = orca_error
    if source == "orca":
        with ThreadPoolExecutor(max_workers=len(agents) or 1) as pool:
            listings = pool.map(orca_models, agents)
    else:
        listings = (None for _ in agents)
    for agent, listed in zip(agents, listings):
        entry = {"id": agent, "models": [], "verified": None, "source": None}
        if listed is not None:
            entry.update(models=listed, verified=True, source="orca agent models")
        elif agent == "codex":
            models = codex_models()
            if models is not None:
                entry.update(models=models, verified=True, source="codex models cache")
        elif agent == "claude":
            entry.update(
                models=[{"id": model, "efforts": list(CLAUDE_EFFORTS)} for model in CLAUDE_MODELS],
                verified=False, source="built-in list",
            )
        result["agents"].append(entry)
    return result


def cmd_discover(args):
    result = discover()
    if args.json:
        print(json.dumps(result))
        return
    if result["discovery"] == "path":
        print(f"Agents from PATH (Orca unavailable: {result['orca_error']})")
    elif "orca_error" in result:
        print(f"Orca agents unavailable: {result['orca_error']}")
    for agent in result["agents"]:
        if not agent["models"]:
            print(f"{agent['id']}: agent default model only (no model list found)")
            continue
        models = ", ".join(
            f"{model['id']} ({', '.join(model['efforts'])})" if model["efforts"] else model["id"]
            for model in agent["models"]
        )
        state = "verified" if agent["verified"] else "unverified"
        print(f"{agent['id']}: {models} [{state}: {agent['source']}]")


def inline(value):
    """One-line JSON for a role entry, in the `{ "agent": "x" }` style of a hand-written file."""
    if isinstance(value, dict) and value:
        return "{ " + ", ".join(f"{dumps(k)}: {inline(v)}" for k, v in value.items()) + " }"
    return dumps(value)


def dumps(value, **kwargs):
    """JSON text that keeps non-ASCII characters as written, so diffs show only real changes."""
    return json.dumps(value, ensure_ascii=False, **kwargs)


def format_doc(doc):
    """Serialize the profile document with one line per role, so diffs show only real changes."""
    lines = ["{"]
    items = list(doc.items())
    for i, (key, value) in enumerate(items):
        comma = "," if i < len(items) - 1 else ""
        if key == "workflow" and isinstance(value, dict) and value:
            lines.append('  "workflow": {')
            entries = list(value.items())
            for k, (name, entry) in enumerate(entries):
                wcomma = "," if k < len(entries) - 1 else ""
                lines.append(f"    {dumps(name)}: {inline(entry)}{wcomma}")
            lines.append(f"  }}{comma}")
            continue
        if key != "profiles" or not isinstance(value, dict) or not value:
            body = dumps(value, indent=2).replace("\n", "\n  ")
            lines.append(f"  {dumps(key)}: {body}{comma}")
            continue
        lines.append('  "profiles": {')
        profiles = list(value.items())
        for j, (name, roles) in enumerate(profiles):
            pcomma = "," if j < len(profiles) - 1 else ""
            if not isinstance(roles, dict) or not roles:
                lines.append(f"    {dumps(name)}: {inline(roles)}{pcomma}")
                continue
            lines.append(f"    {dumps(name)}: {{")
            entries = list(roles.items())
            for k, (role, entry) in enumerate(entries):
                rcomma = "," if k < len(entries) - 1 else ""
                lines.append(f"      {dumps(role)}: {inline(entry)}{rcomma}")
            lines.append(f"    }}{pcomma}")
        lines.append(f"  }}{comma}")
    lines.append("}")
    return "\n".join(lines) + "\n"


def write_text_atomic(path, text):
    """Replace a user-owned file atomically: follow a symlink to its target, keep its mode."""
    target = os.path.realpath(path)
    try:
        mode = os.stat(target).st_mode & 0o7777
    except FileNotFoundError:
        mode = 0o644
    tmp = None
    try:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".tmp-")
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, target)
    except OSError as exc:
        if tmp and os.path.exists(tmp):
            os.unlink(tmp)
        raise ProfileError(f"cannot write {target}: {exc}") from exc


def write_profiles(text_before, doc, yes):
    """Validate doc, print the diff against the current file, and write it only with yes."""
    path = profiles_path()
    validate_doc(doc, path)
    after = format_doc(doc)
    if json.loads(after) != doc:
        raise ProfileError("internal error: formatted profiles do not round-trip; nothing written")
    diff = "".join(difflib.unified_diff(
        text_before.splitlines(keepends=True), after.splitlines(keepends=True),
        fromfile=path, tofile=path,
    ))
    if not diff:
        print("no changes")
        return False
    print(diff, end="" if diff.endswith("\n") else "\n")
    if not yes:
        print("dry run: nothing written; re-run with --yes to write")
        return False
    write_text_atomic(path, after)
    return True


def cmd_save(args):
    try:
        with open(args.roles_file, encoding="utf-8") as handle:
            roles = json.load(handle)
    except (OSError, ValueError) as exc:  # ValueError covers bad JSON and non-UTF-8 bytes
        raise ProfileError(f"{args.roles_file}: cannot read roles: {exc}") from exc
    if not isinstance(roles, dict):
        raise ProfileError(f"{args.roles_file}: roles must be an object of role -> entry")
    text, doc = read_raw()
    doc = doc if doc is not None else {"profiles": {}}
    if not isinstance(doc, dict) or not isinstance(doc.get("profiles", {}), dict):
        validate_doc(doc, profiles_path())
    doc.setdefault("profiles", {})
    if args.name in doc["profiles"] and not args.replace:
        raise ProfileError(f"profile '{args.name}' already exists; pass --replace to overwrite it")
    doc["profiles"][args.name] = roles
    if write_profiles(text, doc, args.yes):
        print(f"profile '{args.name}' saved to {profiles_path()}")


def cmd_default(args):
    text, doc = read_raw()
    view = validate_doc(doc, profiles_path()) if doc is not None else {"profiles": {}}
    if args.name not in view["profiles"]:
        known = ", ".join(sorted(view["profiles"])) or "none"
        raise ProfileError(f"profile '{args.name}' is not defined in {profiles_path()} (known: {known})")
    if view["default"] == args.name:
        print(f"'{args.name}' is already the default profile; nothing written")
        return
    if "default" in doc:
        doc["default"] = args.name
    else:
        doc = {"default": args.name, **doc}
    if write_profiles(text, doc, args.yes):
        print(f"default profile: {args.name}")


def cmd_set_mode(args):
    text, doc = read_raw()
    view = validate_doc(doc, profiles_path()) if doc is not None else {"profiles": {}, "workflow": {}}
    if args.name not in view["profiles"]:
        known = ", ".join(sorted(view["profiles"])) or "none"
        raise ProfileError(f"profile '{args.name}' is not defined in {profiles_path()} (known: {known})")
    current = view["workflow"].get(args.name, {}).get("orchestratorMode", DEFAULT_MODE)
    if current == args.mode:
        print(f"profile '{args.name}' is already {args.mode}; nothing written")
        return
    workflow = {k: dict(v) for k, v in view["workflow"].items()}
    if args.mode == DEFAULT_MODE:
        # Organic is the default: drop the entry instead of writing it, and an empty map with it.
        entry = workflow.pop(args.name, {})
        entry.pop("orchestratorMode", None)
        if entry:
            workflow[args.name] = entry
    else:
        workflow.setdefault(args.name, {})["orchestratorMode"] = args.mode
    # Keep the map in the profiles' order so the diff stays stable.
    ordered = {name: workflow[name] for name in view["profiles"] if name in workflow}
    if ordered:
        doc["workflow"] = ordered
    else:
        doc.pop("workflow", None)
    if write_profiles(text, doc, args.yes):
        print(f"profile '{args.name}' mode: {args.mode}")


def _win32():
    """Return kernel32 with the handle functions that Windows state cleanup requires."""
    try:
        import ctypes
        from ctypes import wintypes

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CreateFileW.argtypes = [
            wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
            wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE,
        ]
        kernel32.CreateFileW.restype = wintypes.HANDLE
        kernel32.GetFileInformationByHandle.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
        kernel32.GetFileInformationByHandle.restype = wintypes.BOOL
        kernel32.GetFileInformationByHandleEx.argtypes = [
            wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD,
        ]
        kernel32.GetFileInformationByHandleEx.restype = wintypes.BOOL
        kernel32.SetFileInformationByHandle.argtypes = [
            wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD,
        ]
        kernel32.SetFileInformationByHandle.restype = wintypes.BOOL
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle.restype = wintypes.BOOL
        nt_create_file = ctypes.WinDLL("ntdll").NtCreateFile
        nt_create_file.argtypes = [
            ctypes.POINTER(wintypes.HANDLE), wintypes.DWORD, ctypes.c_void_p,
            ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
            wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
        ]
        nt_create_file.restype = wintypes.LONG
        kernel32._nt_create_file = nt_create_file
    except (ImportError, OSError, AttributeError) as exc:
        raise ProfileError(f"state cleanup requires Windows Win32 handle support: {exc}") from exc
    return kernel32


@contextmanager
def _windows_handle(path, access, share, flags, disposition=3):  # 3: OPEN_EXISTING
    """Yield (kernel32, handle) for path; raise OSError when it cannot be opened."""
    kernel32 = _win32()
    import ctypes

    handle = kernel32.CreateFileW(str(path), access, share, None, disposition, flags, None)
    if handle == ctypes.c_void_p(-1).value:  # INVALID_HANDLE_VALUE
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        yield kernel32, handle
    finally:
        kernel32.CloseHandle(handle)


def _windows_file_info(kernel32, handle):
    import ctypes
    from ctypes import wintypes

    class ByHandleFileInformation(ctypes.Structure):
        _fields_ = [
            ("dwFileAttributes", wintypes.DWORD), ("ftCreationTime", wintypes.FILETIME),
            ("ftLastAccessTime", wintypes.FILETIME), ("ftLastWriteTime", wintypes.FILETIME),
            ("dwVolumeSerialNumber", wintypes.DWORD), ("nFileSizeHigh", wintypes.DWORD),
            ("nFileSizeLow", wintypes.DWORD), ("nNumberOfLinks", wintypes.DWORD),
            ("nFileIndexHigh", wintypes.DWORD), ("nFileIndexLow", wintypes.DWORD),
        ]

    info = ByHandleFileInformation()
    if not kernel32.GetFileInformationByHandle(handle, ctypes.byref(info)):
        raise ctypes.WinError(ctypes.get_last_error())
    return info


@contextmanager
def _windows_relative_handle(kernel32, parent, name, access, share, disposition=1):  # 1: FILE_OPEN
    import ctypes
    from ctypes import wintypes

    class UnicodeString(ctypes.Structure):
        _fields_ = [("Length", wintypes.USHORT), ("MaximumLength", wintypes.USHORT),
                    ("Buffer", ctypes.c_void_p)]

    class ObjectAttributes(ctypes.Structure):
        _fields_ = [
            ("Length", wintypes.ULONG), ("RootDirectory", wintypes.HANDLE),
            ("ObjectName", ctypes.POINTER(UnicodeString)), ("Attributes", wintypes.ULONG),
            ("SecurityDescriptor", ctypes.c_void_p), ("SecurityQualityOfService", ctypes.c_void_p),
        ]

    class IoStatusBlock(ctypes.Structure):
        _fields_ = [("StatusOrPointer", ctypes.c_void_p), ("Information", ctypes.c_size_t)]

    if name in ("", ".", "..") or any(char in name for char in "\\/:\0"):
        raise OSError(errno.EINVAL, "invalid relative state entry")
    encoded = name.encode("utf-16-le", errors="surrogatepass")
    name_buffer = ctypes.create_string_buffer(encoded)
    relative = UnicodeString(len(encoded), len(encoded), ctypes.addressof(name_buffer))
    attributes = ObjectAttributes(ctypes.sizeof(ObjectAttributes), parent, ctypes.pointer(relative), 0x40)
    handle = wintypes.HANDLE()
    # FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT.
    status = kernel32._nt_create_file(
        ctypes.byref(handle), access | 0x00100000, ctypes.byref(attributes),
        ctypes.byref(IoStatusBlock()), None, 0, share, disposition, 0x00200020, None, 0,
    ) & 0xFFFFFFFF
    if status in (0xC0000034, 0xC000003A):  # OBJECT_NAME_NOT_FOUND, OBJECT_PATH_NOT_FOUND
        raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT))
    if status == 0xC0000022:  # ACCESS_DENIED
        raise ctypes.WinError(5)
    if status == 0xC0000043:  # SHARING_VIOLATION
        raise ctypes.WinError(32)
    if status != 0:
        raise _UnmappedNtStatusError(
            errno.EIO, f"cannot open relative state entry (NTSTATUS 0x{status:08X})", ntstatus=status
        )
    try:
        yield handle
    finally:
        kernel32.CloseHandle(handle)


def _windows_file_id(kernel32, handle):
    import ctypes

    class FileIdInfo(ctypes.Structure):
        _fields_ = [("VolumeSerialNumber", ctypes.c_uint64), ("FileId", ctypes.c_ubyte * 16)]

    info = FileIdInfo()
    if kernel32.GetFileInformationByHandleEx(handle, 18, ctypes.byref(info), ctypes.sizeof(info)):
        file_id = bytes(info.FileId)
        if any(file_id):
            return info.VolumeSerialNumber, file_id
    return None


def _windows_directory_entries(kernel32, handle):
    import ctypes
    import struct

    # FILE_ID_EXTD_DIR_INFO up to (but not including) its variable-length FileName.
    header = struct.Struct("<II6q4I16s")
    buffer = ctypes.create_string_buffer(64 * 1024)
    info_class = 20  # FileIdExtdDirectoryRestartInfo
    while kernel32.GetFileInformationByHandleEx(handle, info_class, buffer, len(buffer)):
        info_class = 19  # FileIdExtdDirectoryInfo
        offset = 0
        while True:
            next_offset, _, _, _, mtime, _, _, _, attrs, name_size, _, _, file_id = (
                header.unpack_from(buffer, offset)
            )
            start = offset + header.size
            name = buffer[start:start + name_size].decode("utf-16-le", errors="surrogatepass")
            if name not in (".", ".."):
                yield name, attrs, mtime, file_id
            if not next_offset:
                break
            offset += next_offset
    error = ctypes.get_last_error()
    if error != 18:  # ERROR_NO_MORE_FILES
        raise ctypes.WinError(error)


def _windows_mtime(ticks):
    return (ticks - 116_444_736_000_000_000) / 10_000_000


def _pin_windows_chain(pins, base, parts, parent=None, *, linked=None):
    """Pin each directory and return the leaf handle, None if missing, or linked if a reparse point."""
    path = base
    if parent is not None:
        kernel32, handle = parent
    for part in ((None, *parts) if parent is None else parts):
        if part is not None:
            path /= part
        # A base failure names the requested state directory, as on POSIX.
        target = base.joinpath(*parts) if part is None else path
        try:
            # FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE, sharing read and write.
            # Windows ignores the share mode of an attribute-only handle: FILE_LIST_DIRECTORY
            # makes the missing FILE_SHARE_DELETE block renaming or removing the directory.
            if part is None:
                kernel32, handle = pins.enter_context(_windows_handle(path, 0x00100081, 0x3, 0x02000000))
            else:
                handle = pins.enter_context(_windows_relative_handle(kernel32, handle, part, 0x81, 0x3))
            info = _windows_file_info(kernel32, handle)
        except FileNotFoundError as exc:
            if part is not None or not _has_file_ancestor(path):
                return None
            error = NotADirectoryError(errno.ENOTDIR, os.strerror(errno.ENOTDIR))
            raise _state_path_error(error, target) from exc
        except OSError as exc:
            raise _state_path_error(exc, target) from exc
        if part is not None and info.dwFileAttributes & 0x0400:  # FILE_ATTRIBUTE_REPARSE_POINT
            return linked
        if not info.dwFileAttributes & 0x10:  # FILE_ATTRIBUTE_DIRECTORY
            error = NotADirectoryError(errno.ENOTDIR, os.strerror(errno.ENOTDIR))
            raise _state_path_error(error, target)
    return kernel32, handle


def _windows_state_file_matches(kernel32, handle, path, scanned_id, cutoff, label, action):
    info = _windows_file_info(kernel32, handle)
    changed = f"{path}: cannot {action} {label}: it changed since it was scanned"
    if info.dwFileAttributes & 0x0410:  # Reparse point or directory.
        raise ProfileError(changed)
    identity = _windows_file_id(kernel32, handle)
    if identity is None or not any(scanned_id):
        raise ProfileError(f"{path}: cannot {action} {label}: no file ID")
    # The listing and this open refer to the same volume through the pinned leaf.
    if identity[1] != scanned_id:
        raise ProfileError(changed)
    written = info.ftLastWriteTime
    ticks = written.dwHighDateTime << 32 | written.dwLowDateTime
    return cutoff is None or _windows_mtime(ticks) < cutoff


def _remove_pinned_windows_file(kernel32, parent, path, scanned_id, cutoff, label):
    try:
        # Deny delete sharing so the verified name cannot change before disposition.
        with _windows_relative_handle(kernel32, parent, path.name, 0x00010080, 0x3) as handle:
            import ctypes

            if not _windows_state_file_matches(kernel32, handle, path, scanned_id, cutoff, label, "remove"):
                return False
            delete = ctypes.c_ubyte(1)  # FILE_DISPOSITION_INFO.DeleteFile
            if not kernel32.SetFileInformationByHandle(  # 4: FileDispositionInfo
                    handle, 4, ctypes.byref(delete), ctypes.sizeof(delete)):
                raise ctypes.WinError(ctypes.get_last_error())
    except FileNotFoundError:
        return False
    except OSError as exc:
        detail = _state_path_error(exc, path)
        raise ProfileError(f"{path}: cannot remove {label}: {detail}") from exc
    return True


@contextmanager
def _open_state_dir(base, *parts, pinned_parent=None, linked=None):
    """Follow the configured base, but not symlinks inside odd-flow state.

    pinned_parent is base already opened by the caller, who keeps ownership of it.
    Yield None for a missing directory, or `linked` for a symlinked/junctioned
    directory. Otherwise yield a directory descriptor or, on Windows, the pinned
    leaf handle and scanned IDs.
    """
    if os.name == "nt":
        with ExitStack() as pins:
            leaf = _pin_windows_chain(pins, base, parts, pinned_parent, linked=linked)
            yield (*leaf, {}) if isinstance(leaf, tuple) else leaf
        return
    flags = os.O_RDONLY | os.O_DIRECTORY
    try:
        fd = os.open(base, flags) if pinned_parent is None else os.dup(pinned_parent)
    except FileNotFoundError:
        yield None
        return
    except OSError as exc:
        raise _state_path_error(exc, base.joinpath(*parts)) from exc
    try:
        path = base
        for part in parts:
            path /= part
            try:
                if stat.S_ISLNK(os.lstat(part, dir_fd=fd).st_mode):
                    yield linked
                    return
                child = os.open(part, flags | os.O_NOFOLLOW, dir_fd=fd)
            except FileNotFoundError:
                yield None
                return
            except OSError as exc:
                raise _state_path_error(exc, path) from exc
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def _record_state_error(errors, message, cause):
    error = ProfileError(message)
    if errors is None:
        raise error from cause
    errors.append(error)


def discover_plugin_data_dirs(*, errors=None, pinned=False):
    """Yield real odd-flow plugin data directories from installed runtime layouts."""
    home = Path.home()
    claude_config = os.environ.get("CLAUDE_CONFIG_DIR")
    codex_config = Path(os.environ.get("CODEX_HOME") or home / ".codex")
    roots = [home / ".claude", codex_config]
    if claude_config:
        roots.insert(0, Path(claude_config))
    roots = [(root.absolute() / "plugins/data", False) for root in roots]
    roots.append((home.absolute() / ".gemini/antigravity-cli/plugin_data", True))
    found = set()
    for root, antigravity in dict.fromkeys(roots):
        try:
            with _open_state_dir(root) as fd:
                if fd is None:
                    continue
                reported = suppressed = 0
                reported_keys = set()
                windows = os.name == "nt"
                if windows:
                    kernel32, parent, _ = fd
                    entries = _windows_directory_entries(kernel32, parent)
                else:
                    entries = os.listdir(fd)
                for item in entries:
                    entry = item[0] if windows else item
                    if not (entry == "odd-flow" if antigravity else entry.startswith("odd-flow-")):
                        continue
                    path = root / entry
                    try:
                        if windows:
                            _, attrs, _, scanned_id = item
                            if attrs & 0x0410 != 0x10:  # Directory, not a reparse point.
                                continue
                            access, share = (0x81, 0x3) if pinned else (0x80, 0x7)
                            with _windows_relative_handle(kernel32, parent, entry, access, share) as child:
                                info = _windows_file_info(kernel32, child)
                                if info.dwFileAttributes & 0x0410 != 0x10:
                                    continue
                                identity = _windows_file_id(kernel32, child)
                                if identity is None or not any(scanned_id):
                                    _record_state_error(errors, f"{path}: cannot discover plugin data: no file ID", None)
                                    continue
                                if identity[1] != scanned_id:
                                    message = f"{path}: cannot discover plugin data: it changed since it was scanned"
                                    _record_state_error(errors, message, None)
                                    continue
                                if identity not in found:
                                    found.add(identity)
                                    yield (path, (kernel32, child)) if pinned else path
                            continue
                        info = os.lstat(entry, dir_fd=fd)
                    except FileNotFoundError:
                        continue
                    except OSError as exc:
                        # A flood of one error must not hide a later, different one.
                        ntstatus = getattr(exc, "ntstatus", None)
                        if ntstatus is None and isinstance(exc, _UnmappedNtStatusError):
                            ntstatus = exc.strerror
                        error_key = (
                            type(exc),
                            exc.errno,
                            getattr(exc, "winerror", None),
                            ntstatus,
                        )
                        if reported < 5 or (error_key not in reported_keys and reported < 10):
                            reported += 1
                            detail = _state_path_error(exc, path)
                            _record_state_error(errors, f"{path}: cannot discover plugin data: {detail}", exc)
                        else:
                            suppressed += 1
                        reported_keys.add(error_key)
                        continue
                    identity = info.st_dev, info.st_ino
                    if stat.S_ISDIR(info.st_mode) and identity not in found:
                        found.add(identity)
                        yield root / entry
                if suppressed:
                    message = f"{root}: cannot discover plugin data: {suppressed} more error(s) suppressed"
                    _record_state_error(errors, message, None)
        except NotADirectoryError:
            continue
        except OSError as exc:
            path = root / exc.filename if exc.filename else root
            detail = _state_path_error(exc, path)
            _record_state_error(errors, f"{root}: cannot discover plugin data: {detail}", exc)


def _state_folders(data_dirs):
    yield "session_bindings", Path(home_dir()), ("sessions",), "session binding", None
    for data_dir in data_dirs:
        if isinstance(data_dir, tuple):
            base, parent = data_dir
            parts = ()
        else:
            data_dir = Path(data_dir)
            base, parts, parent = data_dir.parent, (data_dir.name,), None
        yield "prompt_sessions", base, (*parts, "prompt-sessions"), "prompt-hook record", parent
        yield "session_modes", base, (*parts, "session-modes"), "mode-notice record", parent


def _list_state_files(fd, folder, label, cutoff, errors, deadline, *, remove=False):
    windows = os.name == "nt"
    try:
        # Automatic cleanup must not enumerate an entire directory before checking the deadline.
        if windows:
            kernel32, parent, scanned = fd
            listing = nullcontext(_windows_directory_entries(kernel32, parent))
        else:
            listing = nullcontext(os.listdir(fd)) if deadline is None else os.scandir(fd)
    except OSError as exc:
        detail = _state_path_error(exc, folder)
        raise ProfileError(f"{folder}: cannot read {label}s: {detail}") from exc
    with listing as entries:
        entries = iter(entries)
        while True:
            try:
                item = next(entries, None)
            except OSError as exc:
                if not windows:
                    raise
                raise _state_path_error(exc, folder, winerror=getattr(exc, "winerror", None)) from exc
            if item is None:
                return
            if deadline is not None and time.monotonic() >= deadline:
                return
            if windows:
                entry, attrs, mtime, scanned_id = item
                if attrs & 0x0410 or (cutoff is not None and _windows_mtime(mtime) >= cutoff):
                    continue
            else:
                entry = item if deadline is None else item.name
            if not (entry.endswith(".json") if label == "session binding" else RECORD_NAME_RE.fullmatch(entry)):
                continue
            path = folder / entry
            try:
                if windows:
                    if deadline is not None and time.monotonic() >= deadline:
                        return
                    if remove:
                        scanned[path] = scanned_id, cutoff
                        yield path
                        scanned.pop(path)
                    else:
                        with _windows_relative_handle(kernel32, parent, entry, 0x80, 0x7) as handle:
                            if _windows_state_file_matches(
                                kernel32, handle, path, scanned_id, cutoff, label, "inspect",
                            ):
                                yield path
                    continue
                info = os.lstat(entry, dir_fd=fd)
            except FileNotFoundError:
                continue
            except OSError as exc:
                detail = _state_path_error(exc, path)
                _record_state_error(errors, f"{path}: cannot inspect {label}: {detail}", exc)
                continue
            if stat.S_ISREG(info.st_mode) and (cutoff is None or info.st_mtime < cutoff):
                if deadline is not None and time.monotonic() >= deadline:
                    return
                yield path


def _scan_session_state(data_dirs, cutoff, *, remove, errors=None, deadline=None,
                        start_index=0, progress=None):
    result = {key: [] for key in ("session_bindings", "prompt_sessions", "session_modes")}
    bindings_found = False
    if start_index == 0 and progress is None:
        # Discovery may yield pinned handles that stay open only while the generator is suspended.
        scan_order = enumerate(_state_folders(data_dirs))
    else:
        folders = list(_state_folders(data_dirs))
        scan_order = (((start_index + offset) % len(folders), folders[(start_index + offset) % len(folders)])
                      for offset in range(len(folders)))
    if progress is not None:
        progress.update(exhausted=False, next_index=0)
    for index, (key, base, parts, label, parent) in scan_order:
        if deadline is not None and time.monotonic() >= deadline:
            if progress is not None:
                progress.update(exhausted=True, next_index=index)
            break
        folder = base.joinpath(*parts)
        try:
            with ExitStack() as stack:
                fd = stack.enter_context(_open_state_dir(base, *parts, pinned_parent=parent))
                if fd is None:
                    continue
                if key == "session_bindings":
                    bindings_found = True
                for path in _list_state_files(fd, folder, label, cutoff, errors, deadline, remove=remove):
                    if remove:
                        try:
                            if not remove_session_file(path, dir_fd=fd, label=label):
                                continue
                        except ProfileError as exc:
                            errors.append(exc)
                            continue
                    result[key].append(path)
        except OSError as exc:
            _record_state_error(errors, f"{folder}: cannot read {label}s: {exc}", exc)
        except ProfileError as exc:
            if errors is None:
                raise
            errors.append(exc)
        # A folder that stops at the deadline is passed over so a later start reaches the next ones.
        if deadline is not None and time.monotonic() >= deadline:
            if progress is not None:
                progress.update(exhausted=True, next_index=(index + 1) % len(folders))
            break
    return result, bindings_found


def list_session_state(data_dirs, *, cutoff=None):
    """List regular state files per category without removing them; cutoff is an mtime."""
    return _scan_session_state(data_dirs, cutoff, remove=False)[0]


def prune_session_state(data_dirs, cutoff, *, errors=None, deadline=None, start_index=0, progress=None):
    """Return removed counts, optionally collecting failures or stopping at a monotonic deadline.

    The scan begins at folder start_index and wraps around. A progress dict receives `exhausted`
    and the `next_index` to resume from.
    """
    if errors is None:
        errors = []
    removed, bindings_found = _scan_session_state(
        data_dirs, cutoff, remove=True, errors=errors, deadline=deadline,
        start_index=start_index, progress=progress,
    )
    counts = {key: len(paths) for key, paths in removed.items()}
    if not bindings_found:
        counts["session_bindings"] = None
    return counts


def cmd_prune(args):
    if os.name == "nt":
        _win32()
    # Older Python versions advertise lstat's dir_fd support under stat.
    elif (not hasattr(os, "O_DIRECTORY")
            or not {os.open, os.stat, os.unlink} <= os.supports_dir_fd
            or os.listdir not in os.supports_fd):
        raise ProfileError("prune requires O_DIRECTORY and directory file descriptor support")
    cutoff = time.time() - args.days * 86400
    errors = []
    counts = prune_session_state(
        discover_plugin_data_dirs(errors=errors, pinned=os.name == "nt"), cutoff, errors=errors,
    )
    suffix = f"older than {args.days} days"
    bindings = counts["session_bindings"]
    if bindings is None and not errors:
        print("no session bindings")
    else:
        print(f"removed {bindings or 0} session binding(s) {suffix}")
    print(f"removed {counts['prompt_sessions']} prompt-hook record(s) {suffix}")
    print(f"removed {counts['session_modes']} mode-notice record(s) {suffix}", flush=bool(errors))
    if errors:
        for error in errors:
            print(f"odd-flow: {error}", file=sys.stderr)
        return 2


def configure_cli_output():
    if sys.platform != "win32":
        return
    for stream in (sys.stdout, sys.stderr):
        try:
            if getattr(stream, "errors", None) not in ("strict", "surrogateescape", "surrogatepass"):
                continue
            reconfigure = getattr(stream, "reconfigure", None)
            if callable(reconfigure):
                reconfigure(errors="backslashreplace")
        except (AttributeError, OSError, ValueError):
            pass


def main(argv=None):
    configure_cli_output()
    parser = argparse.ArgumentParser(prog="profile.py", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    resolve = sub.add_parser("resolve", help="print launch flags for a role")
    resolve.add_argument("role")
    resolve.add_argument("--json", action="store_true")
    resolve.add_argument("--fallback", action="store_true", help="resolve the role's configured fallback instead")
    resolve.add_argument("--author", help="check independence against <agent>[/<model>] instead of write")
    resolve.add_argument(
        "--terminal",
        action="store_true",
        help="build the terminal launcher even in an Orca chat; exit 2 when the role has none",
    )
    resolve.set_defaults(func=cmd_resolve)
    use = sub.add_parser("use", help="bind a profile to this session")
    use.add_argument("name")
    use.set_defaults(func=cmd_use)
    sub.add_parser("clear", help="remove this session's binding").set_defaults(func=cmd_clear)
    listing = sub.add_parser("list", help="list profiles")
    listing.add_argument("--json", action="store_true")
    listing.set_defaults(func=cmd_list)
    show = sub.add_parser("show", help="show the active profile and every role")
    show.add_argument("--json", action="store_true")
    show.add_argument("--author", help="check independence against <agent>[/<model>] instead of write")
    show.set_defaults(func=cmd_show)
    sub.add_parser("check", help="check profile agents and host readiness").set_defaults(func=cmd_check)
    disc = sub.add_parser("discover", help="list available agents and the models each one accepts")
    disc.add_argument("--json", action="store_true")
    disc.set_defaults(func=cmd_discover)
    save = sub.add_parser("save", help="add or replace a profile (dry run unless --yes)")
    save.add_argument("name")
    save.add_argument("--roles-file", required=True, help="JSON object of role -> {agent, model, effort, optional fallback}")
    save.add_argument("--replace", action="store_true", help="overwrite an existing profile")
    save.add_argument("--yes", action="store_true", help="write the file instead of a dry run")
    save.set_defaults(func=cmd_save)
    default = sub.add_parser("default", help="set the file's default profile (dry run unless --yes)")
    default.add_argument("name")
    default.add_argument("--yes", action="store_true", help="write the file instead of a dry run")
    default.set_defaults(func=cmd_default)
    mode = sub.add_parser("mode", help="show the orchestrator mode that applies to this session")
    mode.add_argument("--json", action="store_true")
    mode.set_defaults(func=cmd_mode)
    set_mode = sub.add_parser("set-mode", help="set a profile's orchestrator mode (dry run unless --yes)")
    set_mode.add_argument("name")
    set_mode.add_argument("mode", choices=MODES)
    set_mode.add_argument("--yes", action="store_true", help="write the file instead of a dry run")
    set_mode.set_defaults(func=cmd_set_mode)
    session_mode = sub.add_parser("session-mode", help="set the orchestrator mode for this session only")
    session_mode.add_argument("mode", choices=MODES)
    session_mode.set_defaults(func=cmd_session_mode)
    prune = sub.add_parser("prune", help="remove old session bindings and hook records")
    prune.add_argument("--days", type=int, default=30)
    prune.set_defaults(func=cmd_prune)
    args = parser.parse_args(argv)
    try:
        return args.func(args) or 0
    except ProfileError as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
