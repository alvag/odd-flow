#!/usr/bin/env python3
"""UserPromptSubmit hook: give a marked worker its role line on every prompt and a parent a mode-change notice.

The SessionStart core block is fixed for the whole session. A parent gets a one-time notice
when its mode changes and no other context. Always exits 0: a failure here never blocks a prompt.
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
PROMPT_HISTORY_LIMIT = 5
PROMPT_HISTORY_MAX_CHARS = 600
PROMPT_RAW_MAX_CHARS = 4096
PROMPT_MIN_CHARS = 10
PROMPT_HISTORY_MAX_AGE_SECONDS = 30 * 86400
_DIR_FD_SUPPORTED = (
    os.name != "nt"
    and hasattr(os, "O_DIRECTORY")
    and hasattr(os, "O_NOFOLLOW")
    and os.open in os.supports_dir_fd
    and (os.replace in os.supports_dir_fd or os.rename in os.supports_dir_fd)
    and os.unlink in os.supports_dir_fd
)
_POSSESSIVE = sys.version_info >= (3, 11)
_URL_SCHEME = r"[A-Za-z][A-Za-z0-9+.-]*+" if _POSSESSIVE else r"[A-Za-z][A-Za-z0-9+.-]*"
_URL_SCHEME_RE = re.compile(rf"(?<![A-Za-z0-9+.-]){_URL_SCHEME}://")
_DQ_VAL = r'(?:[^"\\\r\n]++|\\[^\r\n]?+)++' if _POSSESSIVE else r'(?:[^"\\\r\n]|\\[^\r\n]?)+'
_SQ_VAL = r"(?:[^'\\\r\n]++|\\[^\r\n]?+)++" if _POSSESSIVE else r"(?:[^'\\\r\n]|\\[^\r\n]?)+"
_BQ_VAL = r"(?:[^`\\\r\n]++|\\[^\r\n]?+)++" if _POSSESSIVE else r"(?:[^`\\\r\n]|\\[^\r\n]?)+"
_RAW_VAL = r"[^\s,;\"'`\r\n]++" if _POSSESSIVE else r"[^\s,;\"'`\r\n]+"
_CLI_DQ_OPT = r'"(?:[^"\\\r\n]++|\\[^\r\n]?+)*+(?:"|(?=\r|\n|$))' if _POSSESSIVE else r'"(?:[^"\\\r\n]|\\[^\r\n]?)*(?:"|(?=\r|\n|$))'
_CLI_SQ_OPT = r"'(?:[^'\\\r\n]++|\\[^\r\n]?+)*+(?:'|(?=\r|\n|$))" if _POSSESSIVE else r"'(?:[^'\\\r\n]|\\[^\r\n]?)*(?:'|(?=\r|\n|$))"
_CLI_BQ_OPT = r"`(?:[^`\\\r\n]++|\\[^\r\n]?+)*+(?:`|(?=\r|\n|$))" if _POSSESSIVE else r"`(?:[^`\\\r\n]|\\[^\r\n]?)*(?:`|(?=\r|\n|$))"
_CLI_RAW_VAL = rf"{_RAW_VAL}(?:{_CLI_DQ_OPT}|{_CLI_SQ_OPT}|{_CLI_BQ_OPT}|{_RAW_VAL})*"
_RAW_LINE_VAL = r"[^\s\r\n][^\r\n]*+" if _POSSESSIVE else r"[^\s\r\n][^\r\n]*"
SINGLE_WORD_CONFIRMATIONS = frozenset({"continue", "proceed", "yes", "ok", "go", "si", "sí", "dale"})
HARNESS_WRAPPER_RE = re.compile(
    r"^<(?:task-notification|system-reminder|command-name|command-message|"
    r"local-command-stdout|local-command-caveat|bash-input|bash-stdout)(?:>|\s)",
    re.IGNORECASE,
)
COMPACTION_SUMMARY_PREFIX = "This session is being continued from a previous conversation"
ORCA_MAIL_MARKER = "──── From:"
SLASH_COMMAND_RE = re.compile(r"^/[^\s/]+(?:\s|$)")
PEM_PRIVATE_KEY_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?"
    r"-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"
)
_PEM_B64 = r"[A-Za-z0-9+/=]++" if _POSSESSIVE else r"[A-Za-z0-9+/=]+"
_PEM_WS = r"[ \t]*+" if _POSSESSIVE else r"[ \t]*"
_PEM_EOL = r"(?:\r\n|\n|\r)"
_PEM_NL_WS = rf"(?:{_PEM_WS}{_PEM_EOL})"
_PEM_HDR_VAL = r"[^\r\n]*+" if _POSSESSIVE else r"[^\r\n]*"
_PEM_HDR_LINES = (
    rf"(?:{_PEM_WS}{_PEM_EOL}[A-Za-z][A-Za-z0-9-]*:{_PEM_HDR_VAL})" + ("++" if _POSSESSIVE else "+")
)
_PEM_B64_LINE = rf"{_PEM_WS}{_PEM_EOL}{_PEM_WS}{_PEM_B64}{_PEM_WS}(?=\r|\n|$)"
_PEM_B64_LINES = rf"(?:{_PEM_B64_LINE})" + ("*+" if _POSSESSIVE else "*")
PEM_UNTERMINATED_RE = re.compile(
    rf"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"
    rf"(?:{_PEM_HDR_LINES}(?:{_PEM_NL_WS}+{_PEM_WS}{_PEM_B64}{_PEM_WS}(?=\r|\n|$))?)?"
    rf"{_PEM_B64_LINES}"
)
AUTH_HEADER_RE = re.compile(
    r"(?i)\b(Authorization[ \t]*:[ \t]*(?:Bearer|Basic|Token|Digest|Bot|OAuth)[ \t]+)"
    r"(?!<redacted[:…])([^\s\"'`]+)"
)
def _value_pattern(raw_pattern):
    return (
        rf"(?:(?P<dq>\")(?P<dq_val>{_DQ_VAL})(?P<dq_end>\"|(?=\r|\n|$))|"
        rf"(?P<sq>')(?P<sq_val>{_SQ_VAL})(?P<sq_end>'|(?=\r|\n|$))|"
        rf"(?P<bq>`)(?P<bq_val>{_BQ_VAL})(?P<bq_end>`|(?=\r|\n|$))|"
        rf"(?!<redacted[:…])(?P<raw>{raw_pattern}))"
    )


CLI_FLAG_SECRET_RE = re.compile(
    r"(?i)(?<![A-Za-z0-9_-])"
    r"(?P<prefix>--(?P<kw>password|passwd|token|api-key|secret)(?:=|[ \t]+))"
    + _value_pattern(_CLI_RAW_VAL)
)
KNOWN_TOKEN_PATTERNS = (
    (re.compile(r"(?<![A-Za-z0-9_-])(?:gh[pousr]_[A-Za-z0-9_]{6,}|github_pat_[A-Za-z0-9_]{6,})"), "GitHub token"),
    (re.compile(r"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{8,}"), "Anthropic key"),
    (re.compile(r"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{12,}"), "API key"),
    (re.compile(r"(?<![A-Za-z0-9_-])xox[A-Za-z]-[A-Za-z0-9-]{8,}"), "Slack token"),
    (re.compile(r"(?<![A-Za-z0-9_])(?:AKIA|ASIA)[A-Z0-9]{12,}"), "AWS key"),
    (re.compile(r"(?<![A-Za-z0-9_-])AIza[A-Za-z0-9_-]{12,}"), "Google API key"),
    (re.compile(r"(?<![A-Za-z0-9_-])glpat-[A-Za-z0-9_-]{8,}"), "GitLab token"),
    (re.compile(r"(?<![A-Za-z0-9_-])[sr]k_live_[A-Za-z0-9_]{8,}"), "Stripe key"),
    (re.compile(r"(?<![A-Za-z0-9_-])npm_[A-Za-z0-9]{8,}"), "npm token"),
    (re.compile(r"(?<![A-Za-z0-9_.-])eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}(?![A-Za-z0-9_.-])"), "JWT"),
)
_KV_PW_KW = r"password|passwd|pwd|passphrase"
_KV_OTHER_KW = (
    r"secret|token|api[_-]?key|apikey|access[_-]?key|private[_-]?key|"
    r"client[_-]?secret|credential|authorization"
)


_KV_IDENT = r"[A-Za-z0-9_.-]++" if _POSSESSIVE else r"[A-Za-z0-9_.-]+"
_KV_HEAD_RE = re.compile(
    rf"(?i)(?<![A-Za-z0-9_.-])(?P<prefix>[\"']?(?P<key>{_KV_IDENT})[\"']?[ \t]*[:=][ \t]*)"
)
_KV_PW_KEY_RE = re.compile(rf"(?i)(?:{_KV_PW_KW})")
_KV_OTHER_KEY_RE = re.compile(rf"(?i)(?:{_KV_OTHER_KW}|^auth$)")
_KV_PW_VAL_RE = re.compile(_value_pattern(_RAW_LINE_VAL))
_KV_OTHER_VAL_RE = re.compile(_value_pattern(_RAW_VAL))
GENERIC_TOKEN_RE = re.compile(r"[^\s\"'`<>()\[\]{},;:=…]{32,}")
HEX_RE = re.compile(r"[0-9a-fA-F]+")
_ALREADY_REDACTED_RE = re.compile(r"<redacted(?:: [^>\r\n]+(?:>|…)|…)")
_PURE_DIGITS_RE = re.compile(r"[0-9]+")
_AUTH_SCHEME_RE = re.compile(r"(?i)(?:Bearer|Basic|Token|Digest|Bot|OAuth)")
_COUNT_LIMIT_SUFFIXES = ("_count", "_limit", "_size", "_len", "_length", "_ttl")
_CAMEL_COUNT_LIMIT_RE = re.compile(r"(?<=[a-z])(?:Count|Limit|Size|Len|Length|Ttl)$")


def session_marker(session_id, bucket="prompt-sessions"):
    data = os.environ.get(DATA_VAR)
    if not data or not isinstance(session_id, str) or not session_id:
        return None
    key = hashlib.sha256(session_id.encode("utf-8", errors="surrogatepass")).hexdigest()
    return Path(data) / bucket / key


def open_prompt_sessions_dir(*, create=False):
    """Open prompt-sessions/ with O_RDONLY | O_DIRECTORY | O_NOFOLLOW; create 0o700 if missing."""
    data = os.environ.get(DATA_VAR)
    if not data:
        return None
    bucket = Path(data) / "prompt-sessions"
    if create:
        bucket.mkdir(mode=0o700, parents=True, exist_ok=True)
    return os.open(bucket, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)


def _open_prompt_session_read(path):
    """Open an existing regular file in prompt-sessions/ without following symlinks."""
    if _DIR_FD_SUPPORTED:
        dir_fd = open_prompt_sessions_dir(create=False)
        if dir_fd is None:
            return None
        try:
            fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
        finally:
            os.close(dir_fd)
    else:
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(path, flags)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            os.close(fd)
            return None
    except BaseException:
        os.close(fd)
        raise
    return fd, info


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
        if _DIR_FD_SUPPORTED:
            dir_fd = open_prompt_sessions_dir(create=True)
            if dir_fd is None:
                return
            try:
                # Exclusive creation keeps any later prompt from changing the recorded role.
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                fd = os.open(marker.name, flags, 0o600, dir_fd=dir_fd)
            finally:
                os.close(dir_fd)
            try:
                if hasattr(os, "fchmod"):
                    os.fchmod(fd, 0o600)
                stream = os.fdopen(fd, "w", encoding="ascii")
            except BaseException:
                os.close(fd)
                raise
        else:
            marker.parent.mkdir(parents=True, exist_ok=True)
            # Exclusive creation keeps any later prompt from changing the recorded role.
            stream = marker.open("x", encoding="ascii")
        with stream:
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
    if marker is None:
        return False
    try:
        if not _DIR_FD_SUPPORTED:
            return marker.read_bytes() == b"worker"
        opened = _open_prompt_session_read(marker)
        if opened is None:
            return False
        fd, _info = opened
        try:
            stream = os.fdopen(fd, "rb")
        except BaseException:
            os.close(fd)
            raise
        with stream:
            return stream.read(7) == b"worker"
    except (OSError, ValueError):
        return False


def prompt_history_path(session_id):
    data = os.environ.get(DATA_VAR)
    if not data or not isinstance(session_id, str) or not session_id:
        return None
    # Non-UTF-8 0xff prefix prevents any valid UTF-8 session_id from colliding with a worker marker key.
    key = hashlib.sha256(b"\xff" + session_id.encode("utf-8", errors="surrogatepass")).hexdigest()
    return Path(data) / "prompt-sessions" / key


def _keyword_label(keyword):
    lowered = keyword.lower().replace("-", "_")
    if lowered in ("password", "passwd", "pwd", "passphrase"):
        return "password"
    if lowered == "token":
        return "token"
    if lowered in ("api_key", "apikey", "access_key"):
        return "API key"
    if lowered == "private_key":
        return "private key"
    if lowered in ("secret", "client_secret"):
        return "secret"
    return "credential"


def _extract_value_and_quotes(match):
    if match.group("dq") is not None:
        return match.group("dq_val"), '"', match.group("dq_end")
    if match.group("sq") is not None:
        return match.group("sq_val"), "'", match.group("sq_end")
    if match.group("bq") is not None:
        return match.group("bq_val"), "`", match.group("bq_end")
    return match.group("raw"), "", ""


def _is_auth_credential(value):
    if _PURE_DIGITS_RE.fullmatch(value):
        return False
    if any("0" <= ch <= "9" for ch in value) or any(ch in "_./+=~-" for ch in value):
        return True
    if any("A" <= ch <= "Z" for ch in value[1:]) and any("a" <= ch <= "z" for ch in value):
        return True
    return len(value) >= 20


def _redact_cli_flag(match):
    prefix = match.group("prefix")
    label = _keyword_label(match.group("kw"))
    value, open_quote, close_quote = _extract_value_and_quotes(match)
    if _ALREADY_REDACTED_RE.fullmatch(value):
        return match.group(0)
    return f"{prefix}{open_quote}<redacted: {label}>{close_quote}"


def _is_count_or_limit_key(key, keyword):
    lowered = key.lower().replace("-", "_").replace(".", "_")
    if lowered.endswith(_COUNT_LIMIT_SUFFIXES) or _CAMEL_COUNT_LIMIT_RE.search(key):
        return True
    return lowered.endswith(keyword.lower().replace("-", "_") + "s")


def _format_kv_redaction(prefix, key, keyword, match, text):
    label = _keyword_label(keyword)
    value, open_quote, close_quote = _extract_value_and_quotes(match)
    if _ALREADY_REDACTED_RE.fullmatch(value):
        return None
    if (
        open_quote == ""
        and label != "password"
        and _PURE_DIGITS_RE.fullmatch(value)
        and _is_count_or_limit_key(key, keyword)
    ):
        return None
    if open_quote == "" and key.lower() == "authorization" and prefix.rstrip(" \t").endswith(":"):
        if _AUTH_SCHEME_RE.fullmatch(value) and text[match.end():].lstrip(" \t").startswith("<redacted"):
            return None
        if not _is_auth_credential(value):
            return None
    return f"{prefix}{open_quote}<redacted: {label}>{close_quote}"


def _redact_kv(text, kw_re, val_re):
    parts = []
    pos = 0
    for head in _KV_HEAD_RE.finditer(text):
        if head.start() < pos:
            continue
        key = head.group("key")
        kw_match = kw_re.search(key)
        if kw_match is None:
            continue
        val_match = val_re.match(text, head.end())
        if val_match is None:
            continue
        replacement = _format_kv_redaction(head.group("prefix"), key, kw_match.group(0), val_match, text)
        if replacement is None:
            continue
        parts.append(text[pos:head.start()])
        parts.append(replacement)
        pos = val_match.end()
    if not parts:
        return text
    parts.append(text[pos:])
    return "".join(parts)


def _redact_worker_marker(match):
    prefix = match.group(0)[: match.start(2) - match.start(0)]
    return f"{prefix}<redacted: worker token>"


def _find_url_body_end(text, start, limit):
    idx = start
    while idx < limit:
        ch = text[idx]
        if ch.isspace() or ch in "\"<>`":
            break
        idx += 1
    return idx


def _first_url_delim(text, start=0):
    return min(
        (pos for pos in (text.find("/", start), text.find("?", start), text.find("#", start)) if pos != -1),
        default=-1,
    )


def _redact_single_url_body(body):
    if not body or body.startswith("[") or "@" not in body or ":" not in body:
        return body
    colon = body.find(":")
    user = body[:colon]
    if any(ch in user for ch in "/?#[]"):
        return body
    after_colon = body[colon + 1:]
    if after_colon.startswith("<redacted:") or after_colon.startswith("<redacted…"):
        return body
    first_delim = _first_url_delim(after_colon)
    at_before_delim = after_colon.rfind("@", 0, first_delim) if first_delim != -1 else after_colon.rfind("@")
    if at_before_delim != -1:
        at_idx = at_before_delim
    elif first_delim != -1:
        before_delim = after_colon[:first_delim]
        # Non-empty user with digits before /, ?, or # is ambiguous with host:port/path.
        if user and (not before_delim or _PURE_DIGITS_RE.fullmatch(before_delim)):
            return body
        at_idx = after_colon.find("@", first_delim + 1)
        if at_idx == -1:
            return body
        next_delim = _first_url_delim(after_colon, at_idx + 1)
        at_idx = after_colon.rfind("@", at_idx, next_delim) if next_delim != -1 else after_colon.rfind("@", at_idx)
    else:
        return body
    if at_idx == 0:
        return body
    after_at = after_colon[at_idx + 1:]
    if not after_at or after_at[0] in "/?#@":
        return body
    return f"{user}:<redacted: password>{after_colon[at_idx:]}"


def _redact_url_userinfo(text):
    matches = list(_URL_SCHEME_RE.finditer(text))
    if not matches:
        return text
    parts = []
    pos = 0
    for idx, match in enumerate(matches):
        body_start = match.end()
        if body_start < pos:
            continue
        limit = matches[idx + 1].start() if idx + 1 < len(matches) else len(text)
        body_end = _find_url_body_end(text, body_start, limit)
        parts.append(text[pos:body_start])
        parts.append(_redact_single_url_body(text[body_start:body_end]))
        pos = body_end
    parts.append(text[pos:])
    return "".join(parts)


def _redact_generic_token(match):
    token = match.group(0)
    stripped = token.rstrip(".,;:!?…")
    suffix = token[len(stripped):]
    if len(stripped) < 32 or "/" in stripped or "\\" in stripped or HEX_RE.fullmatch(stripped):
        return match.group(0)
    if (
        any("A" <= ch <= "Z" for ch in stripped)
        and any("a" <= ch <= "z" for ch in stripped)
        and any("0" <= ch <= "9" for ch in stripped)
    ):
        return f"<redacted: secret>{suffix}"
    return match.group(0)


def redact_secrets(text):
    if "PRIVATE KEY" in text:
        text = PEM_PRIVATE_KEY_RE.sub("<redacted: private key>", text)
        text = PEM_UNTERMINATED_RE.sub("<redacted: private key>", text)
    if "odd-flow-worker:" in text.lower():
        text = WORKER_MARKER.sub(_redact_worker_marker, text)
    if "://" in text and "@" in text:
        text = _redact_url_userinfo(text)
    if "authorization" in text.lower():
        text = AUTH_HEADER_RE.sub(r"\1<redacted: token>", text)
    if "--" in text:
        text = CLI_FLAG_SECRET_RE.sub(_redact_cli_flag, text)
    if ":" in text or "=" in text:
        text = _redact_kv(text, _KV_PW_KEY_RE, _KV_PW_VAL_RE)
    for pattern, label in KNOWN_TOKEN_PATTERNS:
        text = pattern.sub(f"<redacted: {label}>", text)
    if ":" in text or "=" in text:
        text = _redact_kv(text, _KV_OTHER_KEY_RE, _KV_OTHER_VAL_RE)
    text = GENERIC_TOKEN_RE.sub(_redact_generic_token, text)
    return text


def should_skip_prompt(stripped):
    if not stripped:
        return True
    collapsed = " ".join(stripped.split())
    if len(collapsed) < PROMPT_MIN_CHARS or collapsed.lower() in SINGLE_WORD_CONFIRMATIONS:
        return True
    if SLASH_COMMAND_RE.match(stripped):
        return True
    if HARNESS_WRAPPER_RE.match(stripped) or stripped.startswith(COMPACTION_SUMMARY_PREFIX):
        return True
    if stripped.startswith(ORCA_WORKER_PREFIXES):
        return True
    if any(line.lstrip().startswith(ORCA_MAIL_MARKER) for line in stripped.splitlines()):
        return True
    return False


def _sanitize_history_entry(text):
    if not isinstance(text, str):
        return None
    stripped = text.strip()
    if not stripped:
        return None
    if len(stripped) > PROMPT_RAW_MAX_CHARS:
        chunk = stripped[:PROMPT_RAW_MAX_CHARS]
        last_nl = max(chunk.rfind("\n"), chunk.rfind("\r"))
        if last_nl >= PROMPT_HISTORY_MAX_CHARS:
            redacted = redact_secrets(chunk[:last_nl]).strip()
        else:
            redacted = redact_secrets(chunk)
            redacted = redacted[:-512].strip() if len(redacted) > 512 else ""
    else:
        redacted = redact_secrets(stripped)
    if not redacted:
        return None
    if len(redacted) > PROMPT_HISTORY_MAX_CHARS:
        redacted = redacted[:PROMPT_HISTORY_MAX_CHARS - 1] + "…"
    return redacted


def filter_and_redact_prompt(prompt):
    if not isinstance(prompt, str):
        return None
    stripped = prompt.strip()
    if should_skip_prompt(stripped):
        return None
    return _sanitize_history_entry(stripped)


def read_prompt_history(session_id):
    path = prompt_history_path(session_id)
    if path is None:
        return []
    try:
        opened = _open_prompt_session_read(path)
        if opened is None:
            return []
        fd, info = opened
        try:
            if time.time() - info.st_mtime > PROMPT_HISTORY_MAX_AGE_SECONDS:
                os.close(fd)
                return []
            stream = os.fdopen(fd, "r", encoding="utf-8")
        except BaseException:
            os.close(fd)
            raise
        with stream:
            loaded = json.load(stream)
    except (OSError, ValueError, RecursionError):
        return []
    if not isinstance(loaded, list):
        return []
    sanitized = []
    for item in loaded:
        entry = _sanitize_history_entry(item)
        if entry is not None:
            sanitized.append(entry)
    return sanitized[-PROMPT_HISTORY_LIMIT:]


def write_prompt_history(session_id, entries):
    path = prompt_history_path(session_id)
    if path is None:
        return
    sanitized = []
    for item in entries:
        entry = _sanitize_history_entry(item)
        if entry is not None:
            sanitized.append(entry)
    payload = sanitized[-PROMPT_HISTORY_LIMIT:]
    dir_fd = None
    try:
        tmp_name = secrets.token_hex(32)
        if _DIR_FD_SUPPORTED:
            dir_fd = open_prompt_sessions_dir(create=True)
            if dir_fd is None:
                return
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            fd = os.open(tmp_name, flags, 0o600, dir_fd=dir_fd)
            tmp_target = tmp_name
            dst_target = path.name
            replace_kwargs = {"src_dir_fd": dir_fd, "dst_dir_fd": dir_fd}
            unlink_kwargs = {"dir_fd": dir_fd}
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
            tmp_target = path.parent / tmp_name
            dst_target = path
            fd = os.open(tmp_target, flags, 0o600)
            replace_kwargs = {}
            unlink_kwargs = {}
        try:
            try:
                if os.name != "nt" and hasattr(os, "fchmod"):
                    os.fchmod(fd, 0o600)
                stream = os.fdopen(fd, "w", encoding="utf-8")
            except BaseException:
                os.close(fd)
                raise
            with stream:
                json.dump(payload, stream, ensure_ascii=False)
            os.replace(tmp_target, dst_target, **replace_kwargs)
        except BaseException:
            try:
                os.unlink(tmp_target, **unlink_kwargs)
            except OSError:
                pass
            raise
    except (OSError, ValueError, TypeError):
        pass
    finally:
        if dir_fd is not None:
            os.close(dir_fd)


def record_prompt_history(session_id, prompt):
    if ANTIGRAVITY or is_worker_session(session_id) or prompt_history_path(session_id) is None:
        return
    cleaned = filter_and_redact_prompt(prompt)
    if cleaned is None:
        return
    entries = read_prompt_history(session_id)
    entries.append(cleaned)
    write_prompt_history(session_id, entries[-PROMPT_HISTORY_LIMIT:])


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
    if is_worker_session(session_id):
        return "You are a dispatched worker. Follow your spec's role rules, not the coordinator rules from session start."
    return mode_change_notice(session_id, mode_state(session_id))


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
        prompt = payload.get("prompt")
        mark_first_prompt(session_id, prompt)
        record_prompt_history(session_id, prompt)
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
