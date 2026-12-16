#!/usr/bin/env bash
# Check placement against fake Orca layouts without touching any real terminal.
set -u
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)" || exit 1
P="$ROOT/skills/odd-flow/scripts/pane.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
windows=; [[ "$(python3 -I -c 'import sys; print(sys.platform)')" == win32 ]] && windows=1
time_scale=1
[[ -n "$windows" ]] && time_scale=5
hang_seconds=$((5 * time_scale))
elapsed_bound=$((4 * time_scale))
pass=0; fail=0
expect() { # name, expected exit, actual exit, expected output, [expected argv]
  local argv
  argv=$(calls)
  if [[ -n "$windows" ]]; then
    out=${out//$'\r'/}; argv=${argv//$'\r'/}
  fi
  if [[ "$2" == "$3" && "$out" == *"$4"* && "$argv" == *"${5:-}"* ]]; then
    pass=$((pass+1)); echo "PASS $1"
  else
    fail=$((fail+1)); echo "FAIL $1"; echo "  want exit $2 and: $4 ${5:-}"
    echo "  got  exit $3: $out$argv"
  fi
}

printf '%s\n' \
  '#!/bin/sh' \
  'printf "%s\n" "$@" >>"$ORCA_LOG"' \
  'if [ "$2" = list ]; then printf "%s\n" "${ORCA_HANG:+hung }list entered" >>"$ORCA_LOG.lists"; fi' \
  'if [ "$2" = "${ORCA_HANG:-}" ]; then' \
  '  if [ "$2" = list ]; then exec sleep '"$hang_seconds"'; fi' \
  '  sleep '"$hang_seconds" \
  'fi' \
  'case "$1 $2" in' \
  '  "terminal list")' \
  '    if [ "${3:-}" = --worktree ] && [ "${5:-}" != --include-visual-layouts ]; then' \
  '      case "${ORCA_FAIL_BASELINE:-}" in' \
  '        1) echo "{\"ok\":false,\"error\":{\"message\":\"baseline list refused\"}}"; exit 1 ;;' \
  '        truncated) echo "{\"ok\":true,\"result\":{\"terminals\":[{\"handle\":\"term_parent\"}],\"truncated\":true}}"; exit 0 ;;' \
  '        non-list) echo "{\"ok\":true,\"result\":{\"terminals\":{}}}"; exit 0 ;;' \
  '        nohandle) echo "{\"ok\":true,\"result\":{\"terminals\":[{\"handle\":\"term_parent\"},{}]}}"; exit 0 ;;' \
  '        timeout) exec sleep '"$hang_seconds"' ;;' \
  '      esac' \
  '    fi' \
  '    cat "$ORCA_LAYOUT" ;;' \
  '  "terminal create")' \
  '    case "${ORCA_FAIL_CREATE:-}" in' \
  '      1) echo "{\"ok\":false,\"error\":{\"message\":\"create refused\"}}"; exit 1 ;;' \
  '      garbage) echo "not json"; exit 0 ;;' \
  '      nohandle) echo "{\"ok\":true,\"result\":{\"terminal\":{}}}"; exit 0 ;;' \
  '    esac' \
  '    echo "{\"ok\":true,\"result\":{\"terminal\":{\"handle\":\"term_tab\"}}}" ;;' \
  '  "terminal split")' \
  '    case "${ORCA_FAIL_SPLIT:-}" in' \
  '      garbage) echo "not json"; exit 0 ;;' \
  '      nohandle) echo "{\"ok\":true,\"result\":{}}"; exit 0 ;;' \
  '      timeout-bad-id)' \
  '        echo "{\"ok\":false,\"error\":{\"message\":\"Split timed out with an invalid leaf ID\",\"data\":{\"splitId\":\"not-a-uuid\",\"splitMayStillComplete\":true}}}"; exit 1 ;;' \
  '      timeout-missing-id)' \
  '        echo "{\"ok\":false,\"error\":{\"message\":\"Split timed out without a leaf ID\",\"data\":{\"splitMayStillComplete\":true}}}"; exit 1 ;;' \
  '      timeout|timeout-repeat|timeout-other-leaf|timeout-refused|timeout-nohandle|timeout-hang)' \
  '        leaf=11111111-2222-4333-8444-555555555555' \
  '        if [ "${9:-}" = --retry-split ] && [ "$ORCA_FAIL_SPLIT" = timeout-other-leaf ]; then' \
  '          leaf=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' \
  '        fi' \
  '        if [ "${9:-}" != --retry-split ] || [ "${10:-}" != "$leaf" ] || [ "$ORCA_FAIL_SPLIT" = timeout-repeat ]; then' \
  '          printf "{\"id\":\"request\",\"ok\":false,\"error\":{\"code\":\"runtime_error\",\"message\":\"Timed out waiting for split pane handle: pane %s in tab tab-example may still open and run its command.\",\"data\":{\"splitId\":\"%s\",\"tabId\":\"tab-example\",\"splitMayStillComplete\":true,\"nextSteps\":[\"Do not split again. With an orca CLI that has --retry-split, re-run the same command with --retry-split %s to wait for this pane and get its handle.\",\"Before splitting again, check \`orca terminal list --json\` for a pane with this leafId: its command may already be running.\"]}},\"_meta\":{\"runtimeId\":\"runtime-example\"}}\n" "$leaf" "$leaf" "$leaf"' \
  '          exit 1' \
  '        fi' \
  '        if [ "$ORCA_FAIL_SPLIT" = timeout-nohandle ]; then echo "{\"ok\":true,\"result\":{}}"; exit 0; fi' \
  '        if [ "$ORCA_FAIL_SPLIT" = timeout-hang ]; then exec sleep '"$hang_seconds"'; fi' \
  '        if [ "$ORCA_FAIL_SPLIT" = timeout-refused ]; then' \
  '          echo "{\"ok\":false,\"error\":{\"message\":\"split retry refused\"}}"; exit 1' \
  '        fi ;;' \
  '    esac' \
  '    if [ "${ORCA_FAIL_SPLIT:-}" = 1 ]; then' \
  '      echo "{\"ok\":false,\"error\":{\"message\":\"split refused\"}}"; exit 1' \
  '    fi' \
  '    echo "{\"ok\":true,\"result\":{\"split\":{\"handle\":\"term_new\"}}}" ;;' \
  '  "terminal set-pane-title")' \
  '    if [ "${ORCA_FAIL_TITLE:-}" = 1 ]; then printf "title refused: \377\n" >&2; exit 1; fi' \
  '    echo "{\"ok\":true}" ;;' \
  '  *) exit 99 ;;' \
  'esac' >"$T/orca"
chmod +x "$T/orca"
orca_cli="$T/orca"
if [[ -n "$windows" ]]; then
  # Windows cannot execute the shell script itself.
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/orca")" >"$T/orca.cmd"
  orca_cli="$T/orca.cmd"
fi
printf '%s\n' '{"default":"test","profiles":{"test":{"verify":{"agent":"claude"},"write":{"agent":"antigravity"},"explore":{"agent":"antigravity","model":"gemini-4","effort":"low"},"review":{"agent":"pi"}}}}' >"$T/profiles.json"

# Test-only seam: fake the TTY probe and clock and optionally trace the
# subprocess timeout while running the real CLI and pane lock against fake Orca.
printf '%s\n' \
  'import errno, json, os, struct, sys, time' \
  'if sys.platform == "win32":' \
  '    import msvcrt' \
  'else:' \
  '    import fcntl' \
  'from pathlib import Path' \
  'from types import SimpleNamespace' \
  'from unittest.mock import Mock, patch' \
  'sys.dont_write_bytecode = True' \
  'script, widths, orca_timeout, record_age, *args = sys.argv[1:]' \
  'sys.path.insert(0, str(Path(script).parent))' \
  'import pane' \
  'if orca_timeout:' \
  '    pane.ORCA_TIMEOUT_SECS = int(orca_timeout)' \
  '    pane.ORCA_SPLIT_TIMEOUT_SECS = int(orca_timeout)' \
  'if os.environ.get("ORCA_TRACE_TIMEOUT"):' \
  '    run = pane.subprocess.run' \
  '    def trace_timeout(argv, **kwargs):' \
  '        if argv[2:5] == ["list", "--worktree", "current"]:' \
  '            print("Baseline list lock held:", lock_held(), file=sys.stderr)' \
  '        if "--retry-split" in argv:' \
  '            print("Split retry lock held:", lock_held(), file=sys.stderr)' \
  '        print("Orca subprocess timeout: {}s".format(kwargs.get("timeout")), file=sys.stderr)' \
  '        return run(argv, **kwargs)' \
  '    pane.subprocess.run = trace_timeout' \
  'samples = iter(widths.split())' \
  'now = 0' \
  'def sleep(seconds):' \
  '    global now' \
  '    now += seconds' \
  'def lock_held():' \
  '    lock = Path(os.environ["TMPDIR"]) / "odd-flow-pane-term_parent.lock"' \
  '    if lock.exists():' \
  '        with lock.open() as fd:' \
  '            try:' \
  '                if sys.platform == "win32":' \
  '                    msvcrt.locking(fd.fileno(), msvcrt.LK_NBLCK, 1)' \
  '                    msvcrt.locking(fd.fileno(), msvcrt.LK_UNLCK, 1)' \
  '                else:' \
  '                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)' \
  '            except (BlockingIOError, PermissionError):' \
  '                return True' \
  '    return False' \
  'if args == ["probe-lock"]:' \
  '    print("lock held:", lock_held())' \
  '    sys.exit(0)' \
  'def sample(*args, **kwargs):' \
  '    with open(os.environ["ORCA_LOG"] + ".samples", "a") as log:' \
  '        print(round(now * 1000), lock_held(), file=log)' \
  '    width = next(samples)' \
  '    return None if width == "unknown" else int(width)' \
  'if os.environ.get("ORCA_HANG") == "list":' \
  '    terminal = pane.terminal' \
  '    def trace_hung_list(*args):' \
  '        events = os.environ["ORCA_LOG"] + ".lists"' \
  '        with open(events, "a") as log:' \
  '            print("lock held:", lock_held(), file=log)' \
  '        try:' \
  '            return terminal(*args)' \
  '        finally:' \
  '            with open(events, "a") as log:' \
  '                print("hung list finished", file=log)' \
  '    pane.terminal = trace_hung_list' \
  'wall_time = time.time' \
  'if record_age:' \
  '    wall_time = lambda: 1_700_000_000' \
  '    mtime = wall_time() - float(record_age)' \
  '    os.utime(Path(os.environ["TMPDIR"]) / "odd-flow-pane-term_parent.cols", (mtime, mtime))' \
  'consoles = os.environ.get("WIN_CONSOLES")' \
  'win_scenario = consoles in {"slow", "expired", "gone", "newer", "unreadable"}' \
  'def attached_consoles(pids, **kwargs):' \
  '    with open(os.environ["ORCA_LOG"] + ".samples", "a") as log:' \
  '        print("walk from parent:", pids[:1] == [os.getppid()], file=log)' \
  '    return [None if spec == "none" else [spec.startswith("window:"), int(spec.split(":")[1])]' \
  '            for spec, _ in zip(consoles.split(), pids)]' \
  'real_parent_cols = pane.parent_cols' \
  'def forced_windows(*args, **kwargs):' \
  '    platform, sys.platform = sys.platform, "win32"' \
  '    try:' \
  '        return real_parent_cols(*args, **kwargs)' \
  '    finally:' \
  '        sys.platform = platform' \
  'if win_scenario:' \
  '    times = {os.getpid(): (2, 10), 201: (2, 5), 202: (1, 30), 203: (1, 20)}' \
  '    if consoles == "newer":' \
  '        times[202] = (2, 6)' \
  '    elif consoles == "unreadable":' \
  '        times[202] = None' \
  '    def process_row(snapshot, entry):' \
  '        row = next(parents, None)' \
  '        if row is None:' \
  '            return False' \
  '        entry._obj.th32ProcessID, entry._obj.th32ParentProcessID = row' \
  '        return True' \
  '    def process_times(pid, created, *other):' \
  '        if times[pid] is None:' \
  '            return False' \
  '        created._obj.dwHighDateTime, created._obj.dwLowDateTime = times[pid]' \
  '        return True' \
  '    def snapshot(*args):' \
  '        global parents' \
  '        parents = iter([(os.getpid(), 201), (201, 202), (202, 203), (203, 0)])' \
  '        with open(os.environ["ORCA_LOG"] + ".samples", "a") as log:' \
  '            print("walk", file=log)' \
  '        return 1' \
  '    kernel32 = Mock()' \
  '    kernel32.CreateToolhelp32Snapshot.side_effect = snapshot' \
  '    kernel32.Process32FirstW.side_effect = kernel32.Process32NextW.side_effect = process_row' \
  '    kernel32.OpenProcess.side_effect = lambda access, inherit, pid: pid' \
  '    kernel32.GetProcessTimes.side_effect = process_times' \
  '    pane.ctypes.WinDLL = lambda *args, **kwargs: kernel32' \
  '    run_probe = pane.subprocess.run' \
  '    def console_probe(argv, **kwargs):' \
  '        global now' \
  '        if argv[1:5] != ["-I", "-S", "-c", pane.CONSOLE_PROBE]:' \
  '            return run_probe(argv, **kwargs)' \
  '        timeout = kwargs["timeout"]' \
  '        pids = list(map(int, argv[5:]))' \
  '        start = now' \
  '        if consoles == "slow" and start > 0:' \
  '            duration = 1.95 if start < 1 else 1' \
  '            now += min(duration, timeout)' \
  '        else:' \
  '            duration = 0' \
  '        with open(os.environ["ORCA_LOG"] + ".samples", "a") as log:' \
  '            print(pids, round(start * 1000), round(timeout * 1000), round(now * 1000), file=log)' \
  '        if duration > timeout:' \
  '            raise pane.subprocess.TimeoutExpired(argv, timeout)' \
  '        result = []' \
  '        for pid in pids:' \
  '            if pid == 202 and not (consoles == "gone" and start > 0):' \
  '                result.append([True, 181 if consoles in {"newer", "unreadable"} else 81 if start else 80])' \
  '            elif pid == 203:' \
  '                result.append([True, 181])' \
  '            else:' \
  '                result.append(None)' \
  '        return SimpleNamespace(stdout=json.dumps(result))' \
  '    pane.subprocess.run = console_probe' \
  'elif consoles is not None:' \
  '    # Under env -i the Windows parent chain stops at env.exe, so keep only the real first step.' \
  '    nearest = pane.ancestor_pids()[:1] if sys.platform == "win32" else [os.getppid()]' \
  '    pane.ancestor_pids = lambda: [*nearest, *range(2, 10)]' \
  'if consoles == "hang":' \
  '    # The real probe call answers a window console only after its limit; POSIX lacks the Windows flag.' \
  '    pane.CONSOLE_PROBE = "import json, time; time.sleep('"$hang_seconds"'); print(json.dumps([[True, 181]]))"' \
  '    pane.CONSOLE_PROBE_TIMEOUT_SECS = '"$time_scale" \
  '    if not hasattr(pane.subprocess, "CREATE_NO_WINDOW"):' \
  '        pane.subprocess.CREATE_NO_WINDOW = 0' \
  'elif consoles is not None and not win_scenario:' \
  '    pane.attached_consoles = attached_consoles' \
  'ttys = os.environ.get("POSIX_TTYS")' \
  'if ttys is not None:' \
  '    chain = [entry.partition(":") for entry in ttys.split()]' \
  '    devices = {f"/dev/{tty}": int(cols) for tty, _, cols in chain if cols}' \
  '    run_ps = pane.subprocess.run' \
  '    def ps(argv, **kwargs):' \
  '        pid = int(argv[-1])' \
  '        tty = chain[pid - 2][0]' \
  '        if tty == "hang":' \
  '            return run_ps(argv, **kwargs)' \
  '        if tty == "invisible":' \
  '            raise pane.subprocess.CalledProcessError(1, argv)' \
  '        if tty == "denied":' \
  '            raise PermissionError(errno.EPERM, os.strerror(errno.EPERM))' \
  '        parent = pid + 1 if pid - 2 < len(chain) - 1 else 1' \
  '        return SimpleNamespace(stdout=f"{parent} {tty}\n")' \
  '    def open_device(path, flags):' \
  '        if path not in devices:' \
  '            raise FileNotFoundError(path)' \
  '        return devices[path]' \
  '    def posix_cols():' \
  '        fake_os = SimpleNamespace(getppid=lambda: 2, open=open_device, close=lambda fd: None,' \
  '                                  O_RDONLY=os.O_RDONLY, O_NOCTTY=os.O_NOCTTY,' \
  '                                  get_terminal_size=lambda *args: os.terminal_size((80, 24)))' \
  '        with patch.object(pane, "os", fake_os), \' \
  '             patch.object(pane.subprocess, "run", ps), \' \
  '             patch.object(fcntl, "ioctl", lambda fd, *args: struct.pack("HHHH", 0, fd, 0, 0)):' \
  '            return real_parent_cols()' \
  '    pane.PS_TIMEOUT_SECS = '"$time_scale" \
  '    pane.parent_cols = posix_cols' \
  'else:' \
  '    pane.parent_cols = sample if consoles is None else forced_windows' \
  'pane.time = SimpleNamespace(monotonic_ns=lambda: round(now * 1_000_000_000), sleep=sleep, time=wall_time)' \
  'sys.argv = [script, *args]' \
  'sys.exit(pane.main())' >"$T/sample.py"

leaf() { printf '{"type":"terminal","handle":"%s","title":"%s"}' "$1" "${2:-}"; }
split() { printf '{"type":"pane-split","direction":"%s","first":%s,"second":%s}' "$1" "$2" "$3"; }
layout() {
  local handles
  handles=$(printf '%s\n' "$1" "${2:-}" | grep -o '"handle":"[^"]*"' | sed 's/.*/{&}/' | paste -sd ',' -)
  printf '{"ok":true,"result":{"terminals":[%s],"visualLayouts":[{"root":{"type":"group","tabs":[]}},{"root":{"type":"split","first":{"type":"group","tabs":[]},"second":{"type":"group","tabs":[{"title":"Parent","panes":%s}%s]}}}]}}\n' "$handles" "$1" "${2:+,$2}" >"$T/layout"
}
open_pane() {
  local command=(python3 -I "$P") format=(--json)
  if [[ -n "${widths+x}${orca_timeout+x}${trace_timeout+x}${win_consoles+x}${posix_ttys+x}" ]]; then
    command=(python3 -I "$T/sample.py" "$P" "${widths-}" "${orca_timeout-}" "${record_age-}")
  fi
  if [[ -n "${text_output+x}" ]]; then
    format=()
  fi
  : >"$T/argv"
  : >"$T/argv.samples"
  env -i HOME="$T" PATH="$PATH" TMPDIR="$T" ODD_FLOW_HOME="$T" ORCA_CLI_COMMAND="$orca_cli" \
    ORCA_LOG="$T/argv" ORCA_LAYOUT="$T/layout" ORCA_TERMINAL_HANDLE="${parent-term_parent}" \
    ${min_cols+ODD_FLOW_SPLIT_MIN_COLS="$min_cols"} ORCA_FAIL_SPLIT="${fail_split-0}" \
    ${settle_ms+ODD_FLOW_SPLIT_SETTLE_MS="$settle_ms"} ORCA_FAIL_CREATE="${fail_create-0}" \
    ORCA_FAIL_TITLE="${fail_title-0}" ORCA_HANG="${hang-}" ORCA_TRACE_TIMEOUT="${trace_timeout-}" ORCA_FAIL_BASELINE="${fail_baseline-}" \
    ${win_consoles+WIN_CONSOLES="$win_consoles"} ${posix_ttys+POSIX_TTYS="$posix_ttys"} \
    ${structured_session+ORCA_STRUCTURED_SESSION="$structured_session"} ${agent_session+ORCA_AGENT_SESSION_ID="$agent_session"} \
    "${command[@]}" open --title 'T1 verify: example' ${format[@]+"${format[@]}"} "$@" 2>&1
}
calls() {
  printf '\nargv:\n'
  cat "$T/argv"
  printf '\nend argv'
  if [[ -s "$T/argv.samples" ]]; then
    printf '\nsamples:\n'
    cat "$T/argv.samples"
  fi
}

p=$(leaf term_parent); r1=$(leaf term_r1); r2=$(leaf term_r2); r3=$(leaf term_r3)
list_call=$'\nargv:\nterminal\nlist\n--include-visual-layouts\n--json'
baseline_call=$'\nterminal\nlist\n--worktree\ncurrent\n--limit\n1000\n--json'
settings="$ROOT/skills/odd-flow/scripts/claude-worker-settings.json"
# Windows: pwd -P keeps the case the path was typed with; pane.py resolves the case on disk.
disk_case_path() { python3 -I -c 'import sys; from pathlib import Path; sys.stdout.buffer.write(str(Path(sys.argv[1]).resolve()).encode())' "$(cygpath -w "$1")"; }
[[ -z "$windows" ]] || settings=$(disk_case_path "$settings")
claude_command="claude --settings '${settings//\'/\'\\\'\'}'"
tab_call=$'\nterminal\ncreate\n--worktree\ncurrent\n--title\nT1 verify: example\n--command\n'"$claude_command"$'\n--json'
right_call=$'\nterminal\nsplit\n--terminal\nterm_parent\n--direction\nvertical\n--command\n'"$claude_command"$'\n--json'
title_call=$'\nterminal\nset-pane-title\n--terminal\nterm_new\n--title\nT1 verify: example\n--json'
width_record="$T/odd-flow-pane-term_parent.cols"

layout "$(leaf term_parent "$(printf '\342\217\260')")"
out=$(open_pane --role verify --cols 160); ec=$?
expect "UTF-8 terminal layout opens a pane" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' "$list_call$right_call$title_call"

if [[ -n "$windows" ]]; then
  swapped_root=$(python3 -I -c 'import sys; sys.stdout.write(sys.argv[1].swapcase())' "$(cygpath -m "$ROOT")")
  swapped_settings=$(disk_case_path "$swapped_root/skills/odd-flow/scripts/claude-worker-settings.json")
  layout "$p"
  out=$(P="$swapped_root/skills/odd-flow/scripts/pane.py" open_pane --role verify --cols 160); ec=$?
  expect "a case-swapped checkout path yields the settings path in its on-disk case" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new"' "$list_call${right_call//"$settings"/"$swapped_settings"}$title_call"
fi

layout "$p"
out=$(fail_title=1 open_pane --role verify --cols 160); ec=$?
[[ "$out" == *'"placement": "split-right", "handle": "term_new"'* ]] || ec=1
expect "invalid UTF-8 in Orca stderr is replaced without losing placement" 0 "$ec" \
  '"title_error": "Orca terminal set-pane-title: title refused: \ufffd"' "$list_call$right_call$title_call"

expect_late() { # name, expected result, [earlier handles...]
  local timeout_error="$out" out ec
  out=$(ORCA_LOG="$T/argv" ORCA_LAYOUT="$T/layout" "$T/orca" terminal list --worktree current --include-visual-layouts --json |
    python3 -I -c '
import json, re, sys

error = sys.argv[1]
split = re.search(r"Split target: (\S+); direction: (\w+);", error)
result = json.load(sys.stdin)["result"]

def first_handle(node):
    while node["type"] == "pane-split":
        node = node["first"]
    return node.get("handle")

def split_candidates(node):
    if node["type"] in ("split", "pane-split"):
        first, second = node["first"], node["second"]
        if node["type"] == "pane-split" and (first_handle(first), node["direction"]) == split.groups():
            yield first_handle(second)
        yield from split_candidates(first)
        yield from split_candidates(second)
    for tab in node.get("tabs", []):
        yield from split_candidates(tab["panes"])

if split:
    matches = {handle for layout in result["visualLayouts"] for handle in split_candidates(layout["root"])}
else:
    _, marker, baseline = error.rpartition(" Pre-create handles: ")
    if not marker or result.get("truncated"):
        sys.exit("No reliable terminal baseline or later list")
    before, _ = json.JSONDecoder().raw_decode(baseline)
    matches = {row["handle"] for row in result["terminals"]} - set(before)
matches.difference_update(sys.argv[2:])

if not matches:
    print("No match")
elif len(matches) > 1:
    print("Multiple matches: " + ", ".join(sorted(matches)))
else:
    print(next(iter(matches)))
' "$timeout_error" "${@:3}"); ec=$?
  [[ "$out" == "$2" ]] || ec=1
  expect "$1" 0 "$ec" "$2"
}

layout "$p"
rm -f "$width_record"
out=$(widths='118' settle_ms=0 open_pane --role verify); ec=$?
expect "narrow width without a recorded split creates a titled tab" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True'
expect "created tab reports the resolved verify role and null defaults" 0 "$ec" \
  '"role": "verify", "agent": "claude", "model": null, "effort": null'

narrow_cols=82; at_150=$'\n150 True'; at_200=$'\n200 True'
if [[ -n "$windows" ]]; then
  narrow_cols=81; at_150=; at_200=
fi
rm -f "$width_record"
out=$(widths='80 81 82' settle_ms=200 open_pane --role verify); ec=$?
expect "width stays narrow: tab at the bound using the last width" 0 "$ec" \
  "\"cols\": $narrow_cols, \"min_cols\": 160, \"reason\": \"parent terminal is $narrow_cols columns wide (minimum 160)\"" \
  "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True\n100 True'"$at_200"

rm -f "$width_record"
out=$(widths='80 80 80' settle_ms=150 open_pane --role verify); ec=$?
expect "partial last step stays within the bound" 0 "$ec" \
  '"cols": 80' "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True\n100 True'"$at_150"

out=$(widths='219 110' settle_ms=0 open_pane --role verify); ec=$?
expect "consecutive launches: measure again and split right at 219 columns" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' \
  "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\n0 True\n0 True'
[[ "$(tr -d '\r' <"$width_record")" == $'219\n110' ]] || ec=1
expect "a right split records the widths before and after it" 0 "$ec" '"placement": "split-right"'

out=$(widths='100' settle_ms=0 open_pane --role verify); ec=$?
expect "a narrow width other than the post-split width opens a tab" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

out=$(widths='219 unknown' settle_ms=0 open_pane --role verify); ec=$?
[[ "$out" == *'"placement": "split-right"'* ]] || ec=1
out=$(widths='110' settle_ms=0 open_pane --role verify) || ec=1
expect "an unknown post-split width leaves no usable record" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

printf '219\n' >"$width_record"
out=$(widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "a record without the post-split width is ignored" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

# Orca reports the parent alone again when the split closes, before the TTY grows.
printf '219\n110\n' >"$width_record"
out=$(record_age=90 widths='110 110 110 110' settle_ms=200 open_pane --role verify); ec=$?
expect "parent alone after a split closes: use the fresh recorded width after settling" 0 "$ec" \
  '"cols": 110, "min_cols": 160, "reason": "parent terminal measured 110 columns; recorded width is 219 columns; using the recorded width (90s old) because the parent TTY can lag after a split closes"' \
  "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\n0 True\n100 True'"$at_200"

printf '219\n110\n' >"$width_record"
out=$(widths='110 52' settle_ms=0 open_pane --role verify); ec=$?
[[ "$(tr -d '\r' <"$width_record")" == $'219\n52' ]] || ec=1
expect "a split on the recorded width records the new post-split width" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' \
  "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\n0 True\n0 True'

printf '219\n110\n' >"$width_record"
out=$(widths='110 unknown' settle_ms=0 open_pane --role verify); ec=$?
expect "a split on the recorded width with an unknown post-split width still splits right" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' \
  "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\n0 True\n0 True'
out=$(widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "an unknown post-split width after a split on the record leaves no usable record" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

printf '219\n110\n' >"$width_record"
touch -t 200001010000 "$width_record" || exit 1
out=$(widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "an expired wide record is ignored" 0 "$ec" '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

out=$(record_age=-1 widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "a future-dated wide record is ignored" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

out=$(record_age=600 widths='110 110' settle_ms=0 open_pane --role verify); ec=$?
expect "a record exactly 10 minutes old is reused" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' "$list_call$right_call$title_call"

out=$(record_age=600.001 widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "a record just over 10 minutes old is ignored" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"

layout "$(split horizontal "$p" "$r1")"
printf '219\n110\n' >"$width_record"
out=$(widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "parent shares its tab: ignore the recorded wide width" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True'
layout "$p"

out=$(fail_create=1 open_pane --role verify --cols 118); ec=$?
expect "tab create refusal is visible" 1 "$ec" 'Orca terminal create: create refused' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_create=garbage open_pane --role verify --cols 118); ec=$?
expect "non-JSON tab create reply warns that a terminal may have opened" 1 "$ec" \
  'A terminal may have opened. Check terminal list and close it. Worktree: current; title: "T1 verify: example". Pre-create handles: ["term_parent"].' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_create=nohandle open_pane --role verify --cols 118); ec=$?
expect "tab create reply without a handle warns that a terminal may have opened" 1 "$ec" \
  'missing terminal handle. A terminal may have opened. Check terminal list and close it. Worktree: current; title: "T1 verify: example". Pre-create handles: ["term_parent"].' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(trace_timeout=1 open_pane --role verify --cols 118); ec=$?
expect "create baseline uses the shipped timeout under the pane lock" 0 "$ec" \
  $'Orca subprocess timeout: 30s\nBaseline list lock held: True\nOrca subprocess timeout: 30s\nOrca subprocess timeout: 30s\n' "$list_call$baseline_call$tab_call"
expect "create baseline requests up to 1000 terminals" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' $'\nterminal\nlist\n--worktree\ncurrent\n--limit\n1000\n--json'

out=$(
  [[ -f "$T/odd-flow-pane-term_parent.lock" ]] &&
    env TMPDIR="$T" python3 -I "$T/sample.py" "$P" "" "" "" probe-lock 2>&1
); ec=$?
expect "pane lock is not held after tab placement" 0 "$ec" 'lock held: False'

out=$(fail_baseline=1 open_pane --role verify --cols 118); ec=$?
expect "baseline list failure does not block a successful create" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_baseline=1 fail_create=nohandle open_pane --role verify --cols 118); ec=$?
expect "uncertain create reports why the baseline is unavailable" 1 "$ec" \
  'Pre-create handles unavailable: Orca terminal list: baseline list refused.'

out=$(fail_baseline=truncated fail_create=nohandle open_pane --role verify --cols 118); ec=$?
expect "truncated create baseline is rejected without blocking create" 1 "$ec" \
  'Pre-create handles unavailable: terminal list is incomplete.' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_baseline=non-list fail_create=nohandle open_pane --role verify --cols 118); ec=$?
expect "non-list terminals are rejected without blocking create" 1 "$ec" \
  'Pre-create handles unavailable: terminal list is incomplete.' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_baseline=nohandle fail_create=nohandle open_pane --role verify --cols 118); ec=$?
expect "baseline row without a handle is rejected without blocking create" 1 "$ec" \
  'Pre-create handles unavailable: terminal list contains a row without a handle.' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(fail_baseline=timeout fail_create=nohandle trace_timeout=1 orca_timeout=$time_scale open_pane --role verify --cols 118); ec=$?
expect "create baseline timeout is reported without blocking create" 1 "$ec" \
  'Pre-create handles unavailable: Orca terminal list: timed out (limit: '"$time_scale"'s).' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(hang=list orca_timeout=$time_scale open_pane --role verify --cols 160); ec=$?
expect "list timeout stops placement" 1 "$ec" \
  'odd-flow: Orca terminal list: timed out (limit: '"$time_scale"'s)' "$list_call"$'\n\nend argv'

pre_existing_tab='{"title":"T1 verify: example","panes":'"$r2"'}'
layout "$p" "$pre_existing_tab"
started=$SECONDS
out=$(hang=create orca_timeout=$time_scale open_pane --role verify --cols 118); ec=$?
if (( SECONDS - started >= elapsed_bound )); then
  out="Exceeded the $elapsed_bound-second bound: $out"
  ec=99
fi
expect "create timeout does not wait for a child holding the output pipe" 1 "$ec" \
  'Orca terminal create: timed out (limit: '"$time_scale"'s). A terminal may have opened. Check terminal list and close it.' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv'
expect "create timeout reports all pre-create handles" 1 "$ec" \
  'Worktree: current; title: "T1 verify: example". Pre-create handles: ["term_parent", "term_r2"].'
layout "$p" "$pre_existing_tab"
expect_late "create recovery reports no match before the late tab opens" 'No match'
late_tab='{"title":"Claude Code","panes":'"$(leaf term_late_tab 'Claude Code')"'}'
layout "$p" "$pre_existing_tab,$late_tab"
expect_late "create recovery ignores a matching old title and finds the late handle" term_late_tab
layout "$p" "$pre_existing_tab,$late_tab,"'{"title":"Own earlier placement","panes":'"$r3"'}'
expect_late "create recovery excludes an earlier placement outside the baseline" term_late_tab term_r3

layout "$p"
out=$(hang=split orca_timeout=$time_scale open_pane --role verify --cols 160); ec=$?
expect "split-right timeout names the parent and vertical direction" 1 "$ec" \
  'Split target: term_parent; direction: vertical; intended title: "T1 verify: example".' \
  "$list_call$right_call"$'\n\nend argv'
layout "$(split vertical "$p" "$(leaf term_late_right)")"
expect_late "split-right timeout matches the late pane in the right column" term_late_right
layout "$(split vertical "$(split vertical "$p" "$(leaf term_foreign)")" "$(leaf term_late_right)")"
expect_late "split recovery reports multiple matches instead of selecting a foreign sibling" \
  'Multiple matches: term_foreign, term_late_right'
layout "$(split vertical "$(split vertical "$p" "$r3")" "$(leaf term_foreign)")"
expect_late "split recovery excludes an earlier placement to find the foreign sibling" term_foreign term_r3

layout "$(split vertical "$p" "$r1")"
out=$(hang=split orca_timeout=$time_scale open_pane --role verify --cols 160); ec=$?
expect "split timeout warns that a pane may have opened" 1 "$ec" \
  'Orca terminal split: timed out (limit: '"$time_scale"'s). A pane may have opened. Check terminal list and close it.' \
  "$list_call"$'\nterminal\nsplit\n--terminal\nterm_r1\n--direction\nhorizontal\n--command\n'"$claude_command"$'\n--json\n\nend argv'
expect "split-below timeout names the right pane and horizontal direction" 1 "$ec" \
  'Split target: term_r1; direction: horizontal; intended title: "T1 verify: example".'
layout "$(split vertical "$p" "$(split horizontal "$r1" "$(leaf term_late_below)")")"
expect_late "split-below timeout matches the late pane below the target" term_late_below
layout "$p"

orphan_leaf=11111111-2222-4333-8444-555555555555
retry_call="${right_call%$'\n--json'}"$'\n--retry-split\n'"$orphan_leaf"$'\n--json'
out=$(fail_split=timeout trace_timeout=1 open_pane --role verify --cols 160); ec=$?
expect "Orca split timeout retries identical placement under the lock and returns the late handle" 0 "$ec" \
  $'Orca subprocess timeout: 30s\nOrca subprocess timeout: 40s\nSplit retry lock held: True\nOrca subprocess timeout: 40s\nOrca subprocess timeout: 30s\n{"placement": "split-right", "handle": "term_new"' \
  "$list_call$right_call$retry_call$title_call"$'\n\nend argv'

out=$(fail_split=timeout-repeat trace_timeout=1 open_pane --role explore --cols 160); ec=$?
explore_command="agy --model 'gemini-4' --effort 'low'"
fallback_calls="$list_call${right_call/"$claude_command"/$explore_command}${retry_call/"$claude_command"/$explore_command}$baseline_call${tab_call/"$claude_command"/$explore_command}"$'\n\nend argv'
expect "a second pending split timeout creates a tab under the pane lock and reports the orphan" 0 "$ec" \
  $'Baseline list lock held: True\nOrca subprocess timeout: 30s\nOrca subprocess timeout: 30s\n''{"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": 160, "min_cols": 160, "reason": "split timed out after one retry", "title_error": null, "orphan_leaf": "'"$orphan_leaf"'", "role": "explore", "agent": "antigravity", "model": "gemini-4", "effort": "low"}' \
  "$fallback_calls"

out=$(fail_split=timeout-repeat text_output=1 open_pane --role explore --cols 160); ec=$?
expect "text fallback reports both the tab handle and the orphan leaf" 0 "$ec" \
  "pane: tab term_tab: split timed out after one retry; orphan split leaf: $orphan_leaf | " \
  "$fallback_calls"

out=$(fail_split=timeout-repeat fail_create=1 open_pane --role explore --cols 160); ec=$?
expect "refused tab fallback separates the create error from the orphan leaf" 1 "$ec" \
  "Orca terminal create: create refused. Orphan split leaf: $orphan_leaf." \
  "$fallback_calls"

out=$(fail_split=timeout-repeat fail_create=nohandle open_pane --role explore --cols 160); ec=$?
expect "failed tab fallback retains create context and identifies the orphan" 1 "$ec" \
  'missing terminal handle. A terminal may have opened. Check terminal list and close it. Worktree: current; title: "T1 verify: example". Pre-create handles: ["term_parent"]. Orphan split leaf: '"$orphan_leaf." \
  "$fallback_calls"

out=$(fail_split=timeout-other-leaf open_pane --role verify --cols 160); ec=$?
expect "a pending retry for a different leaf remains a split error and creates no tab" 1 "$ec" \
  'Orca terminal split: Timed out waiting for split pane handle: pane aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee in tab tab-example may still open and run its command. A pane may have opened. Check terminal list and close it. Split target: term_parent; direction: vertical; intended title: "T1 verify: example".' \
  "$list_call$right_call$retry_call"$'\n\nend argv'

layout "$(split vertical "$p" "$r1")"
below_call="${right_call/term_parent/term_r1}"
below_call="${below_call/vertical/horizontal}"
below_retry="${retry_call/term_parent/term_r1}"
below_retry="${below_retry/vertical/horizontal}"
out=$(fail_split=timeout-repeat open_pane --role verify --cols 160); ec=$?
expect "a second pending split-below timeout creates a tab and reports the orphan" 0 "$ec" \
  '{"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": 160, "min_cols": 160, "reason": "split timed out after one retry", "title_error": null, "orphan_leaf": "'"$orphan_leaf"'"' \
  "$list_call$below_call$below_retry$baseline_call$tab_call"$'\n\nend argv'
layout "$p"

out=$(fail_split=timeout-bad-id open_pane --role verify --cols 160); ec=$?
expect "pending split with a non-UUID leaf ID does not retry" 1 "$ec" \
  'Split timed out with an invalid leaf ID. A pane may have opened.' "$list_call$right_call"$'\n\nend argv'

out=$(fail_split=timeout-missing-id open_pane --role verify --cols 160); ec=$?
expect "pending split without a leaf ID does not retry" 1 "$ec" \
  'Split timed out without a leaf ID. A pane may have opened.' "$list_call$right_call"$'\n\nend argv'

out=$(fail_split=timeout-refused open_pane --role verify --cols 160); ec=$?
expect "non-pending retry error retains its message and placement context without another retry" 1 "$ec" \
  'Orca terminal split: split retry refused. A pane may have opened. Check terminal list and close it. Split target: term_parent; direction: vertical; intended title: "T1 verify: example".' \
  "$list_call$right_call$retry_call"$'\n\nend argv'
expect "failed retry reports the original split leaf ID and Orca message" 1 "$ec" \
  'Original split reply for leaf 11111111-2222-4333-8444-555555555555: Timed out waiting for split pane handle: pane 11111111-2222-4333-8444-555555555555 in tab tab-example may still open and run its command.'

out=$(fail_split=timeout-nohandle open_pane --role verify --cols 160); ec=$?
expect "retry reply without a handle keeps the original split reply" 1 "$ec" \
  'Orca terminal split: missing split handle. A pane may have opened. Check terminal list and close it. Split target: term_parent; direction: vertical; intended title: "T1 verify: example". Original split reply for leaf 11111111-2222-4333-8444-555555555555: Timed out waiting for split pane handle' \
  "$list_call$right_call$retry_call"$'\n\nend argv'

out=$(fail_split=timeout-hang orca_timeout=$time_scale open_pane --role verify --cols 160); ec=$?
expect "retry client timeout keeps the original split reply" 1 "$ec" \
  'Orca terminal split: timed out (limit: '"$time_scale"'s). A pane may have opened. Check terminal list and close it. Split target: term_parent; direction: vertical; intended title: "T1 verify: example". Original split reply for leaf 11111111-2222-4333-8444-555555555555: Timed out waiting for split pane handle' \
  "$list_call$right_call$retry_call"$'\n\nend argv'

out=$(hang=set-pane-title orca_timeout=$time_scale open_pane --role verify --cols 160); ec=$?
expect "title timeout preserves the opened pane and reports a title error" 0 "$ec" \
  '"title_error": "Orca terminal set-pane-title: timed out (limit: '"$time_scale"'s)"' \
  "$list_call$right_call$title_call"$'\n\nend argv'

out=$(widths='81 165 165' settle_ms=101 open_pane --role verify); ec=$?
expect "width settles under lock: split right using the new width" 0 "$ec" \
  '"cols": 165, "min_cols": 160' "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\n0 True\n100 True'

out=$(widths='unknown' settle_ms=1000 open_pane --role verify); ec=$?
expect "unknown first width: tab without retrying" 0 "$ec" \
  '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True'

out=$(widths='81' settle_ms=1000 open_pane --role review); ec=$?
expect "no split command: one sample and no Orca call" 0 "$ec" \
  '"reason": "no split command for pi"' $'\nargv:\n\nend argv\nsamples:\n0 True'

out=$(widths='200 110' settle_ms=100 open_pane --role write); ec=$?
expect "antigravity without model: split right with agy" 0 "$ec" '"placement": "split-right", "handle": "term_new"' \
  $'\nterminal\nsplit\n--terminal\nterm_parent\n--direction\nvertical\n--command\nagy\n--json'

out=$(widths='200 110' settle_ms=100 open_pane --role explore); ec=$?
expect "antigravity with model and effort: split right with agy flags" 0 "$ec" '"placement": "split-right", "handle": "term_new"' \
  $'\n--command\nagy --model \'gemini-4\' --effort \'low\'\n--json'
expect "right split reports the resolved explore role, model and effort" 0 "$ec" \
  '"role": "explore", "agent": "antigravity", "model": "gemini-4", "effort": "low"'

out=$(text_output=1 open_pane --role explore --cols 200); ec=$?
expect "text preserves placement and appends the resolved role notice" 0 "$ec" \
  'pane: split-right term_new: parent terminal has at least 160 columns | explore -> antigravity / gemini-4 / effort low'

rm -f "$width_record"
out=$(widths='80 unknown' settle_ms=500 open_pane --role verify); ec=$?
expect "width lost mid-wait: tab with unknown width" 0 "$ec" \
  '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\n0 True\n100 True'

for value in -1 invalid; do
  out=$(settle_ms=$value open_pane --role verify --cols 160); ec=$?
  expect "invalid settle bound ($value) fails before Orca calls" 2 "$ec" \
    'odd-flow: ODD_FLOW_SPLIT_SETTLE_MS must be a non-negative integer' $'\nargv:\n\nend argv'
done

out=$(widths='160 80' settle_ms=100 open_pane --role verify); ec=$?
expect "first width is wide: split right without retrying" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' "$list_call$right_call$title_call"

out=$(open_pane --role verify --cols 160); ec=$?
expect "wide parent: split right and set title" 0 "$ec" '"placement": "split-right", "handle": "term_new"' \
  "$list_call$right_call$title_call"$'\n\nend argv'

out=$(widths='' settle_ms=100 open_pane --role verify --cols 159); ec=$?
expect "fixed narrow width: tab without sampling" 0 "$ec" '"placement": "tab", "handle": "term_tab"' "$list_call$baseline_call$tab_call"$'\n\nend argv'

out=$(min_cols=159 open_pane --role verify --cols 159); ec=$?
expect "override makes the narrow parent split" 0 "$ec" '"placement": "split-right"'

layout "$(split vertical "$p" "$r1")"
out=$(widths='80' settle_ms=100 open_pane --role verify); ec=$?
expect "existing column: split below without retrying" 0 "$ec" '"placement": "split-below"' \
  $'\nsplit\n--terminal\nterm_r1\n--direction\nhorizontal\n'
expect "lower split reports the resolved verify role and null defaults" 0 "$ec" \
  '"role": "verify", "agent": "claude", "model": null, "effort": null'

layout "$(split vertical "$p" "$(split horizontal "$r1" "$(split horizontal "$r2" "$r3")")")"
out=$(open_pane --role verify --cols 80); ec=$?
expect "split the tallest leaf, not the last leaf" 0 "$ec" '"target": "term_r1"' $'\nsplit\n--terminal\nterm_r1\n'

layout "$(split vertical "$p" "$(split horizontal "$r1" "$r2")")"
out=$(open_pane --role verify --cols 80); ec=$?
expect "split the later leaf on a tie" 0 "$ec" '"target": "term_r2"' $'\nsplit\n--terminal\nterm_r2\n'

out=$(open_pane --role review --cols 200); ec=$?
expect "unsupported agent: tab without a handle or Orca call" 0 "$ec" '"placement": "tab", "handle": null' $'\nargv:\n\nend argv'
expect "tab without a handle reports the resolved review role and null defaults" 0 "$ec" \
  '"role": "review", "agent": "pi", "model": null, "effort": null'

out=$(fail_split=1 open_pane --role verify --cols 200); ec=$?
expect "ordinary split refusal is visible and does not retry" 1 "$ec" "split refused" \
  "$list_call"$'\nterminal\nsplit\n--terminal\nterm_r2\n--direction\nhorizontal\n--command\n'"$claude_command"$'\n--json\n\nend argv'

out=$(parent="" open_pane --role verify --cols 200); ec=$?
expect "outside Orca: refuse" 2 "$ec" "workers fall back to subagents or inline"

out=$(parent="" structured_session=1 agent_session=chat_abc open_pane --role verify --cols 200); ec=$?
expect "chat session: exit 0 with handle null and no Orca calls" 0 "$ec" \
  '"placement": "chat", "handle": null, "parent": null, "target": null, "reason": "chat session; workers start with worker-start without opening a terminal"' \
  $'\nargv:\n\nend argv'

out=$(text_output=1 parent="" structured_session=1 agent_session=chat_abc open_pane --role explore); ec=$?
expect "chat session text: prints chat placement note and role notice without Orca calls" 0 "$ec" \
  'pane: chat -: chat session; workers start with worker-start without opening a terminal | explore -> antigravity / gemini-4 / effort low' \
  $'\nargv:\n\nend argv'

out=$(parent="" structured_session=1 agent_session='chat_a`b' open_pane --role verify --cols 200); ec=$?
expect "chat session with malformed id: refuse without Orca calls" 2 "$ec" \
  "workers fall back to subagents or inline" $'\nargv:\n\nend argv'

for role in verify explore; do
  out=$(parent=structworker_parent structured_session=1 agent_session=chat_abc open_pane --role "$role" --cols 200); ec=$?
  expect "dispatched chat $role: chat placement without Orca calls" 0 "$ec" \
    '"placement": "chat", "handle": null, "parent": null, "target": null, "reason": "chat session; workers start with worker-start without opening a terminal"' \
    $'\nargv:\n\nend argv'
done

out=$(parent=structworker_parent open_pane --role verify --cols 200); ec=$?
expect "chat handle without chat session: refuse without Orca calls" 2 "$ec" \
  "chat handle without an active chat session" $'\nargv:\n\nend argv'

layout "$p"
base_term=$(open_pane --role verify --cols 160); base_ec=$?
base_argv=$(cat "$T/argv")
out=$(structured_session=1 agent_session=chat_abc open_pane --role verify --cols 160); ec=$?
[[ "$ec" == "$base_ec" && "$out" == "$base_term" && "$(cat "$T/argv")" == "$base_argv" ]] || ec=1
expect "terminal with chat vars stays byte-for-byte identical" 0 "$ec" '"placement": "split-right", "handle": "term_new"'

layout "$(split vertical "$p" "$(split horizontal "$(split vertical "$r1" "$r2")" "$(split horizontal "$r3" "$(leaf term_r4)")")")"
out=$(open_pane --role verify --cols 80); ec=$?
expect "vertical split in the column keeps half height" 0 "$ec" '"target": "term_r2"'

for reply in garbage nohandle; do
  out=$(fail_split=$reply open_pane --role verify --cols 200); ec=$?
  expect "uncertain split reply ($reply) warns of a possible open pane and names its placement" 1 "$ec" \
    'A pane may have opened. Check terminal list and close it. Split target: term_r2; direction: horizontal; intended title: "T1 verify: example".'
done

printf '{"ok":true,"result":{"visualLayouts":[{"root":{"type":"group","tabs":null}}]}}\n' >"$T/layout"
out=$(open_pane --role verify --cols 200); ec=$?
expect "malformed layout reports an odd-flow error" 1 "$ec" "odd-flow: malformed Orca terminal layout" "$list_call"$'\n\nend argv'

per_launch_rule='Run `pane.py open` again for every launch; never reuse a placement result or handle.'
out=$(grep -F -- "$per_launch_rule" "$ROOT/skills/odd-flow/references/orca-dispatch.md"); ec=$?
expect "dispatch guide requires fresh placement on every launch" 0 "$ec" "$per_launch_rule"

create_recovery_rule='**Create:** Run `ORCA terminal list --worktree current --limit 1000 --json`.'
out=$(grep -F -- "$create_recovery_rule" "$ROOT/skills/odd-flow/references/orca-recovery.md"); ec=$?
expect "dispatch guide requests 1000 terminals for create recovery" 0 "$ec" "$create_recovery_rule"

role_pointer='`pane.py` reads the role from the spec and resolves agent, model and effort itself; launch with what it returns.'
spec_placement='`python3 <skill-dir>/scripts/pane.py open --spec-file <spec-file> --title "<T# role: short title>" --json`'
out=$(grep -F -e "$role_pointer" -e "$spec_placement" "$ROOT/skills/odd-flow/references/orca-dispatch.md")
ec=1
if [[ "$out" == *"$role_pointer"* && "$out" == *"$spec_placement"* ]]; then
  ec=0
fi
expect "dispatch guide resolves the role from the spec in pane.py" 0 "$ec" "$role_pointer"

layout "$p"
rm -f "$width_record"
out=$(open_pane --role verify --cols 219); ec=$?
[[ ! -e "$width_record" ]] || ec=1
expect "a fixed --cols split records no width" 0 "$ec" '"placement": "split-right", "handle": "term_new"'

printf '150\n110\n' >"$width_record"
out=$(widths='110' settle_ms=0 open_pane --role verify); ec=$?
expect "a recorded width below the minimum is ignored" 0 "$ec" \
  '"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": 110'

layout "$(split vertical "$p" "$r1")"
rm -f "$width_record"
out=$(widths='219' settle_ms=0 open_pane --role verify); ec=$?
[[ ! -e "$width_record" ]] || ec=1
expect "a split below records no width" 0 "$ec" '"placement": "split-below", "handle": "term_new"'

layout "$p"
rm -f "$width_record"
if [[ -z "$windows" ]]; then
  out=$(posix_ttys='ttys006:80 ttys015:211 ttys015:211 ??' settle_ms=0 open_pane --role verify); ec=$?
  expect "Antigravity: outer pane TTY sets the width and splits right" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 211' \
    "$list_call$right_call$title_call"

  rm -f "$width_record"
  out=$(posix_ttys='? ?? ttys010:211 ttys010:211 ?? ttys020:90' settle_ms=0 open_pane --role verify); ec=$?
  expect "Claude Code and Codex: skip leading no-TTY processes and stop at the host gap" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 211' \
    "$list_call$right_call$title_call"

  rm -f "$width_record"
  out=$(posix_ttys='? ?? ttys010:211 ttys010:211 invisible' settle_ms=0 open_pane --role verify); ec=$?
  expect "Claude Code and Codex: an invisible ancestor preserves the pane TTY width" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 211' \
    "$list_call$right_call$title_call"

  rm -f "$width_record"
  out=$(posix_ttys='? ??' settle_ms=0 open_pane --role verify); ec=$?
  expect "POSIX: no ancestor TTY keeps the unknown-width tab" 0 "$ec" \
    '"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
    "$list_call$baseline_call$tab_call"

  out=$(posix_ttys='invisible ttys015:211' settle_ms=0 open_pane --role verify); ec=$?
  expect "POSIX: first ps lookup failure keeps the unknown-width tab" 0 "$ec" \
    '"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
    "$list_call$baseline_call$tab_call"

  out=$(posix_ttys='denied ttys006:80' settle_ms=0 open_pane --role verify); ec=$?
  expect "Antigravity: denied ps ignores the inner 80 columns and opens a tab" 0 "$ec" \
    '"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
    "$list_call$baseline_call$tab_call"

  layout "$(split vertical "$p" "$r1")"
  out=$(posix_ttys='denied ttys006:80' settle_ms=0 open_pane --role verify); ec=$?
  expect "Antigravity: denied ps splits below when the right column exists" 0 "$ec" \
    '"placement": "split-below", "handle": "term_new", "parent": "term_parent", "target": "term_r1", "cols": null, "min_cols": 160, "reason": "right column exists"' \
    "$list_call$below_call$title_call"
  layout "$p"

  printf '%s\n' '#!/bin/sh' "exec sleep $hang_seconds" >"$T/ps"
  chmod +x "$T/ps"

  started=$SECONDS
  out=$(PATH="$T:$PATH" posix_ttys=hang settle_ms=0 open_pane --role verify); ec=$?
  if (( SECONDS - started >= elapsed_bound )); then
    out="Exceeded the $elapsed_bound-second bound: $out"
    ec=99
  fi
  expect "POSIX: first ps lookup times out and keeps the unknown-width tab" 0 "$ec" \
    '"placement": "tab", "handle": "term_tab", "parent": "term_parent", "target": null, "cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
    "$list_call$baseline_call$tab_call"

  started=$SECONDS
  out=$(PATH="$T:$PATH" posix_ttys='ttys010:211 hang' settle_ms=0 open_pane --role verify); ec=$?
  if (( SECONDS - started >= elapsed_bound )); then
    out="Exceeded the $elapsed_bound-second bound: $out"
    ec=99
  fi
  expect "POSIX: ancestor ps lookup times out and preserves the pane TTY width" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 211' \
    "$list_call$right_call$title_call"

  printf '219\n80\n' >"$width_record"
  out=$(posix_ttys='ttys006:80 ttys015 ??' settle_ms=0 open_pane --role verify); ec=$?
  expect "POSIX: unopenable outer TTY falls back to inner TTY and recorded width" 0 "$ec" \
    '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 80, "min_cols": 160, "reason": "parent terminal measured 80 columns; recorded width is 219 columns;' \
    "$list_call$right_call$title_call"
fi

rm -f "$width_record"
out=$(win_consoles='none hidden:120 window:181 window:90' open_pane --role verify); ec=$?
expect "Windows: the nearest ancestor console with a window sets the width and splits right" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new", "parent": "term_parent", "target": "term_parent", "cols": 181' \
  "$list_call$right_call$title_call"$'\n\nend argv\nsamples:\nwalk from parent: True'

rm -f "$width_record"
out=$(win_consoles='hidden:200 none hidden:120' open_pane --role verify); ec=$?
expect "Windows: no ancestor console with a window keeps the unknown-width tab" 0 "$ec" \
  '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\nwalk from parent: True'

rm -f "$width_record"
out=$(win_consoles=hang open_pane --role verify); ec=$?
expect "Windows: a console probe past its timeout keeps the unknown-width tab" 0 "$ec" \
  '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
  "$list_call$baseline_call$tab_call"$'\n\nend argv'

if [[ -n "$windows" ]]; then
  rm -f "$width_record"
  out=$(win_consoles=slow settle_ms=2350 open_pane --role verify); ec=$?
  expect "Windows: settle reuses only the windowed PID and stops at the deadline with the last width" 0 "$ec" \
    '"cols": 81, "min_cols": 160, "reason": "parent terminal is 81 columns wide (minimum 160)"' \
    "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\nwalk\n[201, 202, 203] 0 2000 0\n[202] 100 2000 2050\n[202] 2150 200 2350'

  out=$(win_consoles=expired settle_ms=100 open_pane --role verify); ec=$?
  [[ "$(tr -d '\r' <"$T/argv.samples")" == $'walk\n[201, 202, 203] 0 2000 0' ]] || ec=1
  expect "Windows: no sample starts when the sleep exhausts the deadline" 0 "$ec" '"cols": 80'

  out=$(win_consoles=gone settle_ms=200 open_pane --role verify); ec=$?
  expect "Windows: a vanished cached console uses the unknown-width tab" 0 "$ec" \
    '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
    "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\nwalk\n[201, 202, 203] 0 2000 0\n[202] 100 100 100'

  for parent_time in "a newer" "an unreadable"; do
    out=$(win_consoles="${parent_time#* }" settle_ms=0 open_pane --role verify); ec=$?
    expect "Windows: a parent with $parent_time creation time stops the ancestor walk" 0 "$ec" \
      '"cols": null, "min_cols": 160, "reason": "parent terminal width is unknown"' \
      "$list_call$baseline_call$tab_call"$'\n\nend argv\nsamples:\nwalk\n[201] 0 2000 0'
  done
fi

# Two launches for the same parent: the second waits on the pane lock and runs once the first times out.
layout "$p"
: >"$T/argv"; : >"$T/argv.samples"
: >"$T/argv.lists"
env -i HOME="$T" PATH="$PATH" TMPDIR="$T" ODD_FLOW_HOME="$T" ORCA_CLI_COMMAND="$orca_cli" ORCA_LOG="$T/argv" \
  ORCA_LAYOUT="$T/layout" ORCA_TERMINAL_HANDLE=term_parent ORCA_HANG=list \
  python3 -I "$T/sample.py" "$P" "" "$time_scale" "" open --role verify --title 'T1 verify: example' --cols 160 --json \
  >"$T/first.out" 2>&1 &
first=$!
poll_iterations=$((100 * time_scale))
for ((i = 0; i < poll_iterations; i++)); do
  grep -qx 'hung list entered' "$T/argv.lists" && break
  sleep 0.01
done
started=$SECONDS
second_ec=99
second_out='hung list did not start in time'
if (( i < poll_iterations )); then
  echo 'second launch' >>"$T/argv.lists"
  second_out=$(env -i HOME="$T" PATH="$PATH" TMPDIR="$T" ODD_FLOW_HOME="$T" ORCA_CLI_COMMAND="$orca_cli" ORCA_LOG="$T/argv" \
    ORCA_LAYOUT="$T/layout" ORCA_TERMINAL_HANDLE=term_parent ORCA_HANG= \
    python3 -I "$T/sample.py" "$P" "" "$time_scale" "" open --role verify --title 'T1 verify: example' --cols 160 --json 2>&1)
  second_ec=$?
fi
wait "$first"; first_ec=$?
events=$(cat "$T/argv.lists")
[[ -z "$windows" ]] || events=${events//$'\r'/}
out="first=$first_ec $(cat "$T/first.out") second=$second_ec $second_out"$'\n'"$events"
ec=0
if (( first_ec != 1 || second_ec != 0 || SECONDS - started >= elapsed_bound )); then ec=1; fi
[[ "$events" == $'lock held: True\nhung list entered\nsecond launch\nhung list finished\nlist entered' ]] || ec=1
expect "a hung list releases the pane lock to a parallel launch" 0 "$ec" \
  'first=1 odd-flow: Orca terminal list: timed out (limit: '"$time_scale"'s) second=0 {"placement": "split-right", "handle": "term_new"'

# Optional advise role: exits 2 when unconfigured, opens normally when configured.
printf '# Role: advise\n\n## Task\nQuestion.\n' >"$T/advise-spec.md"
layout "$p"
out=$(open_pane --role advise --cols 200); ec=$?
expect "unconfigured advise via --role exits 2 without Orca calls" 2 "$ec" \
  "odd-flow: role 'advise' is not configured in profile 'test'" $'\nargv:\n\nend argv'
out=$(open_pane --spec-file "$T/advise-spec.md" --cols 200); ec=$?
expect "unconfigured advise via --spec-file exits 2 without Orca calls" 2 "$ec" \
  "odd-flow: role 'advise' is not configured in profile 'test'" $'\nargv:\n\nend argv'
out=$(parent=structworker_parent structured_session=1 agent_session=chat_abc open_pane --role advise --cols 200); ec=$?
expect "dispatched chat: unconfigured advise exits 2 without Orca calls" 2 "$ec" \
  "odd-flow: role 'advise' is not configured in profile 'test'" $'\nargv:\n\nend argv'
printf '%s\n' '{"default":"test","profiles":{"test":{"advise":{"agent":"claude"}}}}' >"$T/profiles.json"
out=$(parent=structworker_parent structured_session=1 agent_session=chat_abc open_pane --role advise --cols 200); ec=$?
expect "dispatched chat: configured advise places a chat without Orca calls" 0 "$ec" \
  '"placement": "chat", "handle": null' $'\nargv:\n\nend argv'
out=$(open_pane --spec-file "$T/advise-spec.md" --cols 160); ec=$?
expect "configured advise via --spec-file opens normally" 0 "$ec" \
  '"placement": "split-right", "handle": "term_new"' "$list_call$right_call$title_call"
expect "configured advise reports resolved role and agent" 0 "$ec" \
  '"role": "advise", "agent": "claude", "model": null, "effort": null'

# Role fallback: --fallback opens the configured fallback; without it the primary is used.
fb_split="claude --model 'm-fb' --effort 'low' --settings '${settings//\'/\'\\\'\'}'"
fb_right_call=${right_call/"$claude_command"/$fb_split}
no_calls=$'\nargv:\n\nend argv'
printf '# Role: verify\n\n## Task\nCheck.\n' >"$T/verify-spec.md"
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"antigravity"},"verify":{"agent":"codex","model":"g-a","fallback":{"agent":"claude","model":"m-fb","effort":"low"}}}}}' >"$T/profiles.json"
layout "$p"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback); ec=$?
expect "fallback opens the fallback split command and reports it" 0 "$ec" \
  '"role": "verify", "agent": "claude", "model": "m-fb", "effort": "low", "used_fallback": true' "$list_call$fb_right_call$title_call"
out=$(text_output=1 open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback); ec=$?
expect "fallback text output carries the fallback notice" 0 "$ec" \
  'role fallback -> claude / m-fb / effort low (primary: codex / g-a'
out=$(parent=structworker_parent structured_session=1 agent_session=chat_abc open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback); ec=$?
expect "fallback in a chat session places a chat without Orca calls" 0 "$ec" \
  '"placement": "chat", "handle": null' "$no_calls"
expect "fallback in a chat session reports used_fallback" 0 "$ec" '"agent": "claude", "model": "m-fb", "effort": "low", "used_fallback": true'
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160); ec=$?
expect "primary launch with a configured fallback uses the primary" 0 "$ec" \
  '"role": "verify", "agent": "codex", "model": "g-a", "effort": null}'
[[ "$out" != *used_fallback* ]]; expect "primary launch omits used_fallback" 0 "$?" ''

printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"antigravity"},"verify":{"agent":"claude"}}}}' >"$T/profiles.json"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback); ec=$?
expect "fallback without a configured fallback exits 2 without Orca calls" 2 "$ec" \
  "role 'verify' has no fallback configured" "$no_calls"
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"codex","model":"g-b","effort":"low"},"verify":{"agent":"claude","fallback":{"agent":"codex","model":"g-b","effort":"high"}}}}}' >"$T/profiles.json"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback); ec=$?
expect "verify fallback matching the writer exits 2 without Orca calls" 2 "$ec" \
  "fallback for 'verify' cannot be used" "$no_calls"
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"codex","model":"g-b","effort":"low"},"review":{"agent":"pi","fallback":{"agent":"codex","model":"g-b"}}}}}' >"$T/profiles.json"
out=$(open_pane --role review-second --cols 160 --fallback); ec=$?
expect "review-second fallback matching the writer exits 2 without Orca calls" 2 "$ec" \
  "cannot be used" "$no_calls"

# --author replaces the profile writer in the fallback independence check, as in profile.py resolve.
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"claude","model":"m-fb"},"verify":{"agent":"codex","model":"g-a","fallback":{"agent":"claude","model":"m-fb","effort":"low"}}}}}' >"$T/profiles.json"
layout "$p"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback --author codex/g-z); ec=$?
expect "--author unblocks a fallback that matches only the profile writer" 0 "$ec" \
  '"role": "verify", "agent": "claude", "model": "m-fb", "effort": "low", "used_fallback": true' "$list_call$fb_right_call$title_call"
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"antigravity"},"verify":{"agent":"codex","model":"g-a","fallback":{"agent":"claude","model":"m-fb","effort":"low"}}}}}' >"$T/profiles.json"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback --author claude/m-fb); ec=$?
expect "--author matching the fallback exits 2 without Orca calls" 2 "$ec" \
  "matches writer (claude / m-fb)" "$no_calls"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --author codex/g-z); ec=$?
expect "--author without --fallback exits 2 without Orca calls" 2 "$ec" \
  "--author requires --fallback" "$no_calls"
out=$(open_pane --spec-file "$T/verify-spec.md" --cols 160 --fallback --author codex/); ec=$?
expect "malformed --author exits 2 without Orca calls" 2 "$ec" \
  "invalid --author 'codex/'" "$no_calls"
printf '%s\n' '{"default":"test","profiles":{"test":{"write":{"agent":"antigravity"}}}}' >"$T/profiles.json"
out=$(open_pane --spec-file "$T/advise-spec.md" --cols 160 --fallback); ec=$?
expect "fallback for unconfigured advise exits 2 without Orca calls" 2 "$ec" \
  "role 'advise' is not configured in profile 'test'" "$no_calls"

# Writer spec surface check runs before Orca calls and pane lock side effects.
printf '# Role: write\n\n## Task\nBad surface.\n\n## Allowed edit surfaces\n\n../bad\n' >"$T/bad-write-spec.md"
printf '# Role: write\n\n## Task\nGood surface.\n\n## Allowed edit surfaces\n\nsrc/a.py\n' >"$T/good-write-spec.md"
lock_file="$T/odd-flow-pane-term_parent.lock"
rm -f "$lock_file"
out=$(open_pane --spec-file "$T/bad-write-spec.md" --cols 160); ec=$?
expect "invalid writer spec exits 2 without Orca calls" 2 "$ec" "../bad" "$no_calls"
[[ ! -e "$lock_file" ]]; expect "invalid writer spec leaves no pane lock file" 0 "$?" ""
out=$(open_pane --spec-file "$T/good-write-spec.md" --cols 160); ec=$?
expect "valid writer spec places a pane normally" 0 "$ec" '"role": "write"'

echo "scratch: $T"
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
