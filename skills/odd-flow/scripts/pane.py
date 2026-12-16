#!/usr/bin/env python3
"""Open an Orca worker in a split pane or a separate tab."""

import argparse
import contextlib
import errno
import io
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import time

if sys.platform == "win32":
    import ctypes
    import msvcrt
    from ctypes import wintypes
    O_NOFOLLOW = O_NONBLOCK = 0
else:
    import fcntl
    import termios
    O_NOFOLLOW, O_NONBLOCK = os.O_NOFOLLOW, os.O_NONBLOCK

# Isolated mode omits the script directory. Always import the bundled profile.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
sys.dont_write_bytecode = True
from profile import PROMPT_ROLES, ROLES, ProfileError, configure_cli_output, load_profiles, orca_chat, orca_line, orca_terminal, resolve_role
import surface


SPLIT_HINT = "A pane may have opened. Check terminal list and close it."
CREATE_HINT = "A terminal may have opened. Check terminal list and close it."
ORCA_TIMEOUT_SECS = 30
ORCA_SPLIT_TIMEOUT_SECS = 40
CONSOLE_PROBE_TIMEOUT_SECS = 2
PS_TIMEOUT_SECS = 2


def run_orca(argv, timeout):
    if sys.platform != "win32":
        return subprocess.run(
            argv, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout,
        )
    # After a timeout kill, Windows run() reads the pipes to EOF, so a descendant still holding
    # them would stall it past the limit. Files have no EOF to wait for.
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        try:
            proc = subprocess.run(argv, stdout=out, stderr=err, timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            # Without pipes the exception carries the time left in the final wait, not the limit.
            exc.timeout = timeout
            raise
        for stream in (out, err):
            stream.seek(0)
        with (
            io.TextIOWrapper(out, encoding="utf-8", errors="replace") as stdout,
            io.TextIOWrapper(err, encoding="utf-8", errors="replace") as stderr,
        ):
            return subprocess.CompletedProcess(argv, proc.returncode, stdout.read(), stderr.read())


def terminal(*args, timeout_context=""):
    hint = {"split": f". {SPLIT_HINT}", "create": f". {CREATE_HINT}"}.get(args[0], "")
    uncertain = hint + timeout_context
    timeout = ORCA_SPLIT_TIMEOUT_SECS if args[0] == "split" else ORCA_TIMEOUT_SECS
    try:
        proc = run_orca([os.environ.get("ORCA_CLI_COMMAND", "orca"), "terminal", *args, "--json"], timeout)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(
            f"Orca terminal {args[0]}: timed out (limit: {exc.timeout}s){uncertain}"
        ) from exc
    try:
        data = json.loads(proc.stdout)
        if not isinstance(data, dict):
            raise ValueError("expected an object")
    except ValueError as exc:
        detail = proc.stderr.strip() or proc.stdout.strip() or str(exc)
        raise RuntimeError(f"Orca terminal {args[0]}: {detail}{uncertain}") from exc
    if proc.returncode or data.get("ok") is False:
        detail = data.get("error") or proc.stderr.strip() or proc.stdout.strip()
        recovery = detail.get("data") if isinstance(detail, dict) else None
        if isinstance(detail, dict):
            detail = detail.get("message") or detail
        if args[0] == "split":
            retrying = args[-2:-1] == ("--retry-split",)
            pending = isinstance(recovery, dict) and recovery.get("splitMayStillComplete") is True
            if pending and retrying and recovery.get("splitId") == args[-1]:
                return None, args[-1]
            if pending and not retrying:
                split_id = recovery.get("splitId")
                if isinstance(split_id, str) and re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", split_id):
                    try:
                        return terminal(*args, "--retry-split", split_id, timeout_context=timeout_context)
                    except (OSError, RuntimeError) as exc:
                        raise RuntimeError(f"{exc} Original split reply for leaf {split_id}: {detail}") from exc
            if pending or retrying:
                detail = str(detail).rstrip(".") + uncertain
        raise RuntimeError(f"Orca terminal {args[0]}: {detail}")
    result = data.get("result", {})
    if args[0] == "split":
        pane = result.get("split") if isinstance(result, dict) else None
        handle = pane.get("handle") if isinstance(pane, dict) else None
        if not isinstance(handle, str) or not handle:
            raise RuntimeError(f"Orca terminal split: missing split handle{uncertain}")
        return handle, None
    return result


def malformed_layout(detail):
    return RuntimeError(f"malformed Orca terminal layout: {detail}")


def right_columns(node, parent, panes_only=False):
    if not isinstance(node, dict):
        raise malformed_layout("expected a node object")
    kind = node.get("type")
    if kind == "terminal":
        handle = node.get("handle")
        if not isinstance(handle, str) or not handle:
            raise malformed_layout("terminal node has no handle")
    elif kind == "pane-split":
        direction = node.get("direction")
        if direction not in ("horizontal", "vertical"):
            raise malformed_layout("invalid pane split direction")
        first, second = node.get("first"), node.get("second")
        if (
            direction == "vertical" and isinstance(first, dict)
            and first.get("type") == "terminal" and first.get("handle") == parent
        ):
            yield second, False
        yield from right_columns(first, parent, panes_only=True)
        yield from right_columns(second, parent, panes_only=True)
    elif not panes_only and kind == "split":
        yield from right_columns(node.get("first"), parent)
        yield from right_columns(node.get("second"), parent)
    elif not panes_only and kind == "group":
        tabs = node.get("tabs")
        if not isinstance(tabs, list):
            raise malformed_layout("group tabs must be a list")
        for tab in tabs:
            if not isinstance(tab, dict):
                raise malformed_layout("expected a tab object")
            panes = tab.get("panes")
            yield from right_columns(panes, parent, panes_only=True)
            if panes["type"] == "terminal" and panes["handle"] == parent:
                yield None, True
    else:
        raise malformed_layout(f"unexpected node type {kind!r}")


def layout_target(layout, parent):
    items = layout.get("visualLayouts") if isinstance(layout, dict) else None
    if not isinstance(items, list):
        raise malformed_layout("visualLayouts must be a list")
    column = None
    parent_alone = False
    for item in items:
        if not isinstance(item, dict):
            raise malformed_layout("expected a visualLayouts entry object")
        for candidate, alone in right_columns(item.get("root"), parent):
            # Keep the first match, but finish traversing to validate the layout.
            if column is None:
                column = candidate
            parent_alone |= alone
    target = max(leaves(column), key=lambda leaf: leaf[0])[1] if column is not None else None
    return target, parent_alone


def leaves(node, height=1):
    if node["type"] == "terminal":
        yield height, node["handle"]
    else:
        child_height = height / 2 if node["direction"] == "horizontal" else height
        # Visit later leaves first so max() breaks height ties in their favor.
        yield from leaves(node["second"], child_height)
        yield from leaves(node["first"], child_height)


CONSOLE_PROBE = r"""
import ctypes, json, sys
from ctypes import wintypes
class Info(ctypes.Structure):
    _fields_ = [("size", wintypes._COORD), ("cursor", wintypes._COORD), ("attributes", wintypes.WORD),
                ("window", wintypes.SMALL_RECT), ("maximum", wintypes._COORD)]
kernel32 = ctypes.WinDLL("kernel32")
kernel32.CreateFileW.restype = wintypes.HANDLE
kernel32.GetConsoleWindow.restype = wintypes.HWND
kernel32.GetConsoleScreenBufferInfo.argtypes = (wintypes.HANDLE, ctypes.POINTER(Info))
kernel32.CloseHandle.argtypes = (wintypes.HANDLE,)
consoles = []
for pid in map(int, sys.argv[1:]):
    kernel32.FreeConsole()
    console = None
    if kernel32.AttachConsole(pid):
        out = kernel32.CreateFileW("CONOUT$", 0xC0000000, 3, None, 3, 0, None)
        if out not in (None, wintypes.HANDLE(-1).value):
            info = Info()
            if kernel32.GetConsoleScreenBufferInfo(out, ctypes.byref(info)):
                console = [bool(kernel32.GetConsoleWindow()), info.window.Right - info.window.Left + 1]
            kernel32.CloseHandle(out)
    consoles.append(console)
print(json.dumps(consoles))
"""


def ancestor_pids():
    class Entry(ctypes.Structure):
        _fields_ = [
            ("dwSize", wintypes.DWORD), ("cntUsage", wintypes.DWORD), ("th32ProcessID", wintypes.DWORD),
            ("th32DefaultHeapID", ctypes.c_size_t), ("th32ModuleID", wintypes.DWORD),
            ("cntThreads", wintypes.DWORD), ("th32ParentProcessID", wintypes.DWORD),
            ("pcPriClassBase", ctypes.c_long), ("dwFlags", wintypes.DWORD),
            ("szExeFile", wintypes.WCHAR * 260),
        ]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel32.Process32FirstW.argtypes = (wintypes.HANDLE, ctypes.POINTER(Entry))
    kernel32.Process32NextW.argtypes = (wintypes.HANDLE, ctypes.POINTER(Entry))
    kernel32.CloseHandle.argtypes = (wintypes.HANDLE,)
    kernel32.OpenProcess.argtypes = (wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
    kernel32.OpenProcess.restype = wintypes.HANDLE
    filetime_ptr = ctypes.POINTER(wintypes.FILETIME)
    kernel32.GetProcessTimes.argtypes = (wintypes.HANDLE, filetime_ptr, filetime_ptr, filetime_ptr, filetime_ptr)

    def creation_time(pid):
        handle = kernel32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
        if not handle:
            return None
        created, exited, kernel, user = (wintypes.FILETIME() for _ in range(4))
        try:
            if kernel32.GetProcessTimes(handle, ctypes.byref(created), ctypes.byref(exited),
                                        ctypes.byref(kernel), ctypes.byref(user)):
                return created.dwHighDateTime, created.dwLowDateTime
            return None
        finally:
            kernel32.CloseHandle(handle)

    snapshot = kernel32.CreateToolhelp32Snapshot(0x2, 0)  # TH32CS_SNAPPROCESS
    if snapshot in (None, wintypes.HANDLE(-1).value):
        raise ctypes.WinError(ctypes.get_last_error())
    parents = {}
    try:
        entry = Entry(dwSize=ctypes.sizeof(Entry))
        more = kernel32.Process32FirstW(snapshot, ctypes.byref(entry))
        while more:
            parents[entry.th32ProcessID] = entry.th32ParentProcessID
            more = kernel32.Process32NextW(snapshot, ctypes.byref(entry))
    finally:
        kernel32.CloseHandle(snapshot)
    child = os.getpid()
    pids, pid = [], parents.get(child)
    child_time = creation_time(child)
    while child_time is not None and pid in parents and pid not in pids:
        parent_time = creation_time(pid)
        if parent_time is None or parent_time > child_time:
            break
        pids.append(pid)
        child_time = parent_time
        pid = parents[pid]
    return pids


def attached_consoles(pids, *, timeout=None):
    # Attaching swaps the process's console, so a child does it: this process
    # keeps its console and std handles for the Orca calls that follow.
    proc = subprocess.run(
        [sys.executable, "-I", "-S", "-c", CONSOLE_PROBE, *map(str, pids)],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True,
        creationflags=subprocess.CREATE_NO_WINDOW,
        timeout=CONSOLE_PROBE_TIMEOUT_SECS if timeout is None else timeout,
    )
    return json.loads(proc.stdout)


def parent_cols(console_pids=None, *, timeout=None):
    if sys.platform == "win32":
        # The agent's shell tool runs in hidden consoles with a default width;
        # the nearest ancestor console that has a window is the Orca pane.
        try:
            pids = console_pids or ancestor_pids()
            if not pids:
                return None
            for pid, console in zip(pids, attached_consoles(pids, timeout=timeout)):
                if console and console[0]:
                    if console_pids is not None and not console_pids:
                        console_pids.append(pid)
                    return console[1] or None
        except subprocess.TimeoutExpired:
            if timeout is not None:
                raise
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
        return None
    pid = os.getppid()
    tty_run = []
    try:
        while pid > 1:
            ps = subprocess.run(
                ["ps", "-o", "ppid=,tty=", "-p", str(pid)],
                capture_output=True, text=True, check=True, timeout=PS_TIMEOUT_SECS,
            )
            next_pid, *ttys = ps.stdout.split()
            next_pid = int(next_pid)
            if ttys and ttys[0] not in {"?", "??"}:
                tty_run.append(ttys[0])
            elif tty_run:
                # The terminal host marks the end of the pane's TTY run.
                break
            if next_pid == pid:
                break
            pid = next_pid
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    for tty in reversed(tty_run):
        try:
            try:
                fd = os.open(f"/dev/{tty}", os.O_RDONLY | os.O_NOCTTY)
            except FileNotFoundError:
                # macOS ps can report sNNN rather than ttysNNN.
                fd = os.open(f"/dev/tty{tty}", os.O_RDONLY | os.O_NOCTTY)
            try:
                size = fcntl.ioctl(fd, termios.TIOCGWINSZ, bytes(8))
                cols = struct.unpack("HHHH", size)[1]
            finally:
                os.close(fd)
        except (OSError, ValueError):
            continue
        if cols:
            return cols
    return None


def recorded_width(path):
    try:
        fd = os.open(path, os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        with os.fdopen(fd, "rb") as record:
            age = time.time() - os.fstat(record.fileno()).st_mtime
            if not 0 <= age <= 10 * 60:
                return None
            before, after = map(int, record.read(32).split())
            return before, after, age
    except (OSError, ValueError):
        return None


@contextlib.contextmanager
def pane_lock(path):
    if sys.platform != "win32":
        fd = os.open(path, os.O_CREAT | os.O_RDONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "r") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield
        return
    fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        while True:
            try:
                msvcrt.locking(fd, msvcrt.LK_LOCK, 1)
                break
            except OSError as exc:
                # LK_LOCK gives up after about ten one-second retries; keep waiting.
                if exc.errno != errno.EDEADLOCK:
                    raise
        try:
            yield
        finally:
            # Closing the handle releases the lock only eventually; unlock first.
            msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
    finally:
        os.close(fd)


def read_spec_role(path):
    try:
        spec_path = Path(path)
        if not spec_path.is_file():
            raise OSError("not a readable regular file")
        text = spec_path.read_text(encoding="utf-8")
    except (OSError, ValueError) as exc:
        raise ProfileError(f"cannot read spec file {path!r}: {exc}") from exc
    first = next((line.strip() for line in text.lstrip("\ufeff").splitlines() if line.strip()), "")
    match = re.fullmatch(r"# Role:[ \t]+([A-Za-z0-9-]+)", first, re.IGNORECASE | re.ASCII)
    if not match:
        raise ProfileError(f"spec file {path!r} has no valid first-line '# Role: <role>' header")
    role = match.group(1).lower()
    if role not in PROMPT_ROLES:
        raise ProfileError(f"unknown role '{role}' in {path!r} (known: {', '.join(PROMPT_ROLES)})")
    return role


def role_base(role):
    return "review" if role in ROLES and role.startswith("review-") else role


def resolve_open_role(args):
    if args.role is None and args.spec_file is None:
        raise ProfileError("pass --role or --spec-file")
    spec_role = read_spec_role(args.spec_file) if args.spec_file is not None else None
    if args.role is not None and spec_role is not None:
        if args.role != spec_role and role_base(args.role) != spec_role:
            raise ProfileError(f"--role {args.role!r} does not match spec role {spec_role!r}")
        return args.role
    return spec_role if spec_role is not None else args.role


def open_pane(args):
    if args.author is not None and not args.fallback:
        raise ProfileError("--author requires --fallback")
    role_name = resolve_open_role(args)
    if args.spec_file is not None and role_base(role_name) == "write":
        surface.check(surface.read_spec(args.spec_file))
    parent = orca_terminal()
    chat = None if parent is not None else orca_chat()
    if parent is None and chat is None:
        raise ProfileError(orca_line())
    role = resolve_role(load_profiles(), role_name, use_fallback=args.fallback, author=args.author)
    if not role.get("configured", True):
        raise ProfileError(f"role '{role_name}' is not configured in profile '{role['profile'] or 'none'}'")
    if chat is not None:
        return (
            dict(
                placement="chat",
                handle=None,
                parent=None,
                target=None,
                reason="chat session; workers start with worker-start without opening a terminal",
                title_error=None,
            ),
            role,
        )
    try:
        min_cols = int(os.environ.get("ODD_FLOW_SPLIT_MIN_COLS", "160"))
        if min_cols <= 0:
            raise ValueError
    except ValueError as exc:
        raise ProfileError("ODD_FLOW_SPLIT_MIN_COLS must be a positive integer") from exc
    try:
        settle_ms = int(os.environ.get("ODD_FLOW_SPLIT_SETTLE_MS", "1000"))
        if settle_ms < 0:
            raise ValueError
    except ValueError as exc:
        raise ProfileError("ODD_FLOW_SPLIT_SETTLE_MS must be a non-negative integer") from exc
    command = role["split_command"]
    quoted_title = json.dumps(args.title, ensure_ascii=False)

    pane_path = os.path.join(tempfile.gettempdir(), f"odd-flow-pane-{parent}")
    width_path = pane_path + ".cols"
    with pane_lock(pane_path + ".lock"):
        target, parent_alone = None, False
        if command is not None:
            layout = terminal("list", "--include-visual-layouts")
            target, parent_alone = layout_target(layout, parent)
        console_pids = [] if sys.platform == "win32" else None
        cols = args.cols
        if cols is None:
            cols = parent_cols() if console_pids is None else parent_cols(console_pids)
        if command is not None and target is None and args.cols is None and settle_ms:
            # The layout can lose its right column before the TTY grows.
            # The deadline is best effort: it bounds the Windows probe wait, not Popen creation or kill/reap.
            deadline = time.monotonic_ns() + settle_ms * 1_000_000
            while cols is not None and cols < min_cols:
                remaining = deadline - time.monotonic_ns()
                if remaining <= 0:
                    break
                time.sleep(min(100_000_000, remaining) / 1_000_000_000)
                if console_pids is None:
                    cols = parent_cols()
                else:
                    remaining = deadline - time.monotonic_ns()
                    if remaining <= 0:
                        break
                    try:
                        cols = parent_cols(
                            console_pids, timeout=min(CONSOLE_PROBE_TIMEOUT_SECS, remaining / 1_000_000_000),
                        )
                    except subprocess.TimeoutExpired:
                        break

        result = dict(placement="tab", handle=None, parent=parent, target=None,
                      cols=cols, min_cols=min_cols, reason=None, title_error=None)
        if command is None:
            result["reason"] = f"no split command for {role['agent']}"
            return result, role
        saved_cols = saved_age = None
        # The parent TTY can lag after a split closes. With the parent alone in its tab, a fresh record of the
        # widths around pane.py's own right split (trusted for 10 minutes) wins over a narrow measured width
        # only while the TTY still reads the post-split width. Any other narrow width wins over the record.
        if (
            target is None and parent_alone and args.cols is None
            and cols is not None and cols < min_cols
        ):
            recorded = recorded_width(width_path)
            if recorded is not None and recorded[0] >= min_cols and recorded[1] == cols:
                saved_cols, _, saved_age = recorded
        direction = None
        if target:
            result.update(placement="split-below", target=target, reason="right column exists")
            direction = "horizontal"
        elif (cols is not None and cols >= min_cols) or saved_cols is not None:
            reason = (
                f"parent terminal has at least {min_cols} columns" if saved_cols is None
                else f"parent terminal measured {cols} columns; recorded width is {saved_cols} columns; "
                     f"using the recorded width ({int(saved_age)}s old) "
                     "because the parent TTY can lag after a split closes"
            )
            result.update(placement="split-right", target=parent, reason=reason)
            direction = "vertical"
        else:
            result["reason"] = (
                "parent terminal width is unknown" if cols is None
                else f"parent terminal is {cols} columns wide (minimum {min_cols})"
            )

        orphan_leaf = None
        if direction is not None:
            timeout_context = (f" Split target: {result['target']}; direction: {direction};"
                               f" intended title: {quoted_title}.")
            handle, orphan_leaf = terminal("split", "--terminal", result["target"], "--direction", direction,
                                           "--command", command, timeout_context=timeout_context)
            if orphan_leaf is None:
                result["handle"] = handle
                if direction == "vertical" and args.cols is None:
                    split_cols = parent_cols() if console_pids is None else parent_cols(console_pids)
                    try:
                        fd = os.open(
                            width_path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC | O_NOFOLLOW | O_NONBLOCK,
                            0o600,
                        )
                        with os.fdopen(fd, "w") as record:
                            if split_cols is not None:
                                record.write(f"{saved_cols or cols}\n{split_cols}\n")
                    except OSError:
                        # The split already succeeded; a missing record must not hide its handle.
                        pass
            else:
                result.update(placement="tab", target=None, reason="split timed out after one retry",
                              orphan_leaf=orphan_leaf)

        if result["placement"] == "tab":
            timeout_context = f" Worktree: current; title: {quoted_title}."
            try:
                baseline = terminal("list", "--worktree", "current", "--limit", "1000")
                rows = baseline.get("terminals") if isinstance(baseline, dict) else None
                if not isinstance(rows, list) or baseline.get("truncated"):
                    raise RuntimeError("terminal list is incomplete")
                handles = [row.get("handle") if isinstance(row, dict) else None for row in rows]
                if any(not isinstance(handle, str) or not handle for handle in handles):
                    raise RuntimeError("terminal list contains a row without a handle")
                timeout_context += f" Pre-create handles: {json.dumps(sorted(set(handles)))}."
            except (OSError, RuntimeError) as exc:
                timeout_context += f" Pre-create handles unavailable: {exc}."
            try:
                created = terminal("create", "--worktree", "current", "--title", args.title,
                                   "--command", command, timeout_context=timeout_context)
                tab = created.get("terminal") if isinstance(created, dict) else None
                handle = tab.get("handle") if isinstance(tab, dict) else None
                if not isinstance(handle, str) or not handle:
                    raise RuntimeError(f"Orca terminal create: missing terminal handle. {CREATE_HINT}{timeout_context}")
            except (OSError, RuntimeError) as exc:
                if orphan_leaf is None:
                    raise
                detail = str(exc).rstrip()
                if not detail.endswith((".", "!", "?")):
                    detail += "."
                raise RuntimeError(f"{detail} Orphan split leaf: {orphan_leaf}.") from exc
            result["handle"] = handle
            return result, role

    try:
        terminal("set-pane-title", "--terminal", handle, "--title", args.title)
    except (OSError, RuntimeError) as exc:
        result["title_error"] = str(exc)
    return result, role


def main():
    configure_cli_output()
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    open_cmd = sub.add_parser("open", help="open a split pane or tab")
    open_cmd.add_argument("--role", help="worker role (required unless --spec-file is given)")
    open_cmd.add_argument("--spec-file", help="worker spec file whose first line gives # Role: <role>")
    open_cmd.add_argument("--title", required=True)
    open_cmd.add_argument("--cols", type=int, help="override the measured parent width")
    open_cmd.add_argument("--fallback", action="store_true", help="open a split pane or tab for the role's configured fallback instead")
    open_cmd.add_argument(
        "--author", help="with --fallback, check independence against <agent>[/<model>] instead of write"
    )
    open_cmd.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        result, role = open_pane(args)
    except (ProfileError, surface.SurfaceError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 2
    except (OSError, RuntimeError) as exc:
        print(f"odd-flow: {exc}", file=sys.stderr)
        return 1
    if args.json:
        result.update({key: role[key] for key in ("role", "agent", "model", "effort")})
        if role.get("used_fallback"):
            result["used_fallback"] = True
        print(json.dumps(result))
    else:
        line = f"pane: {result['placement']} {result['handle'] or '-'}: {result['reason']}"
        if orphan_leaf := result.get("orphan_leaf"):
            line += f"; orphan split leaf: {orphan_leaf}"
        if result["title_error"]:
            line += f"; {result['title_error']}"
        line += " | " + role["notice"].split(" | ", 1)[1]
        print(line.replace("\n", " "))
    return 0


if __name__ == "__main__":
    sys.exit(main())
