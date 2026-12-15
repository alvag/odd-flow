#!/usr/bin/env python3
"""UserPromptSubmit hook: on every prompt, restate full delegation to the coordinator or give the worker role context.

The SessionStart core block is fixed for the whole session. A parent gets a one-time notice
when its mode changes; otherwise organic sessions get no additional context. Always exits 0:
a failure here never blocks a prompt.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import stat
import sys
import time

CODEX = sys.argv[1:] == ["--runtime", "codex"]
ANTIGRAVITY = sys.argv[1:] == ["--runtime", "antigravity"]
ROOT_VAR = "PLUGIN_ROOT" if CODEX else "CLAUDE_PLUGIN_ROOT"
DATA_VAR = "PLUGIN_DATA" if CODEX or ANTIGRAVITY else "CLAUDE_PLUGIN_DATA"
# Antigravity is rooted relative to this script, so inherited root variables cannot redirect it.
PLUGIN_ROOT = (None if ANTIGRAVITY else os.environ.get(ROOT_VAR)) or os.path.dirname(
    os.path.dirname(os.path.abspath(__file__))
)
PROFILE_SCRIPT = os.path.join(PLUGIN_ROOT, "skills", "odd-flow", "scripts", "profile.py")
ORCA_WORKER_PREFIXES = (
    "You are working inside Orca, a multi-agent IDE.",
    "Please carry out this task from my Orca coordinator by following the brief I pasted below.",
    "You are a worker started by Orca, the multi-agent IDE you are running in.",
)
MAIN_LINE = "# odd-flow: main"
WORKER_ROLES = r"(explore|write|verify|review|refute|advise)"
WORKER_ROLE = re.compile(rf"# Role: {WORKER_ROLES}", re.IGNORECASE | re.ASCII)
WORKER_MARKER = re.compile(rf"odd-flow-worker: {WORKER_ROLES} ((?-i:[0-9a-f]{{32}}))", re.IGNORECASE | re.ASCII)


def session_marker(session_id, bucket="prompt-sessions"):
    data = os.environ.get(DATA_VAR)
    if not data or not isinstance(session_id, str) or not session_id:
        return None
    key = hashlib.sha256(session_id.encode("utf-8", errors="surrogatepass")).hexdigest()
    return Path(data) / bucket / key


def record_session_mode(marker, mode):
    if marker is not None:
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text(mode, encoding="ascii")


def evaluate_windows_dacl_sddl(sddl, user_sid):
    if not isinstance(sddl, str) or not isinstance(user_sid, str) or not user_sid:
        return False
    d_index = sddl.find("D:")
    s_index = sddl.find("S:")
    if d_index == -1 or (s_index != -1 and s_index < d_index):
        return False

    after_d = sddl[d_index + 2:]
    flags_match = re.match(r"^((?:P|AI|AR)*)", after_d, re.IGNORECASE | re.ASCII)
    flags = flags_match.group(1) if flags_match else ""
    after_flags = after_d[len(flags):]
    if after_flags == "NO_ACCESS_CONTROL" or after_flags.startswith("NO_ACCESS_CONTROL" + "S:"):
        return False

    allowed_sids = {"SY", "S-1-5-18", "BA", "S-1-5-32-544", user_sid.upper()}
    pos = len(flags)
    while pos < len(after_d):
        if after_d.startswith("S:", pos):
            break
        if after_d[pos] != "(":
            return False

        depth = 0
        end = pos
        while end < len(after_d):
            if after_d[end] == "(":
                depth += 1
            elif after_d[end] == ")":
                depth -= 1
                if depth == 0:
                    break
            end += 1
        if depth != 0 or end >= len(after_d):
            return False

        parts = after_d[pos + 1:end].split(";")
        pos = end + 1
        if len(parts) < 6:
            return False

        if parts[0].upper() != "A":
            return False
        if len(parts) != 6 or not parts[5]:
            return False
        if not parts[5].isascii() or parts[5].upper() not in allowed_sids:
            return False

    return True


def windows_owner_matches(sddl, user_sid):
    if not isinstance(sddl, str) or not isinstance(user_sid, str) or not user_sid:
        return False
    match = re.match(r"O:([^:]+?)(?=[GDS]:|$)", sddl)
    if match is None:
        return False
    owner_sid = match.group(1)
    return owner_sid.isascii() and user_sid.isascii() and owner_sid.upper() == user_sid.upper()


def _windows_token_dir_trusted(tokens_dir):
    try:
        import ctypes
        from ctypes import wintypes

        advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

        kernel32.GetCurrentProcess.argtypes = []
        kernel32.GetCurrentProcess.restype = wintypes.HANDLE
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle.restype = wintypes.BOOL
        kernel32.LocalFree.argtypes = [ctypes.c_void_p]
        kernel32.LocalFree.restype = ctypes.c_void_p

        advapi32.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
        advapi32.OpenProcessToken.restype = wintypes.BOOL
        advapi32.GetTokenInformation.argtypes = [
            wintypes.HANDLE, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD),
        ]
        advapi32.GetTokenInformation.restype = wintypes.BOOL
        advapi32.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
        advapi32.ConvertSidToStringSidW.restype = wintypes.BOOL
        advapi32.GetNamedSecurityInfoW.argtypes = [
            wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
            ctypes.POINTER(ctypes.c_void_p),
        ]
        advapi32.GetNamedSecurityInfoW.restype = wintypes.DWORD
        advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW.argtypes = [
            ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(wintypes.ULONG),
        ]
        advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW.restype = wintypes.BOOL

        class _SidAndAttributes(ctypes.Structure):
            _fields_ = [("Sid", ctypes.c_void_p), ("Attributes", wintypes.DWORD)]

        class _TokenUser(ctypes.Structure):
            _fields_ = [("User", _SidAndAttributes)]

        token_handle = wintypes.HANDLE()
        if not advapi32.OpenProcessToken(kernel32.GetCurrentProcess(), 0x0008, ctypes.byref(token_handle)):
            return False
        try:
            size = wintypes.DWORD()
            advapi32.GetTokenInformation(token_handle, 1, None, 0, ctypes.byref(size))
            if not size.value:
                return False
            buf = (ctypes.c_ubyte * size.value)()
            if not advapi32.GetTokenInformation(token_handle, 1, buf, size.value, ctypes.byref(size)):
                return False
            token_user = ctypes.cast(buf, ctypes.POINTER(_TokenUser)).contents
            sid_ptr = ctypes.c_void_p()
            if not advapi32.ConvertSidToStringSidW(token_user.User.Sid, ctypes.byref(sid_ptr)):
                return False
            try:
                user_sid = ctypes.wstring_at(sid_ptr.value)
            finally:
                kernel32.LocalFree(sid_ptr)
        finally:
            kernel32.CloseHandle(token_handle)

        sd_ptr = ctypes.c_void_p()
        sec_info = 0x00000001 | 0x00000004
        if advapi32.GetNamedSecurityInfoW(
            str(tokens_dir), 1, sec_info, None, None, None, None, ctypes.byref(sd_ptr),
        ) != 0:
            return False
        try:
            sddl_ptr = ctypes.c_void_p()
            if not advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW(
                sd_ptr, 1, sec_info, ctypes.byref(sddl_ptr), None,
            ):
                return False
            try:
                sddl = ctypes.wstring_at(sddl_ptr.value)
            finally:
                kernel32.LocalFree(sddl_ptr)
        finally:
            kernel32.LocalFree(sd_ptr)

        return windows_owner_matches(sddl, user_sid) and evaluate_windows_dacl_sddl(sddl, user_sid)
    except Exception:
        return False


def worker_tokens_path():
    state_dir = os.environ.get("ODD_FLOW_STATE_DIR")
    if state_dir and not Path(state_dir).is_absolute():
        raise ValueError("ODD_FLOW_STATE_DIR must be an absolute path")
    return Path(state_dir or Path.home() / ".odd-flow") / "worker-tokens"


def check_worker_tokens_dir(tokens_dir):
    """Raise when another account could read or write the token records."""
    directory = tokens_dir.lstat()
    if os.name == "nt":
        reparse_point = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0x0400)
        if (not stat.S_ISDIR(directory.st_mode)
                or (getattr(directory, "st_file_attributes", 0) & reparse_point)
                or not _windows_token_dir_trusted(tokens_dir)):
            raise ValueError(f"{tokens_dir} must be a real directory owned by the current user, with access "
                             "only for that user, SYSTEM and Administrators")
    else:
        getuid = getattr(os, "getuid", None)
        if (getuid is None or not stat.S_ISDIR(directory.st_mode) or directory.st_uid != getuid()
                or stat.S_IMODE(directory.st_mode) != 0o700):
            raise ValueError(f"{tokens_dir} must be a real directory owned by the current user, with mode 0700")


def issue_worker_token(role):
    tokens_dir = worker_tokens_path()
    # On Windows, recent Python versions turn mode 0o700 into a DACL with an OWNER RIGHTS entry, which the
    # directory check refuses; the default mode inherits the parent's DACL instead.
    tokens_dir.mkdir(mode=0o777 if os.name == "nt" else 0o700, parents=True, exist_ok=True)
    check_worker_tokens_dir(tokens_dir)
    token = secrets.token_hex(16)
    record = tokens_dir / hashlib.sha256(token.encode("ascii")).hexdigest()
    with os.fdopen(os.open(record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="ascii") as stream:
        json.dump({"role": role, "issuedAt": time.time_ns() // 1_000_000}, stream, separators=(",", ":"))
    return token


def consume_worker_token(line):
    match = WORKER_MARKER.fullmatch(line)
    if match is None:
        return False
    role, token = match.groups()
    try:
        tokens_dir = worker_tokens_path()
        check_worker_tokens_dir(tokens_dir)
        key = hashlib.sha256(token.encode("ascii")).hexdigest()
        record = tokens_dir / key
        if not stat.S_ISREG(record.lstat().st_mode):
            return False
        data = json.loads(record.read_text(encoding="utf-8"))
        if not isinstance(data, dict) or data.get("role") != role.lower():
            return False
        issued_at = data.get("issuedAt")
        now = time.time_ns() // 1_000_000
        if type(issued_at) not in (int, float) or not now - 900_000 <= issued_at <= now + 60_000:
            return False
        # Remove the record on first use so a later prompt cannot reuse it.
        # This does not guard against simultaneous use by multiple sessions.
        os.unlink(record)
    except (OSError, ValueError, RuntimeError):
        return False
    return True


def dispatched_main(lines):
    """True when the first non-empty line after the first task header is the main-session line."""
    for index, line in enumerate(lines):
        if line.strip() == "=== TASK ===":
            return next((rest.strip() for rest in lines[index + 1:] if rest.strip()), "") == MAIN_LINE
    return False


def mark_first_prompt(session_id, prompt):
    marker = session_marker(session_id)
    if marker is None:
        return
    prompt = prompt.lstrip() if isinstance(prompt, str) else ""
    lines = prompt.rstrip().splitlines()
    try:
        marker.parent.mkdir(parents=True, exist_ok=True)
        # Exclusive creation keeps any later prompt from changing the recorded role.
        with marker.open("x", encoding="ascii") as stream:
            # Claude Code and T3 Code can wrap a brief in their own text, so the marker may be on any line.
            # any() stops at the first valid token, so one prompt never consumes two.
            token_valid = any(consume_worker_token(line.strip()) for line in lines)
            first_role = bool(lines) and bool(WORKER_ROLE.fullmatch(lines[0].rstrip()))
            orca_worker = prompt.startswith(ORCA_WORKER_PREFIXES) and not dispatched_main(lines)
            worker = bool(lines) and (token_valid or orca_worker or first_role)
            stream.write("worker" if worker else "parent")
    except (OSError, ValueError):
        pass


def is_worker_session(session_id):
    marker = session_marker(session_id)
    try:
        return marker is not None and marker.read_bytes() == b"worker"
    except (OSError, ValueError):
        return False


def mode_state(session_id):
    session_keys = (
        "CLAUDE_CODE_SESSION_ID",
        "CODEX_THREAD_ID",
        "CODEX_SESSION_ID",
        "ANTIGRAVITY_CONVERSATION_ID",
    )
    saved = {key: os.environ.get(key) for key in session_keys}
    try:
        if ANTIGRAVITY:
            # Each runtime drops inherited foreign ids: the hook knows its runtime, so profile.py needs no process lookup.
            for foreign in ("CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "CODEX_SESSION_ID"):
                os.environ.pop(foreign, None)
            if isinstance(session_id, str) and session_id:
                os.environ["ANTIGRAVITY_CONVERSATION_ID"] = session_id
        elif CODEX:
            for foreign in ("CLAUDE_CODE_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID"):
                os.environ.pop(foreign, None)
            if isinstance(session_id, str) and session_id:
                os.environ["CODEX_THREAD_ID"] = session_id
        else:
            for foreign in ("CODEX_THREAD_ID", "CODEX_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID"):
                os.environ.pop(foreign, None)
            if isinstance(session_id, str) and session_id and not os.environ.get("CLAUDE_CODE_SESSION_ID"):
                os.environ["CLAUDE_CODE_SESSION_ID"] = session_id
        sys.dont_write_bytecode = True
        data = runpy.run_path(PROFILE_SCRIPT)["mode_state"]()
        return data if isinstance(data, dict) else {}
    except (Exception, SystemExit):
        return {}
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def emit_context(context):
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": context}}))


def mode_change_notice(session_id, state):
    mode = state.get("mode")
    if mode not in ("organic", "full-delegation"):
        return ""
    marker = session_marker(session_id, "session-modes")
    if marker is None:
        return ""
    try:
        try:
            previous = marker.read_text(encoding="ascii")
        except FileNotFoundError:
            previous = None
        if previous != mode:
            # Only announce a transition that we can remember on the next prompt.
            record_session_mode(marker, mode)
            if previous in ("organic", "full-delegation"):
                return (
                    f"odd-flow mode changed to {mode} ({state.get('source')}); the session-start "
                    f"{previous} rules no longer apply. Rules: skills/odd-flow/{state.get('rules')}."
                )
    except (OSError, ValueError):
        pass
    return ""


def prompt_context(session_id):
    state = mode_state(session_id)
    full = state.get("mode") == "full-delegation"
    if is_worker_session(session_id):
        return (
            "You are a dispatched worker. Follow your spec's role rules, not the coordinator rules from session start."
        ) if full else ""
    return mode_change_notice(session_id, state)


def antigravity_main():
    """Mark the session and inject prompt context only on the first invocation of a turn."""
    steps = []
    try:
        payload = json.loads(sys.stdin.buffer.read().decode("utf-8"))
        if isinstance(payload, dict):
            conversation = payload.get("conversationId")
            mark_first_prompt(conversation, payload.get("lastUserInput"))
            number = payload.get("invocationNum", 0)
            if number is None:
                number = 0
            context = prompt_context(conversation) if number == 0 else ""
            if context:
                steps = [{"systemMessage": {"systemMessage": context}}]
    except Exception:  # never block an invocation on a hook failure
        steps = []
    print(json.dumps({"injectSteps": steps}))
    return 0


def opted_out():
    try:
        return runpy.run_path(str(Path(__file__).with_name("optout.py")))["is_disabled"]()
    except OSError:
        return False


def main():
    if opted_out():
        return 0
    if ANTIGRAVITY:
        return antigravity_main()
    try:
        payload = json.loads(sys.stdin.buffer.read().decode("utf-8") or "{}")
    except (ValueError, OSError):
        payload = {}
    session_id = payload.get("session_id") if isinstance(payload, dict) else None
    if isinstance(payload, dict):
        mark_first_prompt(session_id, payload.get("prompt"))
    context = prompt_context(session_id)
    if context or CODEX:
        emit_context(context)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # never block a prompt on a hook failure
        if CODEX:
            emit_context("")
        sys.exit(0)
