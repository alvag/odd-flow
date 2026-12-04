#!/usr/bin/env bash
# Behavioral checks for odd-flow scripts/hc_worker.py without a live hc core.
set -u
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)" || exit 1
W="$ROOT/skills/odd-flow/scripts/hc_worker.py"
SETTINGS="$ROOT/skills/odd-flow/scripts/claude-worker-settings.json"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT

PYEXE=$(python3 -I -c 'import sys; print(sys.executable)') || exit 1
platform=$(python3 -I -c 'import sys; print(sys.platform)') || exit 1
if [[ "$platform" == win32 ]]; then
  SETTINGS=$(python3 -I -c 'import sys; from pathlib import Path; sys.stdout.write(str(Path(sys.argv[1]).resolve()))' "$(cygpath -w "$SETTINGS")")
fi

mkdir -p "$T/home" "$T/tmp" "$T/odd" "$T/work" "$T/specs" "$T/hc-bin" "$T/empty-path"

cat >"$T/profiles.json" <<'JSON'
{
  "default": "test",
  "profiles": {
    "test": {
      "explore": {"agent": "antigravity", "model": "gemini-4-hydrogen", "effort": "low"},
      "write": {"agent": "claude", "model": "claude-opus-5-5", "effort": "high"},
      "verify": {"agent": "claude"},
      "review": {"agent": "codex", "model": "gpt-6.2-astra", "effort": "high"},
      "review-second": {"agent": "codex", "model": "gpt-6.2-sol", "effort": "medium"},
      "refute": {"agent": "pi", "model": "pi-fast", "effort": "low"}
    },
    "custom-plain": {
      "explore": {"agent": "my-agent"}
    },
    "custom-flags": {
      "explore": {"agent": "my-agent", "model": "m1", "effort": "high"}
    }
  }
}
JSON
cp "$T/profiles.json" "$T/odd/profiles.json"

cat >"$T/specs/explore.md" <<'MD'
# Role: explore

## Task
Inspect the repository.
MD

cat >"$T/specs/review.md" <<'MD'
# Role: review

## Task
Review the candidate diff.
MD

cat >"$T/specs/write-valid.md" <<'MD'
# Role: write

## Task
Implement the change.

## Allowed edit surfaces
skills/odd-flow/scripts/hc_worker.py
tests/hc-dispatch-check.sh
MD

cat >"$T/specs/write-missing-surface.md" <<'MD'
# Role: write

## Task
Implement without an edit surface.
MD

cat >"$T/specs/write-bad-surface.md" <<'MD'
# Role: write

## Task
Implement with traversal.

## Allowed edit surfaces
../outside.py
MD

cat >"$T/specs/write-multispace-bad-surface.md" <<'MD'
# Role:  write

## Task
Implement with multi-space role header and invalid surface.

## Allowed edit surfaces
../outside.py
MD

printf '# Role:\twrite\n\n## Task\nImplement with tab role header and missing surface.\n' >"$T/specs/write-tab-missing-surface.md"

cat >"$T/specs/verify.md" <<'MD'
# Role: verify

## Task
Verify behavior.
MD

cat >"$T/specs/refute.md" <<'MD'
# Role: refute

## Task
Refute assumptions.
MD

cat >"$T/hc-bin/hc" <<'SH'
#!/bin/sh
if [ -n "${HC_LOG:-}" ]; then
  "$HC_PYEXE" -I -c 'import json, sys; open(sys.argv[1], "a", encoding="utf-8").write(json.dumps(sys.argv[2:]) + "\n")' "$HC_LOG" "$@"
fi
sub="${1:-}"
case "$sub" in
  get|kill|rm)
    if [ "${2:-}" != "--json" ] || [ "${3:-}" != "--" ] || [ -z "${4:-}" ]; then
      echo "unexpected hc $sub argv: $*" >&2
      exit 98
    fi
    ;;
esac
case "$sub" in
  get)
    case "${HC_GET_MODE:-space}" in
      space)
        printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha","herdr.tab":"tab-9"}}\n' "$4" "$4"
        ;;
      space-no-tab)
        printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha"}}\n' "$4" "$4"
        ;;
      empty-tab)
        printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"space-alpha","herdr.tab":"   "}}\n' "$4" "$4"
        ;;
      no-space)
        printf '{"id":"%s","address":"%s","state":"working","labels":{}}\n' "$4" "$4"
        ;;
      no-space-with-tab)
        printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.tab":"tab-9"}}\n' "$4" "$4"
        ;;
      empty-space)
        printf '{"id":"%s","address":"%s","state":"working","labels":{"herdr.space":"   "}}\n' "$4" "$4"
        ;;
      child)
        printf '{"id":"%s","address":"%s","state":"working","parent":"t37"}\n' "$4" "$4"
        ;;
      child-finished)
        printf '{"id":"%s","address":"%s","state":"finished","parent":"t37"}\n' "$4" "$4"
        ;;
      child-alias)
        printf '{"id":"t99","address":"t99","state":"working","parent":"t37"}\n'
        ;;
      bad-address)
        printf '{"id":"t99","address":"bad$addr","state":"working","parent":"t37"}\n'
        ;;
      other-parent)
        printf '{"id":"%s","address":"%s","state":"working","parent":"t999"}\n' "$4" "$4"
        ;;
      no-parent)
        printf '{"id":"%s","address":"%s","state":"working"}\n' "$4" "$4"
        ;;
      non-string-parent)
        printf '{"id":"%s","address":"%s","state":"working","parent":37}\n' "$4" "$4"
        ;;
      alias-self)
        printf '{"id":"t37","address":"t37","state":"working","parent":"t0"}\n'
        ;;
      finished)
        printf '{"id":"%s","address":"%s","state":"finished"}\n' "$4" "$4"
        ;;
      no-address)
        printf '{"id":"%s","address":"","state":"working"}\n' "$4"
        ;;
      bad-json)
        echo "not-json"
        ;;
      non-object)
        printf '["%s"]\n' "$4"
        ;;
      fail)
        echo "core offline" >&2
        exit 1
        ;;
    esac
    ;;
  run)
    run_mode=$("$HC_PYEXE" -I - "${HC_LOG:-}" "${HC_RUN_MODE:-ok}" "${HC_RUN_FAIL_AT:-}" <<'PY'
import json, sys
log_path, mode, fail_at = sys.argv[1], sys.argv[2], sys.argv[3]
run_idx = 1
if log_path:
    with open(log_path, encoding="utf-8") as fh:
        calls = [json.loads(line) for line in fh if line.strip()]
    run_idx = sum(1 for c in calls if c and c[0] == "run")
if fail_at and str(run_idx) != fail_at:
    mode = "ok"
print(f"{mode}|{run_idx}")
PY
)
    eff_mode="${run_mode%|*}"
    run_idx="${run_mode#*|}"
    case "$eff_mode" in
      ok)
        addr_num=$((98 + run_idx))
        printf '{"id":"t%s","address":"t%s","state":"running"}\n' "$addr_num" "$addr_num"
        ;;
      fail)
        echo "spawn rejected by core" >&2
        exit 1
        ;;
      bad-json)
        echo "not-json"
        ;;
      bad-json-long)
        "$HC_PYEXE" -I -c 'print("A" * 210 + "TAIL_BEYOND_LIMIT")'
        ;;
      non-object)
        printf '["t99"]\n'
        ;;
      no-address)
        printf '{"id":"t99","state":"running"}\n'
        ;;
      timeout)
        printf 'partial-stdout-before-timeout\n'
        sleep 2
        ;;
    esac
    ;;
  ls)
    shift
    "$HC_PYEXE" -I - "$@" <<'PY'
import json, os, sys
args = sys.argv[1:]
mode = os.environ.get("HC_LS_MODE", "ok")
labels = {}
i = 0
while i < len(args):
    if args[i] == "--label" and i + 1 < len(args) and "=" in args[i + 1]:
        k, v = args[i + 1].split("=", 1)
        labels[k] = v
        i += 2
    else:
        i += 1
if mode == "fail":
    sys.stderr.write("ls failed\n")
    sys.exit(1)
if mode == "overflow-fail" and labels.get("herdr.tab", "").startswith("odd-workers-"):
    sys.stderr.write("ls overflow failed\n")
    sys.exit(1)
if mode == "bad-json":
    print("not-json")
    sys.exit(0)
if mode == "no-terminals":
    print('{"items":[]}')
    sys.exit(0)
tab = labels.get("herdr.tab")
if tab is not None:
    counts = json.loads(os.environ.get("HC_LS_COUNTS", "{}"))
    if tab in counts:
        n = counts[tab]
    elif tab == "tab-9":
        n = 1
    else:
        n = 0
    terms = [{"id": f"p{idx}", "address": f"p{idx}", "name": f"pane-{idx}"} for idx in range(n)]
else:
    names = json.loads(os.environ.get("HC_LS_NAMES", "[]"))
    terms = [{"id": f"live-{idx}", "address": f"live-{idx}", "name": nm} for idx, nm in enumerate(names)]
print(json.dumps({"terminals": terms}))
PY
    ;;
  kill)
    case "${HC_KILL_MODE:-ok}" in
      ok)
        printf '{"address":"%s","state":"finished"}\n' "$4"
        ;;
      finished)
        printf '{"error":"already finished"}\n' >&2
        exit 11
        ;;
      error)
        echo "permission denied" >&2
        exit 3
        ;;
    esac
    ;;
  rm)
    case "${HC_RM_MODE:-ok}" in
      ok)
        printf '{"address":"%s","removed":true}\n' "$4"
        ;;
      error)
        echo "cannot remove" >&2
        exit 1
        ;;
    esac
    ;;
  label)
    if [ "${2:-}" != "--json" ] || [ "${3:-}" != "--" ] || [ -z "${4:-}" ]; then
      echo "unexpected hc label argv: $*" >&2
      exit 98
    fi
    if [ "${HC_LABEL_MODE:-ok}" = "fail" ]; then
      echo "label rejected" >&2
      exit 1
    fi
    printf '{"address":"%s"}\n' "$4"
    ;;
  *)
    echo "unexpected hc subcommand: $sub" >&2
    exit 99
    ;;
esac
SH
chmod +x "$T/hc-bin/hc"

cat >"$T/hc-bin/herdr-app" <<'SH'
#!/bin/sh
exec "$HC_PYEXE" -I - "$@" <<'PY'
import json, os, sys

args = sys.argv[1:]
log_path = os.environ.get("HERDR_APP_LOG", "")
if log_path:
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(args) + "\n")
    with open(log_path, encoding="utf-8") as fh:
        calls = [json.loads(line) for line in fh if line.strip()]
else:
    calls = [args]

sub = args[0] if args else ""
if sub == "status":
    mode = os.environ.get("HERDR_APP_STATUS_MODE", "ok")
    count = sum(1 for c in calls if c and c[0] == "status")
    if mode == "switch-after-1":
        mode = "ok" if count == 1 else "other-tab"
    elif mode == "switch-after-2":
        mode = "ok" if count <= 2 else "other-tab"
    elif mode == "switch-space-after-1":
        mode = "ok" if count == 1 else "other-space"
    if mode == "pending-settle":
        keep_indices = [i for i, c in enumerate(calls[:-1]) if len(c) >= 2 and c[0] == "do" and c[1] == "terminal.keep"]
        if not keep_indices:
            pane_id = "p-orig"
        else:
            polls_after = sum(1 for c in calls[keep_indices[-1] + 1:-1] if c and c[0] == "status")
            pane_id = "p-orig" if polls_after == 0 else "p-new"
        print(json.dumps({"space": "space-alpha", "tab": "tab-9", "focused_pane": pane_id}))
    elif mode == "pending-batch":
        keep_indices = [i for i, c in enumerate(calls[:-1]) if len(c) >= 2 and c[0] == "do" and c[1] == "terminal.keep"]
        if not keep_indices:
            pane_id = "p-orig"
        else:
            knum = len(keep_indices)
            polls_after = sum(1 for c in calls[keep_indices[-1] + 1:-1] if c and c[0] == "status")
            if polls_after == 0:
                pane_id = "p-orig" if knum == 1 else f"p-w{knum - 1}"
            else:
                pane_id = f"p-w{knum}"
        print(json.dumps({"space": "space-alpha", "tab": "tab-9", "focused_pane": pane_id}))
    elif mode == "ok":
        print(json.dumps({"space": "space-alpha", "tab": "tab-9", "focused_pane": "p-orig"}))
    elif mode == "other-tab":
        print(json.dumps({"space": "space-alpha", "tab": "tab-other", "focused_pane": "p-orig"}))
    elif mode == "other-space":
        print(json.dumps({"space": "space-beta", "tab": "tab-9", "focused_pane": "p-orig"}))
    elif mode == "null-pane":
        print(json.dumps({"space": "space-alpha", "tab": "tab-9", "focused_pane": None}))
    elif mode == "empty-pane":
        print(json.dumps({"space": "space-alpha", "tab": "tab-9", "focused_pane": "   "}))
    elif mode == "bad-json":
        print("not-json")
    elif mode == "fail":
        sys.stderr.write("status failed\n")
        sys.exit(1)
    else:
        sys.stderr.write(f"unknown status mode: {mode}\n")
        sys.exit(99)
elif sub == "ls":
    mode = os.environ.get("HERDR_APP_LS_MODE", "parent-only")
    count = sum(1 for c in calls if c and c[0] == "ls")
    if mode == "fail":
        sys.stderr.write("ls failed\n")
        sys.exit(1)
    if mode == "bad-json":
        print("not-json")
        sys.exit(0)
    if mode == "no-parent":
        terms = [{"terminal": "t50", "pane": "p-50"}]
    elif mode == "with-worker":
        terms = [
            {"terminal": "t37", "pane": "p-orig", "sub_agents": [{"terminal": "t99"}, {"terminal": "t100"}]},
            {"terminal": "t50", "pane": "p-50"},
        ]
    elif mode == "delayed-subagent":
        ready_at = int(os.environ.get("HERDR_APP_LS_READY_AT", "3"))
        subs = [{"terminal": "t99"}, {"terminal": "t100"}, {"terminal": "t101"}] if count >= ready_at else []
        terms = [{"terminal": "t37", "pane": "p-orig", "sub_agents": subs}]
    elif mode == "with-subagent":
        terms = [{"terminal": "t37", "pane": "p-orig", "sub_agents": [{"terminal": "t99"}, {"terminal": "t100"}, {"terminal": "t101"}]}]
    else:
        terms = [{"terminal": "t37", "pane": "p-orig"}]
    print(json.dumps({"spaces": [{"id": "space-alpha", "tabs": [{"id": "tab-9", "terminals": terms}]}]}))
elif sub == "do":
    cmd = args[1] if len(args) > 1 else ""
    rest = args[2:]
    if cmd == "pane.focus":
        if len(rest) != 2 or rest[0] not in ("--pane", "--terminal") or not rest[1]:
            sys.stderr.write(f"unexpected pane.focus args: {rest}\n")
            sys.exit(98)
        fmode = os.environ.get("HERDR_APP_FOCUS_MODE", "ok")
        if fmode == "fail-terminal" and rest[0] == "--terminal":
            print(json.dumps({"error": "pane not found"}))
            sys.exit(1)
        if fmode == "fail":
            print(json.dumps({"error": "focus failed"}))
            sys.exit(1)
        print("{}")
    elif cmd == "terminal.keep":
        if (
            len(rest) != 4
            or rest[0] != "--terminal"
            or not rest[1]
            or rest[2] != "--place"
            or rest[3] not in ("right", "down")
        ):
            sys.stderr.write(f"unexpected terminal.keep args: {rest}\n")
            sys.exit(98)
        kmode = os.environ.get("HERDR_APP_KEEP_MODE", "ok")
        kcount = sum(1 for c in calls if len(c) >= 2 and c[0] == "do" and c[1] == "terminal.keep")
        if kmode == "retry-once" and kcount == 1:
            print(json.dumps({"error": "no running terminal"}))
            sys.exit(1)
        if kmode == "no-running-always":
            print(json.dumps({"error": "no running terminal"}))
            sys.exit(1)
        if kmode == "error":
            print(json.dumps({"error": "keep failed"}))
            sys.exit(1)
        if kmode == "pending":
            print(json.dumps({"pending": True, "pane": "p-new", "terminal": rest[1]}))
        elif kmode == "pending-batch":
            print(json.dumps({"pending": True, "pane": f"p-w{kcount}", "terminal": rest[1]}))
        else:
            print(json.dumps({"pane": "p-new", "terminal": rest[1]}))
    else:
        sys.stderr.write(f"unexpected herdr-app do command: {cmd}\n")
        sys.exit(99)
else:
    sys.stderr.write(f"unexpected herdr-app subcommand: {sub}\n")
    sys.exit(99)
PY
SH
chmod +x "$T/hc-bin/herdr-app"

hc_cli="$T/hc-bin/hc"
herdr_app_cli="$T/hc-bin/herdr-app"
if [[ "$platform" == win32 ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/hc")" >"$T/hc-bin/hc.cmd"
  hc_cli=$(cygpath -w "$T/hc-bin/hc.cmd")
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/herdr-app")" >"$T/hc-bin/herdr-app.cmd"
  herdr_app_cli=$(cygpath -w "$T/hc-bin/herdr-app.cmd")
fi

pass=0
fail=0

run_hc() {
  : >"$T/hc.log"
  : >"$T/herdr-app.log"
  env -i \
    HOME="$T/home" \
    USERPROFILE="$T/home" \
    PATH="${override_path-$PATH}" \
    TMPDIR="$T/tmp" \
    TEMP="$T/tmp" \
    TMP="$T/tmp" \
    ODD_FLOW_HOME="$T/odd" \
    ANTIGRAVITY_CONVERSATION_ID="conv-test" \
    HC_PYEXE="$PYEXE" \
    HC_LOG="$T/hc.log" \
    HERDR_APP_LOG="$T/herdr-app.log" \
    HERDR_APP_CLI_COMMAND="${override_herdr_app_cli-}" \
    ${override_profile+ODD_PROFILE="$override_profile"} \
    ${override_hc_cli+HC_CLI_COMMAND="$override_hc_cli"} \
    ${override_tid+HC_TERMINAL_ID="$override_tid"} \
    ${hc_get_mode+HC_GET_MODE="$hc_get_mode"} \
    ${hc_run_mode+HC_RUN_MODE="$hc_run_mode"} \
    ${hc_run_fail_at+HC_RUN_FAIL_AT="$hc_run_fail_at"} \
    ${hc_kill_mode+HC_KILL_MODE="$hc_kill_mode"} \
    ${hc_rm_mode+HC_RM_MODE="$hc_rm_mode"} \
    ${hc_label_mode+HC_LABEL_MODE="$hc_label_mode"} \
    ${hc_ls_mode+HC_LS_MODE="$hc_ls_mode"} \
    ${hc_ls_counts+HC_LS_COUNTS="$hc_ls_counts"} \
    ${hc_ls_names+HC_LS_NAMES="$hc_ls_names"} \
    ${herdr_app_status_mode+HERDR_APP_STATUS_MODE="$herdr_app_status_mode"} \
    ${herdr_app_ls_mode+HERDR_APP_LS_MODE="$herdr_app_ls_mode"} \
    ${herdr_app_ls_ready_at+HERDR_APP_LS_READY_AT="$herdr_app_ls_ready_at"} \
    ${herdr_app_focus_mode+HERDR_APP_FOCUS_MODE="$herdr_app_focus_mode"} \
    ${herdr_app_keep_mode+HERDR_APP_KEEP_MODE="$herdr_app_keep_mode"} \
    ${override_max_tab_panes+ODD_FLOW_HC_MAX_TAB_PANES="$override_max_tab_panes"} \
    "$PYEXE" -I "$W" "$@" 2>&1
}

run_hc_split() {
  : >"$T/hc.log"
  : >"$T/herdr-app.log"
  : >"$T/stdout.log"
  : >"$T/stderr.log"
  env -i \
    HOME="$T/home" \
    USERPROFILE="$T/home" \
    PATH="${override_path-$PATH}" \
    TMPDIR="$T/tmp" \
    TEMP="$T/tmp" \
    TMP="$T/tmp" \
    ODD_FLOW_HOME="$T/odd" \
    ANTIGRAVITY_CONVERSATION_ID="conv-test" \
    HC_PYEXE="$PYEXE" \
    HC_LOG="$T/hc.log" \
    HERDR_APP_LOG="$T/herdr-app.log" \
    HERDR_APP_CLI_COMMAND="${override_herdr_app_cli-}" \
    ${override_profile+ODD_PROFILE="$override_profile"} \
    ${override_hc_cli+HC_CLI_COMMAND="$override_hc_cli"} \
    ${override_tid+HC_TERMINAL_ID="$override_tid"} \
    ${hc_get_mode+HC_GET_MODE="$hc_get_mode"} \
    ${hc_run_mode+HC_RUN_MODE="$hc_run_mode"} \
    ${hc_run_fail_at+HC_RUN_FAIL_AT="$hc_run_fail_at"} \
    ${hc_kill_mode+HC_KILL_MODE="$hc_kill_mode"} \
    ${hc_rm_mode+HC_RM_MODE="$hc_rm_mode"} \
    ${hc_label_mode+HC_LABEL_MODE="$hc_label_mode"} \
    ${hc_ls_mode+HC_LS_MODE="$hc_ls_mode"} \
    ${hc_ls_counts+HC_LS_COUNTS="$hc_ls_counts"} \
    ${hc_ls_names+HC_LS_NAMES="$hc_ls_names"} \
    ${herdr_app_status_mode+HERDR_APP_STATUS_MODE="$herdr_app_status_mode"} \
    ${herdr_app_ls_mode+HERDR_APP_LS_MODE="$herdr_app_ls_mode"} \
    ${herdr_app_ls_ready_at+HERDR_APP_LS_READY_AT="$herdr_app_ls_ready_at"} \
    ${herdr_app_focus_mode+HERDR_APP_FOCUS_MODE="$herdr_app_focus_mode"} \
    ${herdr_app_keep_mode+HERDR_APP_KEEP_MODE="$herdr_app_keep_mode"} \
    ${override_max_tab_panes+ODD_FLOW_HC_MAX_TAB_PANES="$override_max_tab_panes"} \
    "$PYEXE" -I "$W" "$@" >"$T/stdout.log" 2>"$T/stderr.log"
}

check_py() {
  local name="$1"
  shift
  if "$PYEXE" -I - "$@" <<<"$CHECK_CODE"; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}

assert_exit_and_contains() {
  local name="$1" want_ec="$2" got_ec="$3" want_sub="$4" got_out="$5"
  if [[ "$want_ec" == "$got_ec" && "$got_out" == *"$want_sub"* ]]; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name"
    echo "  want exit $want_ec and substring: $want_sub"
    echo "  got  exit $got_ec: $got_out"
  fi
}

assert_zero_run_calls() {
  local name="$1"
  local count
  count=$("$PYEXE" -I - "$T/hc.log" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
print(sum(1 for c in calls if c and c[0] == "run"))
PY
)
  if [[ "$count" == "0" ]]; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: expected 0 hc run calls, got $count"
    cat "$T/hc.log"
  fi
}

# 1. Antigravity launch with herdr.space and herdr.tab visible split
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "exp-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, os, re, sys
ec, out, log_path, spec_path, cwd_path, tmp_dir = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["terminal"] == "t99", data
assert data["name"] == "exp-1", data
assert data["parent"] == "t37", data
assert data["role"] == "explore", data
assert data["agent"] == "antigravity", data
assert data["model"] == "gemini-4-hydrogen", data
assert data["effort"] == "low", data
assert data["visible"] is True, data
assert data["space"] == "space-alpha", data
assert data["tab"] == "tab-9", data
assert data["spec_file"] == os.path.abspath(spec_path), data
rf = data["report_file"]
assert re.fullmatch(r"exp-1-[0-9a-f]{8}-report\.md", os.path.basename(rf)), rf
assert os.path.dirname(rf) == os.path.abspath(os.path.join(tmp_dir, "odd-flow", "hc-t37")), rf
assert os.path.isdir(os.path.dirname(rf)), rf
assert os.path.commonpath([os.path.realpath(cwd_path), os.path.realpath(rf)]) != os.path.realpath(cwd_path), rf
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
run_calls = [c for c in calls if c and c[0] == "run"]
assert len(run_calls) == 1, calls
rc = run_calls[0]
sep = rc.index("--")
hc_part, child_part = rc[:sep], rc[sep + 1:]
assert hc_part == [
    "run", "--bg", "--json", "--name", "exp-1", "--cwd", os.path.abspath(cwd_path),
    "--label", "herdr.space=space-alpha", "--label", "herdr.tab=tab-9",
], hc_part
assert child_part[:-1] == ["agy", "--model", "gemini-4-hydrogen", "--effort", "low", "-i"], child_part
prompt = child_part[-1]
assert prompt.splitlines()[0] == "# Role: explore", prompt
assert os.path.abspath(spec_path) in prompt, prompt
assert rf in prompt, prompt
assert "status: interaction_required" in prompt and "question:" in prompt, prompt
assert "interactive ask tools" in prompt, prompt
assert data["argv"] == child_part, (data["argv"], child_part)
'
check_py "launch antigravity visible with herdr.space, herdr.tab and question prompt" "$ec" "$out" "$T/hc.log" "$T/specs/explore.md" "$T/work" "$T/tmp"

# 2. Claude launch (with model + effort, valid writer surface)
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/write-valid.md" --name "w-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, os, sys
ec, out, log_path, settings = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["agent"] == "claude", data
assert data["model"] == "claude-opus-5-5", data
assert data["effort"] == "high", data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
child = rc[rc.index("--") + 1:]
assert child[:-1] == ["claude", "--model", "claude-opus-5-5", "--effort", "high", "--settings", settings], child
assert child[-1].splitlines()[0] == "# Role: write", child[-1]
assert "status: interaction_required" in child[-1] and "question:" in child[-1], child[-1]
assert "interactive ask tools" in child[-1], child[-1]
'
check_py "launch claude writer with model, effort and claude-worker-settings.json" "$ec" "$out" "$T/hc.log" "$SETTINGS"

# 3. Claude launch without model/effort (verify role)
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/verify.md" --name "ver-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path, settings = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
child = rc[rc.index("--") + 1:]
assert child[:-1] == ["claude", "--settings", settings], child
assert child[-1].splitlines()[0] == "# Role: verify", child[-1]
'
check_py "launch claude without model/effort keeps --settings" "$ec" "$out" "$T/hc.log" "$SETTINGS"

# 4. Codex launch with --role review-second -> prompt line 1 is # Role: review
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/review.md" --role "review-second" --name "rev-2" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["role"] == "review-second", data
assert data["agent"] == "codex", data
assert data["model"] == "gpt-6.2-sol", data
assert data["effort"] == "medium", data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
child = rc[rc.index("--") + 1:]
assert child[:-1] == [
    "codex", "--no-daemon",
    "-m", "gpt-6.2-sol",
    "-c", "model_reasoning_effort=medium",
    "-c", "check_for_update_on_startup=false",
], child
assert child[-1].splitlines()[0] == "# Role: review", child[-1]
assert "status: interaction_required" in child[-1] and "question:" in child[-1], child[-1]
assert "interactive ask tools" in child[-1], child[-1]
'
check_py "launch codex review-second uses codex flags and base role prompt" "$ec" "$out" "$T/hc.log"

# 5. Pi launch
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/refute.md" --name "ref-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
child = rc[rc.index("--") + 1:]
assert child[:-1] == ["pi", "--model", "pi-fast", "--thinking", "low"], child
assert child[-1].splitlines()[0] == "# Role: refute", child[-1]
assert "status: interaction_required" in child[-1] and "question:" in child[-1], child[-1]
assert "interactive ask tools" in child[-1], child[-1]
'
check_py "launch pi uses --model and --thinking flags" "$ec" "$out" "$T/hc.log"

# 6. Custom agent without model/effort succeeds; with model/effort exits 2
out=$(override_hc_cli="$hc_cli" override_tid="t37" override_profile="custom-plain" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "cust-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
child = rc[rc.index("--") + 1:]
assert len(child) == 2 and child[0] == "my-agent", child
'
check_py "launch unknown agent without model/effort uses [agent, prompt]" "$ec" "$out" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid="t37" override_profile="custom-flags" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "cust-2" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch unknown agent with model/effort exits 2" 2 "$ec" "unsupported hc agent 'my-agent' with model/effort" "$out"
assert_zero_run_calls "launch unknown agent with model/effort makes zero hc run calls"

# 7. Visibility and herdr.tab fallback when parent lacks space/tab, and --hidden flag
for mode in no-space empty-space no-space-with-tab; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$mode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "hid-$mode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is False and data["space"] is None and data["tab"] is None, data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert [c for c in calls if c[0] == "ls"] == [], calls
rc = [c for c in calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "--label" not in hc_part, hc_part
'
  check_py "launch falls back to hidden when parent $mode" "$ec" "$out" "$T/hc.log"
done

for mode in space-no-tab empty-tab; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$mode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "vis-$mode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
import json, os, sys
ec, out, log_path, cwd_path, name = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] is None, data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert [c for c in calls if c[0] == "ls"] == [], calls
rc = [c for c in calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert hc_part == ["run", "--bg", "--json", "--name", name, "--cwd", os.path.abspath(cwd_path), "--label", "herdr.space=space-alpha"], hc_part
'
  check_py "launch omits herdr.tab when parent $mode" "$ec" "$out" "$T/hc.log" "$T/work" "vis-$mode"
done

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "hid-flag" --cwd "$T/work" --hidden --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is False and data["space"] is None and data["tab"] is None, data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert [c for c in calls if c[0] == "ls"] == [], calls
rc = [c for c in calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "--label" not in hc_part, hc_part
'
check_py "launch --hidden omits herdr.space and herdr.tab labels even when parent has both" "$ec" "$out" "$T/hc.log"

# 8. Text output without --json
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "txt-1" --cwd "$T/work")
ec=$?
CHECK_CODE='
import sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
lines = out.splitlines()
assert "terminal: t99 (name: txt-1, visible: yes)" in lines, lines
assert ", tab:" not in out, out
assert any(line.startswith("report_file: ") for line in lines), lines
'
check_py "launch text output shows exact terminal line without tab suffix and report_file" "$ec" "$out"

# 9. Writer surface validation rejects invalid writer specs (exit 2, zero hc run calls)
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/write-missing-surface.md" --name "bad-w1" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch rejects writer missing Allowed edit surfaces" 2 "$ec" "missing ## Allowed edit surfaces" "$out"
assert_zero_run_calls "launch missing surface makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/write-bad-surface.md" --name "bad-w2" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch rejects writer traversal Allowed edit surfaces" 2 "$ec" "parent segment" "$out"
assert_zero_run_calls "launch traversal surface makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/write-multispace-bad-surface.md" --name "bad-w3" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch rejects multi-space write role header with invalid surface" 2 "$ec" "parent segment" "$out"
assert_zero_run_calls "launch multi-space write invalid surface makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/write-tab-missing-surface.md" --name "bad-w4" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch rejects tab write role header with missing surface" 2 "$ec" "missing ## Allowed edit surfaces" "$out"
assert_zero_run_calls "launch tab write missing surface makes zero hc run calls"

# 10. --report-file outside --cwd works; inside --cwd rejected (exit 2, zero hc run calls)
explicit_report="$T/reports/nested/custom-report.md"
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "rep-ok" --cwd "$T/work" --report-file "$explicit_report" --json)
ec=$?
CHECK_CODE='
import json, os, sys
ec, out, want = int(sys.argv[1]), sys.argv[2], os.path.abspath(sys.argv[3])
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["report_file"] == want, data
assert os.path.isdir(os.path.dirname(want)), want
'
check_py "launch accepts explicit --report-file outside --cwd and creates parent dir" "$ec" "$out" "$explicit_report"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "rep-in" --cwd "$T/work" --report-file "$T/work/sub/report.md" --json)
ec=$?
assert_exit_and_contains "launch rejects --report-file inside --cwd" 2 "$ec" "outside" "$out"
assert_zero_run_calls "launch --report-file inside --cwd makes zero hc run calls"
if [[ ! -e "$T/work/sub" ]]; then
  pass=$((pass + 1)); echo "PASS rejected --report-file does not create dir inside --cwd"
else
  fail=$((fail + 1)); echo "FAIL rejected --report-file created $T/work/sub"
fi

if [[ "$platform" != win32 ]]; then
  ln -s "$T/work" "$T/work-link"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "rep-sym" --cwd "$T/work" --report-file "$T/work-link/report.md" --json)
  ec=$?
  assert_exit_and_contains "launch rejects symlinked --report-file pointing inside --cwd" 2 "$ec" "outside" "$out"
  assert_zero_run_calls "launch symlinked --report-file makes zero hc run calls"
fi

existing_report="$T/reports/pre-existing-report.md"
mkdir -p "$(dirname "$existing_report")"
printf 'prior turn report\n' >"$existing_report"
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "rep-exist" --cwd "$T/work" --report-file "$existing_report" --json)
ec=$?
assert_exit_and_contains "launch rejects pre-existing --report-file" 2 "$ec" "already exists" "$out"
assert_zero_run_calls "launch pre-existing --report-file makes zero hc run calls"

# 11. Invalid --name and mismatched --role
for bad_name in "Upper" "-dash" "bad space" "a12345678901234567890123456789012"; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    run_hc launch --spec-file "$T/specs/explore.md" --name="$bad_name" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "launch rejects invalid --name ($bad_name)" 2 "$ec" "invalid worker --name" "$out"
  assert_zero_run_calls "launch invalid --name ($bad_name) makes zero hc run calls"
done

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --role "write" --name "bad-role" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch rejects mismatched --role vs spec" 2 "$ec" "does not match spec role" "$out"
assert_zero_run_calls "launch mismatched --role makes zero hc run calls"

# 12. Missing/invalid HC_TERMINAL_ID and hc failures
out=$(override_hc_cli="$hc_cli" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "no-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails when HC_TERMINAL_ID is unset" 1 "$ec" "unset" "$out"
assert_zero_run_calls "launch unset HC_TERMINAL_ID makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid='bad$id' \
  run_hc launch --spec-file "$T/specs/explore.md" --name "bad-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails when HC_TERMINAL_ID is malformed" 1 "$ec" "malformed" "$out"
assert_zero_run_calls "launch malformed HC_TERMINAL_ID makes zero hc run calls"

for get_case in \
  "finished|finished: hc terminal is already finished" \
  "fail|exit_error: hc get exited non-zero" \
  "no-address|invalid: hc get returned an invalid response" \
  "bad-json|invalid: hc get returned an invalid response" \
  "non-object|invalid: hc get returned an invalid response"; do
  IFS='|' read -r gmode want_msg <<<"$get_case"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$gmode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "bad-$gmode" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "launch fails cleanly when hc parent $gmode" 1 "$ec" "$want_msg" "$out"
  assert_zero_run_calls "launch $gmode parent makes zero hc run calls"
done

out=$(override_hc_cli="$T/hc-bin/does-not-exist" override_tid="t37" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "exec-tid" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails cleanly when hc CLI fails to exec" 1 "$ec" "exec_error: failed to execute hc CLI" "$out"
assert_zero_run_calls "launch exec_error parent makes zero hc run calls"

: >"$T/hc.log"
out=$(env -i HOME="$T/home" USERPROFILE="$T/home" PATH="$PATH" TMPDIR="$T/tmp" TEMP="$T/tmp" TMP="$T/tmp" \
  ODD_FLOW_HOME="$T/odd" ANTIGRAVITY_CONVERSATION_ID="conv-test" HC_PYEXE="$PYEXE" HC_LOG="$T/hc.log" \
  HERDR_APP_CLI_COMMAND="" HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" \
  "$PYEXE" -I - "$W" "$T/specs/explore.md" "$T/work" 2>&1 <<'PY'
import importlib.util, subprocess, sys
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("hc_worker", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired(["hc", "get"], 3)):
    sys.exit(mod.main(["launch", "--spec-file", sys.argv[2], "--name", "timeout-tid", "--cwd", sys.argv[3], "--json"]))
PY
)
ec=$?
assert_exit_and_contains "launch fails cleanly when hc get times out" 1 "$ec" "timeout: hc get timed out" "$out"
assert_zero_run_calls "launch timeout parent makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" hc_run_mode="fail" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "run-fail" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "launch fails cleanly when hc run fails" 1 "$ec" "spawn rejected by core" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
run_calls = [c for c in calls if c[0] == "run"]
assert len(run_calls) == 1, f"expected 1 hc run call (no retry/fallback), got {run_calls}"
'
check_py "launch does not retry or switch agent/model on hc run failure" "$T/hc.log"

for case_spec in \
  'bad-json|run-badjson|invalid JSON|not-json' \
  'non-object|run-nonobj|invalid JSON|["t99"]' \
  'no-address|run-noaddr|address|{"id":"t99","state":"running"}'; do
  IFS='|' read -r mode wname want_reason want_snip <<<"$case_spec"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" hc_run_mode="$mode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "$wname" --cwd "$T/work" --json)
  ec=$?
  for sub in "$want_reason" "$wname" "hc ls --all" "$want_snip"; do
    assert_exit_and_contains "launch $mode diagnostic includes $sub" 1 "$ec" "$sub" "$out"
  done
done

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" hc_run_mode="bad-json-long" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "run-longjson" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 1 and "run-longjson" in out and "hc ls --all" in out, (ec, out)
assert ("A" * 200 + "...") in out and "TAIL_BEYOND_LIMIT" not in out, out
'
check_py "launch invalid JSON truncates raw stdout snippet at 200 chars" "$ec" "$out"

: >"$T/hc.log"
out=$(env -i HOME="$T/home" USERPROFILE="$T/home" PATH="$PATH" TMPDIR="$T/tmp" TEMP="$T/tmp" TMP="$T/tmp" \
  ODD_FLOW_HOME="$T/odd" ANTIGRAVITY_CONVERSATION_ID="conv-test" HC_PYEXE="$PYEXE" HC_LOG="$T/hc.log" \
  HERDR_APP_CLI_COMMAND="" HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" HC_GET_MODE="space" HC_RUN_MODE="timeout" \
  "$PYEXE" -I - "$W" "$T/specs/explore.md" "$T/work" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("hc_worker", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.HC_TIMEOUT_SECS = 0.2
sys.exit(mod.main(["launch", "--spec-file", sys.argv[2], "--name", "run-timeout", "--cwd", sys.argv[3], "--json"]))
PY
)
ec=$?
for sub in "timed out" "run-timeout" "hc ls --all"; do
  assert_exit_and_contains "launch timeout diagnostic includes $sub" 1 "$ec" "$sub" "$out"
done

# 13. release: normal get + kill + rm
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child" hc_kill_mode="ok" hc_rm_mode="ok" \
  run_hc release t99 --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
assert json.loads(out) == {"terminal": "t99", "killed": True, "removed": True}, out
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"], ["kill", "--json", "--", "t99"], ["rm", "--json", "--", "t99"]], calls
'
check_py "release verifies child ownership then kills and removes active terminal" "$ec" "$out" "$T/hc.log"

# 14. release: already-finished child (state finished, kill exit 11) still runs rm
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child-finished" hc_kill_mode="finished" hc_rm_mode="ok" \
  run_hc release t99 --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
assert json.loads(out) == {"terminal": "t99", "killed": False, "removed": True}, out
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"], ["kill", "--json", "--", "t99"], ["rm", "--json", "--", "t99"]], calls
'
check_py "release treats kill exit 11 on finished child as already finished and still removes" "$ec" "$out" "$T/hc.log"

# 15. release: text output
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child" hc_kill_mode="ok" hc_rm_mode="ok" \
  run_hc release t99)
ec=$?
assert_exit_and_contains "release text output reports released state" 0 "$ec" "released: t99 (killed, removed)" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"], ["kill", "--json", "--", "t99"], ["rm", "--json", "--", "t99"]], calls
'
check_py "release text output runs get, kill, rm in order" "$T/hc.log"

# 16. release: unexpected kill error (exit 3) aborts without rm
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child" hc_kill_mode="error" hc_rm_mode="ok" \
  run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release fails on unexpected kill error (exit 3)" 1 "$ec" "permission denied" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"], ["kill", "--json", "--", "t99"]], calls
'
check_py "release does not run rm after unexpected kill error" "$T/hc.log"

# 17. release: rm error fails non-zero
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child" hc_kill_mode="ok" hc_rm_mode="error" \
  run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release fails on rm error" 1 "$ec" "cannot remove" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"], ["kill", "--json", "--", "t99"], ["rm", "--json", "--", "t99"]], calls
'
check_py "release rm error ran get, kill, rm in order" "$T/hc.log"

# 18. release: invalid terminal id exits 2; missing hc CLI exits 1
out=$(override_hc_cli="$hc_cli" run_hc release 'bad$tid' --json)
ec=$?
assert_exit_and_contains "release rejects invalid terminal id" 2 "$ec" "invalid hc terminal id" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release invalid terminal id makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" run_hc release --json -- --all)
ec=$?
assert_exit_and_contains "release rejects leading-dash terminal id" 2 "$ec" "invalid hc terminal id" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release leading-dash terminal id makes zero hc calls" "$T/hc.log"

out=$(override_path="$T/empty-path" override_tid="t37" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release fails when hc CLI is missing" 1 "$ec" "hc CLI is missing" "$out"

# 19. release: caller validation, self-release refusal, and child ownership enforcement (R1-003)
out=$(override_hc_cli="$hc_cli" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects unset HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID is unset" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release unset HC_TERMINAL_ID makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid='bad$id' run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects malformed HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID is malformed" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release malformed HC_TERMINAL_ID makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid="t37" run_hc release t37 --json)
ec=$?
assert_exit_and_contains "release refuses releasing parent itself" 2 "$ec" "refusing to release parent terminal 't37'" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release self-release makes zero hc calls" "$T/hc.log"

for get_case in \
  "fail|core offline" \
  "bad-json|invalid JSON" \
  "non-object|expected an object" \
  "no-address|missing 'address'"; do
  IFS='|' read -r gmode want_msg <<<"$get_case"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$gmode" \
    run_hc release t99 --json)
  ec=$?
  assert_exit_and_contains "release fails cleanly when hc get returns $get_case" 1 "$ec" "$want_msg" "$out"
  CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"]], calls
'
  check_py "release $get_case makes zero kill/rm calls" "$T/hc.log"
done

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="alias-self" \
  run_hc release parent-alias --json)
ec=$?
assert_exit_and_contains "release refuses parent alias resolved via hc get address" 2 "$ec" "refusing to release parent terminal 't37'" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "parent-alias"]], calls
'
check_py "release alias-self makes zero kill/rm calls" "$T/hc.log"

for owner_case in "other-parent" "no-parent" "non-string-parent"; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$owner_case" \
    run_hc release t99 --json)
  ec=$?
  assert_exit_and_contains "release refuses non-child ($owner_case)" 2 "$ec" "not a child of 't37'" "$out"
  CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"]], calls
'
  check_py "release $owner_case makes zero kill/rm calls" "$T/hc.log"
done

# 19b. release: resolved address used for kill/rm and invalid resolved address rejected
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child-alias" hc_kill_mode="ok" hc_rm_mode="ok" \
  run_hc release my-worker --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data == {"terminal": "t99", "killed": True, "removed": True}, data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "my-worker"], ["kill", "--json", "--", "t99"], ["rm", "--json", "--", "t99"]], calls
'
check_py "release alias resolves to child address t99 for kill and rm" "$ec" "$out" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="child-alias" hc_kill_mode="ok" hc_rm_mode="ok" \
  run_hc release my-worker)
ec=$?
assert_exit_and_contains "release alias text output reports resolved address" 0 "$ec" "released: t99 (killed, removed)" "$out"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="bad-address" \
  run_hc release my-worker --json)
ec=$?
assert_exit_and_contains "release rejects invalid resolved address" 1 "$ec" "invalid address" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "my-worker"]], calls
'
check_py "release invalid resolved address makes zero kill/rm calls" "$T/hc.log"

# 19c. Tab layout cap & overflow on launch and batch
mkdir -p "$T/manifests"
"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/work" <<'PY'
import json, os, sys
mdir, sdir, wdir = sys.argv[1], sys.argv[2], sys.argv[3]

def spec(name):
    return os.path.join(sdir, name)

with open(os.path.join(mdir, "three-explore.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("explore.md"), "name": f"b3-{i}"}
        for i in range(1, 4)
    ], fh)

with open(os.path.join(mdir, "five-explore.json"), "w", encoding="utf-8") as fh:
    json.dump({"workers": [
        {"spec_file": spec("explore.md"), "name": f"b5-{i}"}
        for i in range(1, 6)
    ]}, fh)

with open(os.path.join(mdir, "two-explore.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("explore.md"), "name": "b2-1"},
        {"spec_file": spec("explore.md"), "name": "b2-2"},
    ], fh)
PY

# Parent alone + 3-worker batch -> all 3 in parent_tab (tab-9), zero overflow probes
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["parent"] == "t37" and data["max_tab_panes"] == 4, data
tabs = [w["tab"] for w in data["workers"]]
assert tabs == ["tab-9", "tab-9", "tab-9"], tabs
assert all("layout_warning" not in w for w in data["workers"]), data["workers"]
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
ls_calls = [c for c in calls if c[0] == "ls"]
assert ls_calls == [["ls", "--json"], ["ls", "--json", "--label", "herdr.space=space-alpha", "--label", "herdr.tab=tab-9"]], ls_calls
run_calls = [c for c in calls if c[0] == "run"]
assert len(run_calls) == 3, run_calls
'
check_py "batch of 3 with parent alone places all 3 in parent_tab with single layout probe" "$ec" "$out" "$T/hc.log"

# Parent alone + 5-worker batch -> 3 in tab-9, 2 in odd-workers-t37-1
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/five-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9", "tab-9", "tab-9", "odd-workers-t37-1", "odd-workers-t37-1"], data
assert [w["terminal"] for w in data["workers"]] == ["t99", "t100", "t101", "t102", "t103"], data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
ls_calls = [c for c in calls if c[0] == "ls"]
assert ls_calls == [
    ["ls", "--json"],
    ["ls", "--json", "--label", "herdr.space=space-alpha", "--label", "herdr.tab=tab-9"],
    ["ls", "--json", "--label", "herdr.space=space-alpha", "--label", "herdr.tab=odd-workers-t37-1"],
], ls_calls
'
check_py "batch of 5 places 3 in parent_tab and 2 in odd-workers-t37-1 without re-probing" "$ec" "$out" "$T/hc.log"

# Filling odd-workers-t37-1 overflows to odd-workers-t37-2
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_ls_counts='{"tab-9":4,"odd-workers-t37-1":3}' \
  run_hc batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["odd-workers-t37-1", "odd-workers-t37-2"], data
'
check_py "overflow packs remaining slot in odd-workers-t37-1 then advances to odd-workers-t37-2" "$ec" "$out"

# Existing panes in parent_tab reduce remaining slots (3 existing -> 1 in parent_tab, 1 in overflow)
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_ls_counts='{"tab-9":3}' \
  run_hc batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9", "odd-workers-t37-1"], data
'
check_py "existing panes in parent_tab reduce remaining slots" "$ec" "$out"

# Single launch overflows when parent_tab is full
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_ls_counts='{"tab-9":4}' \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ovf-single" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["tab"] == "odd-workers-t37-1" and "layout_warning" not in data, data
'
check_py "single launch overflows to odd-workers-t37-1 when parent_tab is full" "$ec" "$out"

# All 16 overflow tabs full -> omits herdr.tab with layout_warning
full_counts='{"tab-9":4'
for k in $(seq 1 16); do
  full_counts="$full_counts,\"odd-workers-t37-$k\":4"
done
full_counts="$full_counts}"
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_ls_counts="$full_counts" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ovf-max" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] is None, data
assert "layout_warning" in data and "16" in data["layout_warning"], data
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
rc = [c for c in calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "herdr.space=space-alpha" in hc_part and all(not a.startswith("herdr.tab=") for a in hc_part), hc_part
'
check_py "full 16 overflow tabs falls back to space-only with layout_warning" "$ec" "$out" "$T/hc.log"

# --max-tab-panes and ODD_FLOW_HC_MAX_TAB_PANES override cap (CLI wins over env)
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  override_max_tab_panes="2" \
  run_hc batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["max_tab_panes"] == 2, data
assert [w["tab"] for w in data["workers"]] == ["tab-9", "odd-workers-t37-1", "odd-workers-t37-1"], data
'
check_py "ODD_FLOW_HC_MAX_TAB_PANES=2 overrides default cap" "$ec" "$out"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  override_max_tab_panes="2" \
  run_hc batch --manifest "$T/manifests/three-explore.json" --max-tab-panes 5 --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["max_tab_panes"] == 5, data
assert [w["tab"] for w in data["workers"]] == ["tab-9", "tab-9", "tab-9"], data
'
check_py "--max-tab-panes CLI flag overrides ODD_FLOW_HC_MAX_TAB_PANES env var" "$ec" "$out"

# Invalid --max-tab-panes / ODD_FLOW_HC_MAX_TAB_PANES exits 2 with zero hc run calls
for bad_cap in "0" "-2" "abc"; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "bad-cap" --max-tab-panes "$bad_cap" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "launch rejects invalid --max-tab-panes ($bad_cap)" 2 "$ec" "positive integer" "$out"
  assert_zero_run_calls "launch invalid --max-tab-panes ($bad_cap) makes zero hc run calls"

  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    override_max_tab_panes="$bad_cap" \
    run_hc batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "batch rejects invalid ODD_FLOW_HC_MAX_TAB_PANES ($bad_cap)" 2 "$ec" "positive integer" "$out"
  assert_zero_run_calls "batch invalid ODD_FLOW_HC_MAX_TAB_PANES ($bad_cap) makes zero hc run calls"
done

# hc ls failure degrades cleanly to parent_tab with layout_warning
for lmode in "fail" "bad-json" "no-terminals"; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" hc_ls_mode="$lmode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "ls-$lmode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["tab"] == "tab-9" and data.get("layout_warning"), data
'
  check_py "launch degrades to parent_tab with layout_warning when hc ls $lmode" "$ec" "$out"
done

# 19d. batch subcommand: mixed roles, manifests, text output, validation errors, disjoint surfaces, partial failure
cat >"$T/specs/w-a.md" <<'MD'
# Role: write

## Task
Edit file A.

## Allowed edit surfaces
skills/a.py
MD

cat >"$T/specs/w-b.md" <<'MD'
# Role: write

## Task
Edit file B.

## Allowed edit surfaces
skills/b.py
MD

cat >"$T/specs/w-dir.md" <<'MD'
# Role: write

## Task
Edit dir.

## Allowed edit surfaces
skills
MD

cat >"$T/specs/w-glob-py.md" <<'MD'
# Role: write

## Task
Edit py globs.

## Allowed edit surfaces
skills/*.py
MD

cat >"$T/specs/w-glob-md.md" <<'MD'
# Role: write

## Task
Edit md globs.

## Allowed edit surfaces
skills/*.md
MD

cat >"$T/specs/w-sub-a.md" <<'MD'
# Role: write

## Task
Edit subdir A.

## Allowed edit surfaces
skills/a/*.py
MD

cat >"$T/specs/w-sub-b.md" <<'MD'
# Role: write

## Task
Edit subdir B.

## Allowed edit surfaces
skills/b/*.py
MD

cat >"$T/specs/w-case.md" <<'MD'
# Role: write

## Task
Edit case variant.

## Allowed edit surfaces
Skills/A.py
MD

cat >"$T/specs/w-bslash.md" <<'MD'
# Role: write

## Task
Edit backslash variant.

## Allowed edit surfaces
skills\a.py
MD

"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/reports" <<'PY'
import json, os, sys
mdir, sdir, rdir = sys.argv[1], sys.argv[2], sys.argv[3]
def spec(n):
    return os.path.join(sdir, n)

with open(os.path.join(mdir, "mixed-ok.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "workers": [
            {"spec_file": spec("explore.md"), "name": "mix-exp"},
            {"spec_file": spec("w-a.md"), "name": "mix-wa"},
            {"spec_file": spec("w-b.md"), "name": "mix-wb", "hidden": True},
            {"spec_file": spec("review.md"), "name": "mix-rev", "role": "review-second"},
        ]
    }, fh)

with open(os.path.join(mdir, "empty-arr.json"), "w", encoding="utf-8") as fh:
    json.dump([], fh)
with open(os.path.join(mdir, "empty-obj.json"), "w", encoding="utf-8") as fh:
    json.dump({"workers": []}, fh)
with open(os.path.join(mdir, "bad-key.json"), "w", encoding="utf-8") as fh:
    json.dump([{"spec_file": spec("explore.md"), "name": "bk-1", "extra": 1}], fh)
with open(os.path.join(mdir, "bad-hidden.json"), "w", encoding="utf-8") as fh:
    json.dump([{"spec_file": spec("explore.md"), "name": "bh-1", "hidden": "yes"}], fh)
with open(os.path.join(mdir, "dup-name.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("explore.md"), "name": "same-n"},
        {"spec_file": spec("verify.md"), "name": "same-n"},
    ], fh)
with open(os.path.join(mdir, "dup-report.json"), "w", encoding="utf-8") as fh:
    rf1 = os.path.join(rdir, "shared.md")
    rf2 = os.path.join(rdir, ".", "shared.md")
    json.dump([
        {"spec_file": spec("explore.md"), "name": "dr-1", "report_file": rf1},
        {"spec_file": spec("verify.md"), "name": "dr-2", "report_file": rf2},
    ], fh)
with open(os.path.join(mdir, "disjoint-globs.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-sub-a.md"), "name": "dg-1"},
        {"spec_file": spec("w-sub-b.md"), "name": "dg-2"},
    ], fh)
with open(os.path.join(mdir, "overlap-exact.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-a.md"), "name": "ov-e1"},
        {"spec_file": spec("w-a.md"), "name": "ov-e2"},
    ], fh)
with open(os.path.join(mdir, "overlap-dir.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-dir.md"), "name": "ov-d1"},
        {"spec_file": spec("w-a.md"), "name": "ov-d2"},
    ], fh)
with open(os.path.join(mdir, "overlap-glob.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-glob-py.md"), "name": "ov-g1"},
        {"spec_file": spec("w-glob-md.md"), "name": "ov-g2"},
    ], fh)
with open(os.path.join(mdir, "overlap-case.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-a.md"), "name": "ov-c1"},
        {"spec_file": spec("w-case.md"), "name": "ov-c2"},
    ], fh)
with open(os.path.join(mdir, "mixed-invalid.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("explore.md"), "name": "mi-ok"},
        {"spec_file": spec("write-missing-surface.md"), "name": "mi-bad"},
    ], fh)
with open(os.path.join(mdir, "non-writer-and-writer.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("explore.md"), "name": "nw-1"},
        {"spec_file": spec("w-a.md"), "name": "nw-2"},
    ], fh)
with open(os.path.join(mdir, "overlap-bslash.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-a.md"), "name": "ov-b1"},
        {"spec_file": spec("w-bslash.md"), "name": "ov-b2"},
    ], fh)
PY

# Batch happy path mixed roles JSON
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/mixed-ok.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
workers = data["workers"]
assert len(workers) == 4, workers
assert [w["role"] for w in workers] == ["explore", "write", "write", "review-second"], workers
assert [w["visible"] for w in workers] == [True, True, False, True], workers
assert [w["tab"] for w in workers] == ["tab-9", "tab-9", None, "tab-9"], workers
'
check_py "batch mixed roles supports per-worker hidden and review-* role" "$ec" "$out"

# Batch happy path text output and --manifest help schema
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work")
ec=$?
CHECK_CODE='
import sys
ec, out = int(sys.argv[1]), sys.argv[2]
assert ec == 0, f"ec={ec} out={out}"
lines = out.splitlines()
assert "terminal: t99 (name: b2-1, visible: yes)" in lines, lines
assert "terminal: t100 (name: b2-2, visible: yes)" in lines, lines
assert ", tab:" not in out, out
assert any(line.startswith("report_file: ") for line in lines), lines
'
check_py "batch text output shows exact worker terminal lines without tab suffix" "$ec" "$out"

out=$(run_hc batch --help)
ec=$?
CHECK_CODE='
import sys
ec, out = int(sys.argv[1]), " ".join(sys.argv[2].split())
assert ec == 0, f"ec={ec} out={out}"
want = "JSON manifest file (array or {\"workers\": [...]}; keys: spec_file, name, optional role, cwd, report_file, hidden)"
assert want in out, out
'
check_py "batch --help documents manifest schema keys" "$ec" "$out"

# Batch validation errors (all exit 2, zero hc run calls)
for vcase in \
  "empty-arr.json|empty" \
  "empty-obj.json|empty" \
  "bad-key.json|unknown" \
  "bad-hidden.json|hidden" \
  "dup-name.json|duplicate worker name" \
  "dup-report.json|duplicate report_file" \
  "mixed-invalid.json|missing ## Allowed edit surfaces"; do
  IFS='|' read -r mfile want_sub <<<"$vcase"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    run_hc batch --manifest "$T/manifests/$mfile" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "batch rejects $mfile" 2 "$ec" "$want_sub" "$out"
  assert_zero_run_calls "batch $mfile makes zero hc run calls"
done

# Non-writers ignored by disjoint surface check alongside a writer
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/non-writer-and-writer.json" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "batch allows non-writer alongside writer" 0 "$ec" '"nw-2"' "$out"

# Live terminal name collision via hc ls
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_ls_names='["b2-2"]' \
  run_hc batch --manifest "$T/manifests/two-explore.json" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "batch rejects live terminal name collision" 2 "$ec" "b2-2" "$out"
assert_zero_run_calls "batch live name collision makes zero hc run calls"

# Disjoint writer surfaces allowed
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/disjoint-globs.json" --cwd "$T/work" --json)
ec=$?
assert_exit_and_contains "batch allows disjoint subdir globs" 0 "$ec" '"dg-2"' "$out"

# Overlapping writer surfaces rejected
for ocase in \
  "overlap-exact.json|ov-e1|ov-e2|skills/a.py" \
  "overlap-dir.json|ov-d1|ov-d2|skills" \
  "overlap-glob.json|ov-g1|ov-g2|skills/*.py" \
  "overlap-case.json|ov-c1|ov-c2|Skills/A.py" \
  'overlap-bslash.json|ov-b1|ov-b2|skills\\a.py'; do
  IFS='|' read -r mfile n1 n2 e1 <<<"$ocase"
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
    run_hc batch --manifest "$T/manifests/$mfile" --cwd "$T/work" --json)
  ec=$?
  assert_exit_and_contains "batch rejects $mfile (names $n1)" 2 "$ec" "$n1" "$out"
  assert_exit_and_contains "batch rejects $mfile (names $n2)" 2 "$ec" "$n2" "$out"
  assert_exit_and_contains "batch rejects $mfile (names $e1)" 2 "$ec" "$e1" "$out"
  assert_zero_run_calls "batch $mfile makes zero hc run calls"
done

# Git root grouping: same repo subdirs caught; separate Git worktrees allowed
run_isolated_git() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
    git -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
mkdir -p "$T/git-main/sub1" "$T/git-main/sub2"
if run_isolated_git -C "$T/git-main" init -q \
  && run_isolated_git -C "$T/git-main" config user.email "test@example.com" \
  && run_isolated_git -C "$T/git-main" config user.name "Test" \
  && printf 'init\n' >"$T/git-main/README.md" \
  && run_isolated_git -C "$T/git-main" add README.md \
  && run_isolated_git -C "$T/git-main" commit -q -m "init" \
  && run_isolated_git -C "$T/git-main" worktree add -q -b wt-branch "$T/git-wt" \
  && [[ -e "$T/git-wt/.git" ]] \
  && wt_top=$(run_isolated_git -C "$T/git-wt" rev-parse --show-toplevel) \
  && main_top=$(run_isolated_git -C "$T/git-main" rev-parse --show-toplevel) \
  && [[ -n "$wt_top" && -n "$main_top" && "$wt_top" != "$main_top" ]]; then
  pass=$((pass + 1))
  echo "PASS git worktree fixture setup creates distinct worktree root"
else
  fail=$((fail + 1))
  echo "FAIL git worktree fixture setup creates distinct worktree root"
fi

"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/git-main" "$T/git-wt" <<'PY'
import json, os, sys
mdir, sdir, gmain, gwt = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
def spec(n):
    return os.path.join(sdir, n)
with open(os.path.join(mdir, "same-repo-subdirs.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-a.md"), "name": "sr-1", "cwd": os.path.join(gmain, "sub1")},
        {"spec_file": spec("w-a.md"), "name": "sr-2", "cwd": os.path.join(gmain, "sub2")},
    ], fh)
with open(os.path.join(mdir, "diff-worktrees.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": spec("w-a.md"), "name": "wt-1", "cwd": gmain},
        {"spec_file": spec("w-a.md"), "name": "wt-2", "cwd": gwt},
    ], fh)
PY

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/same-repo-subdirs.json" --json)
ec=$?
assert_exit_and_contains "batch catches overlapping writers in different subdirs of same Git repo" 2 "$ec" "sr-1" "$out"
assert_exit_and_contains "batch catches overlapping writers in same Git repo (second worker)" 2 "$ec" "sr-2" "$out"
assert_zero_run_calls "batch same-repo-subdirs makes zero hc run calls"

out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/diff-worktrees.json" --json)
ec=$?
assert_exit_and_contains "batch allows identical relative surfaces across separate Git worktrees" 0 "$ec" '"wt-2"' "$out"

# Abnormal git rev-parse failures fail closed instead of falling back to per-subdir roots
mkdir -p "$T/bad-git-bin" "$T/non-git-a" "$T/non-git-b"
cat >"$T/bad-git-bin/git" <<'SH'
#!/bin/sh
echo "simulated git failure" >&2
exit 1
SH
chmod +x "$T/bad-git-bin/git"
if [[ "$platform" == win32 ]]; then
  printf '@echo simulated git failure 1>&2\r\n@exit /b 1\r\n' >"$T/bad-git-bin/git.cmd"
fi
"$PYEXE" -I - "$T/manifests" "$T/specs" "$T/non-git-a" "$T/non-git-b" <<'PY'
import json, os, sys
mdir, sdir, dir_a, dir_b = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(os.path.join(mdir, "non-git-siblings.json"), "w", encoding="utf-8") as fh:
    json.dump([
        {"spec_file": os.path.join(sdir, "w-a.md"), "name": "ng-1", "cwd": dir_a},
        {"spec_file": os.path.join(sdir, "w-a.md"), "name": "ng-2", "cwd": dir_b},
    ], fh)
PY

out=$(override_path="$T/bad-git-bin:$PATH" override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/same-repo-subdirs.json" --json)
ec=$?
assert_exit_and_contains "batch fails closed when git rev-parse exits non-zero" 2 "$ec" "cannot determine git repository root" "$out"
assert_zero_run_calls "batch git rev-parse failure makes zero hc run calls"

out=$(override_path="$T/empty-path" override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/same-repo-subdirs.json" --json)
ec=$?
assert_exit_and_contains "batch fails closed when git binary is missing inside git repo" 2 "$ec" "git executable is missing" "$out"
assert_zero_run_calls "batch missing git inside repo makes zero hc run calls"

out=$(override_path="$T/empty-path" override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc batch --manifest "$T/manifests/non-git-siblings.json" --json)
ec=$?
assert_exit_and_contains "batch allows separate non-git dirs when git binary is missing" 0 "$ec" '"ng-2"' "$out"

# Partial failure in batch stops spawning remaining workers and outputs structured JSON + stderr
override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_run_mode="fail" hc_run_fail_at="2" \
  run_hc_split batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json
ec=$?
CHECK_CODE='
import json, sys
ec, out_path, err_path, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 1, f"ec={ec}"
out = open(out_path, encoding="utf-8").read()
err = open(err_path, encoding="utf-8").read()
data = json.loads(out)
assert "spawn rejected by core" in data["error"], data
assert len(data["launched"]) == 1 and data["launched"][0]["terminal"] == "t99", data
assert data["failed"]["name"] == "b3-2" and data["failed"]["role"] == "explore", data
assert "spec_file" in data["failed"] and "report_file" in data["failed"], data
assert data["not_started"] == ["b3-3"], data
assert "odd-flow:" in err and "b3-2" in err and "t99" in err, err
calls = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
run_calls = [c for c in calls if c[0] == "run"]
assert len(run_calls) == 2, run_calls
'
check_py "batch partial failure stops remaining spawns and emits structured JSON + stderr" "$ec" "$T/stdout.log" "$T/stderr.log" "$T/hc.log"

override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  hc_run_mode="bad-json" hc_run_fail_at="2" \
  run_hc_split batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json
ec=$?
CHECK_CODE='
import json, sys
ec, out_path, err_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 1, f"ec={ec}"
data = json.loads(open(out_path, encoding="utf-8").read())
assert "hc ls --all" in data["error"] and "b3-2" in data["error"], data
assert len(data["launched"]) == 1 and data["not_started"] == ["b3-3"], data
err = open(err_path, encoding="utf-8").read()
assert "odd-flow:" in err and "hc ls --all" in err, err
'
check_py "batch partial bad-json preserves orphan diagnostic in error and stderr" "$ec" "$T/stdout.log" "$T/stderr.log"

# 20. Doc contract checks for hc-dispatch.md and escalation.md (S1-S3, S6-S7, S9)
HC_DOC="$ROOT/skills/odd-flow/references/hc-dispatch.md"
ESC_DOC="$ROOT/skills/odd-flow/references/escalation.md"

# S6: orca_chat is absent (not null)
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
assert "`orca_terminal` is null and `orca_chat` is absent" in doc, "missing orca_chat absent contract"
assert "and `orca_chat` are null" not in doc, "stale orca_chat null claim still present"
'
check_py "hc-dispatch.md documents orca_terminal null and orca_chat absent (S6)" "$HC_DOC"

# S9: herdr.tab split pane in parent tab with fallbacks
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "herdr.space",
    "herdr.tab",
    "split pane in the parent'\''s tab",
    "new tab in the space when `herdr.tab` is absent",
    "hidden when `herdr.space` is absent",
    "`--hidden` opts out",
):
    assert needle in doc, f"missing S9 phrase: {needle}"
'
check_py "hc-dispatch.md documents herdr.tab split behavior and fallbacks (S9)" "$HC_DOC"

# S1: report-file turn-end worker question channel
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "status: interaction_required",
    "question:",
    "interactive ask tools",
    "hc send <terminal>",
    "fresh per-turn `report_file`",
    "hc wait <terminal> --json",
):
    assert needle in doc, f"missing S1 phrase: {needle}"
'
check_py "hc-dispatch.md documents turn-end report_file worker questions (S1)" "$HC_DOC"

# S2: Blocked prompts section, hc keys, no --force, escalation.md pointer and word cap
CHECK_CODE='
import sys
hc_doc = open(sys.argv[1], encoding="utf-8").read()
esc_doc = open(sys.argv[2], encoding="utf-8").read()
assert "## Blocked prompts and questions" in hc_doc, "missing ## Blocked prompts and questions"
for needle in (
    "hc read <terminal> --lines 80",
    "The main session settles",
    "Goes to the person",
    "hc keys <terminal>",
    "never `hc send --force`",
    "always-allow",
    "Record every answered prompt",
):
    assert needle in hc_doc, f"missing S2 phrase in hc-dispatch.md: {needle}"
assert "In Orca," in esc_doc and "hc-dispatch.md" in esc_doc, "escalation.md missing Orca scope + hc-dispatch.md pointer"
words = len(esc_doc.split())
assert words <= 552, f"escalation.md exceeds 552 word cap: {words}"
'
check_py "hc-dispatch.md and escalation.md document hc keys prompt handling within word cap (S2)" "$HC_DOC" "$ESC_DOC"

# S3: 2 consecutive 180s timeout stall bound + hc interrupt + correction bounds
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "2 consecutive 180s `timeout` check-ins",
    "hc interrupt <terminal>",
    "correction bounds",
):
    assert needle in doc, f"missing S3 phrase: {needle}"
'
check_py "hc-dispatch.md documents 2-check-in stall bound and hc interrupt (S3)" "$HC_DOC"

# S7: agy transient blocked (auth) noise
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "blocked (auth)",
    "google-antigravity/antigravity-cli#2227",
    "Never escalate it",
):
    assert needle in doc, f"missing S7 phrase: {needle}"
'
check_py "hc-dispatch.md documents agy transient blocked (auth) noise (S7)" "$HC_DOC"

# Preservation: existing hc-dispatch.md working rules remain intact
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "one wait per tool call",
    "reason: \"message\"",
    "turn == 0",
    "hc read <terminal> --lines 100",
    "worker_done",
    "hc_worker.py release",
    "--no-daemon",
    "bypass the terminal sandbox",
    "Remote `--on` and Windows `hc` workers are not covered here",
):
    assert needle in doc, f"missing preserved rule: {needle}"
assert "single sequential worker" not in doc, "obsolete sequential-only limit text still present"
'
check_py "hc-dispatch.md preserves all existing working rules" "$HC_DOC"

# Pre-check before hc keys and visible-pane residual race in Limits
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
blocked_sec = doc.split("## Blocked prompts and questions", 1)[1].split("## ", 1)[0]
limits_sec = doc.split("## Limits", 1)[1]
for needle in ("hc get <terminal> --json", "blocked", "turn", "status_ms", "hc keys", "abort"):
    assert needle in blocked_sec, f"missing pre-check phrase in Blocked prompts and questions: {needle}"
for needle in ("hc keys", "prompt ID", "visible pane", "residual race"):
    assert needle in limits_sec, f"missing visible-pane race phrase in Limits: {needle}"
'
check_py "hc-dispatch.md documents hc get pre-check before hc keys and visible-pane race" "$HC_DOC"

# Parallel batch, hc wait --children any, and parallel writer union verification
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "hc_worker.py batch",
    "--manifest",
    "disjoint writer",
    "Git repo root",
    "hc wait --children any --json",
    "children",
    "report_file",
    "git diff --name-only",
    "union",
    "after the batch completes",
):
    assert needle in doc, f"missing parallel batch phrase: {needle}"
'
check_py "hc-dispatch.md documents parallel batch, children wait, and writer surface union checks" "$HC_DOC"

# Dependent units inline gating in feature document
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "after T#",
    "## Tasks",
    "Route",
    "done",
    "blocked (depends on T#)",
):
    assert needle in doc, f"missing dependent units phrase: {needle}"
'
check_py "hc-dispatch.md documents inline after-dependency gating in feature doc Tasks" "$HC_DOC"

# 4-pane tab layout cap and shared overflow tabs
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
for needle in (
    "4 panes",
    "--max-tab-panes",
    "ODD_FLOW_HC_MAX_TAB_PANES",
    "odd-workers-<parent>-<k>",
):
    assert needle in doc, f"missing layout cap phrase: {needle}"
'
check_py "hc-dispatch.md documents 4-pane cap and overflow tabs" "$HC_DOC"

# Follow-ups: status null at turn == 0, bounded agy auth noise, orphan cleanup, restored qualifiers, and word cap
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
launch_sec = doc.split("## Launch workers", 1)[1].split("\n## ", 1)[0]
wait_sec = doc.split("## Wait for completion", 1)[1].split("\n## ", 1)[0]
blocked_sec = doc.split("## Blocked prompts and questions", 1)[1].split("\n## ", 1)[0]
collect_sec = doc.split("## Collect report and verify", 1)[1].split("\n## ", 1)[0]
release_sec = doc.split("## Release and cleanup", 1)[1].split("\n## ", 1)[0]
assert "status: null" in doc and "turn == 0" in doc, "missing status: null at turn == 0 handling"
assert "right after launch" in wait_sec, "missing turn == 0 right after launch qualifier"
assert "stop and report error" in launch_sec, "missing resolve stop and report error qualifier"
assert "pass `--role <role>` for `review-*`" in launch_sec, "missing launch --role <role> for review-* guidance"
assert "`role`" in launch_sec and "review-*" in launch_sec, "missing manifest role for review-* note"
assert "screen/turn/report progress" in wait_sec, "missing timeout screen/turn/report progress qualifier"
assert "stop once" in wait_sec and "hc interrupt" in wait_sec, "missing stop once / hc interrupt qualifier"
for needle in (
    "right before `hc keys`",
    "exact prompt",
    "exact on-screen allow-once key(s)",
    "always-allow/persist",
    "exact on-screen deny/cancel key(s)",
    "if guidance is needed once idle",
    "2 consecutive hits",
    "per terminal",
    "real auth",
):
    assert needle in blocked_sec, f"missing blocked-prompts qualifier: {needle}"
assert "within a worker'\''s bound" in collect_sec, "missing corrections within a workers bound qualifier"
for needle in ("hc ls --all", "parent", "$HC_TERMINAL_ID", "hc_worker.py release", "before retrying", "never kill or remove non-children"):
    assert needle in release_sec, f"missing release/cleanup phrase: {needle}"
words = len(doc.split())
assert words <= 850, f"hc-dispatch.md exceeds 850 word cap: {words}"
'
check_py "hc-dispatch.md documents status null turn 0, bounded auth noise, orphan cleanup, restored qualifiers, and <= 850 word cap" "$HC_DOC"

# 19e. herdr-app right-then-down placement in active parent tab + fallback
"$PYEXE" -I - "$T/manifests" "$T/specs" <<'PY'
import json, os, sys
mdir, sdir = sys.argv[1], sys.argv[2]
spec = os.path.join(sdir, "explore.md")
with open(os.path.join(mdir, "four-explore.json"), "w", encoding="utf-8") as fh:
    json.dump([{"spec_file": spec, "name": f"b4-{i}"} for i in range(1, 5)], fh)
PY

# 19e-1: Single launch in active parent tab (parent alone) -> right of t37, restore p-orig
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="delayed-subagent" herdr_app_ls_ready_at="3" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ha-1" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["terminal"] == "t99" and data["visible"] is True, data
assert data["space"] == "space-alpha" and data["tab"] == "tab-9", data
assert "layout_warning" not in data, data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
rc = [c for c in hc_calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "--label" not in hc_part, hc_part
assert [c for c in hc_calls if c[0] == "label"] == [], hc_calls
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ha_calls == [
    ["status"],
    ["ls"],
    ["ls"],
    ["ls"],
    ["status"],
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["status"],
    ["do", "pane.focus", "--pane", "p-orig"],
], ha_calls
'
check_py "herdr-app single launch (parent alone) polls ls, places right of t37, restores p-orig" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# 19e-2: Single launch with existing worker t50 in parent tab -> down below t50, restore p-orig
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="with-worker" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ha-2" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert "layout_warning" not in data, data
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ["do", "pane.focus", "--terminal", "t50"] in ha_calls, ha_calls
assert ["do", "terminal.keep", "--terminal", "t99", "--place", "down"] in ha_calls, ha_calls
assert ha_calls[-1] == ["do", "pane.focus", "--pane", "p-orig"], ha_calls
'
check_py "herdr-app single launch with existing worker t50 places down of t50 and restores p-orig" "$ec" "$out" "$T/herdr-app.log"

# 19e-3: Batch of 3 in active parent tab -> w1 right of t37, w2 down of t99, w3 down of t100, restore after each
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="with-subagent" \
  run_hc batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9", "tab-9", "tab-9"], data
assert all(w["visible"] is True and "layout_warning" not in w for w in data["workers"]), data["workers"]
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
for rc in [c for c in hc_calls if c[0] == "run"]:
    assert "--label" not in rc[:rc.index("--")], rc
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
do_calls = [c for c in ha_calls if c[0] == "do"]
assert do_calls == [
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t99"],
    ["do", "terminal.keep", "--terminal", "t100", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t100"],
    ["do", "terminal.keep", "--terminal", "t101", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
], do_calls
'
check_py "herdr-app batch of 3 places right then down then down and restores p-orig after each" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# 19e-4: Batch of 4 in active parent tab -> first 3 via herdr-app, 4th overflows via hc label with zero herdr-app calls
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="with-subagent" \
  run_hc batch --manifest "$T/manifests/four-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9", "tab-9", "tab-9", "odd-workers-t37-1"], data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
run_calls = [c for c in hc_calls if c[0] == "run"]
assert len(run_calls) == 4, run_calls
for rc in run_calls[:3]:
    assert "--label" not in rc[:rc.index("--")], rc
assert run_calls[3][:run_calls[3].index("--")][-4:] == [
    "--label", "herdr.space=space-alpha", "--label", "herdr.tab=odd-workers-t37-1",
], run_calls[3]
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
keep_terms = [c[3] for c in ha_calls if c[:2] == ["do", "terminal.keep"]]
assert keep_terms == ["t99", "t100", "t101"], keep_terms
'
check_py "herdr-app batch of 4 places 3 in parent_tab and overflows 4th via hc label without herdr-app" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# 19e-5: Transient "no running terminal" retry succeeds within deadline and restores p-orig
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="with-subagent" herdr_app_keep_mode="retry-once" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ha-retry" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert "layout_warning" not in data, data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
assert [c for c in hc_calls if c[0] == "label"] == [], hc_calls
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
do_calls = [c for c in ha_calls if c[0] == "do"]
assert do_calls == [
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["do", "pane.focus", "--pane", "p-orig"],
], do_calls
'
check_py "herdr-app retries transient no running terminal and restores p-orig" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# User switches tabs during retryable "no running terminal" error -> skips p-orig focus restore and falls back via hc label
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="switch-after-2" herdr_app_ls_mode="with-subagent" herdr_app_keep_mode="retry-once" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ha-retry-switch" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] == "tab-9", data
assert "layout_warning" not in data, data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
assert ["label", "--json", "--", "t99", "herdr.space=space-alpha", "herdr.tab=tab-9"] in hc_calls, hc_calls
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
do_calls = [c for c in ha_calls if c[0] == "do"]
assert ["do", "pane.focus", "--pane", "p-orig"] not in do_calls, do_calls
assert do_calls == [
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
], do_calls
'
check_py "herdr-app skips p-orig restore and falls back via hc label when user switches tab during retryable error" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# 19e-6: Persistent no running terminal timeout and keep error fall back to hc label with layout_warning and restore p-orig
for kmode in "no-running-always" "error"; do
  out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
    hc_get_mode="space" herdr_app_status_mode="ok" herdr_app_ls_mode="with-subagent" herdr_app_keep_mode="$kmode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "ha-$kmode" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] == "tab-9", data
assert data.get("layout_warning"), data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
assert ["label", "--json", "--", "t99", "herdr.space=space-alpha", "herdr.tab=tab-9"] in hc_calls, hc_calls
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ha_calls[-1] == ["do", "pane.focus", "--pane", "p-orig"], ha_calls
'
  check_py "herdr-app $kmode falls back to hc label with layout_warning and restores p-orig" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"
done

# 19e-7: Precondition fallbacks (other-tab, other-space, null-pane, status fail, ls no-parent) -> direct hc label, zero pane.focus/terminal.keep
for pre_case in \
  "other-tab|parent-only|0" \
  "other-space|parent-only|0" \
  "null-pane|parent-only|0" \
  "empty-pane|parent-only|0" \
  "fail|parent-only|0" \
  "bad-json|parent-only|0" \
  "ok|no-parent|0" \
  "ok|fail|0"; do
  IFS='|' read -r smode lmode _ <<<"$pre_case"
  out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
    hc_get_mode="space" herdr_app_status_mode="$smode" herdr_app_ls_mode="$lmode" \
    run_hc launch --spec-file "$T/specs/explore.md" --name "pre-fb" --cwd "$T/work" --json)
  ec=$?
  CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] == "tab-9", data
assert "layout_warning" not in data, data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
rc = [c for c in hc_calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "herdr.space=space-alpha" in hc_part and "herdr.tab=tab-9" in hc_part, hc_part
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ha_calls and ha_calls[0] == ["status"], ha_calls
assert [c for c in ha_calls if c[0] == "do"] == [], ha_calls
'
  check_py "herdr-app precondition ($smode / $lmode) falls back cleanly to hc run labels" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"
done

# User switches away mid-wait -> aborts without pane.focus/terminal.keep, falls back via hc label with no layout_warning
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="switch-after-1" herdr_app_ls_mode="with-subagent" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "mid-switch" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, hc_log, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and data["space"] == "space-alpha" and data["tab"] == "tab-9", data
assert "layout_warning" not in data, data
hc_calls = [json.loads(line) for line in open(hc_log, encoding="utf-8") if line.strip()]
assert ["label", "--json", "--", "t99", "herdr.space=space-alpha", "herdr.tab=tab-9"] in hc_calls, hc_calls
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert [c for c in ha_calls if c[0] == "do"] == [], ha_calls
'
check_py "herdr-app user switching tab mid-wait falls back to hc label without stealing focus or warning" "$ec" "$out" "$T/hc.log" "$T/herdr-app.log"

# --hidden and space-no-tab never invoke herdr-app
for mode in "space" "space-no-tab"; do
  if [[ "$mode" == "space" ]]; then
    out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
      hc_get_mode="$mode" herdr_app_status_mode="ok" \
      run_hc launch --spec-file "$T/specs/explore.md" --name "no-ha-$mode" --cwd "$T/work" --hidden --json)
  else
    out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
      hc_get_mode="$mode" herdr_app_status_mode="ok" \
      run_hc launch --spec-file "$T/specs/explore.md" --name "no-ha-$mode" --cwd "$T/work" --json)
  fi
  ec=$?
  CHECK_CODE='
import json, sys
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ha_calls == [], ha_calls
'
  check_py "non-parent-tab mode ($mode) makes zero herdr-app calls" "$ec" "$out" "$T/herdr-app.log"
done

# Unset HERDR_APP_CLI_COMMAND falls back to PATH lookup (finds mock herdr-app when in PATH, omits when missing)
: >"$T/hc.log"
: >"$T/herdr-app.log"
out=$(env -i HOME="$T/home" USERPROFILE="$T/home" PATH="$T/hc-bin:$PATH" TMPDIR="$T/tmp" TEMP="$T/tmp" TMP="$T/tmp" \
  ODD_FLOW_HOME="$T/odd" ANTIGRAVITY_CONVERSATION_ID="conv-test" HC_PYEXE="$PYEXE" \
  HC_LOG="$T/hc.log" HERDR_APP_LOG="$T/herdr-app.log" HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" \
  HC_GET_MODE="space" HERDR_APP_STATUS_MODE="ok" HERDR_APP_LS_MODE="with-subagent" \
  "$PYEXE" -I "$W" launch --spec-file "$T/specs/explore.md" --name "path-ha" --cwd "$T/work" --json 2>&1)
ec=$?
CHECK_CODE='
import json, sys
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert any(c[:2] == ["do", "terminal.keep"] for c in ha_calls), ha_calls
'
check_py "unset HERDR_APP_CLI_COMMAND discovers herdr-app on PATH" "$ec" "$out" "$T/herdr-app.log"

# 19e-8: Doc contract for herdr-app right-then-down stacking, fallback, and focus flash in Limits
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
launch_sec = doc.split("## Launch workers", 1)[1].split("\n## ", 1)[0]
limits_sec = doc.split("## Limits", 1)[1]
for needle in ("right then down", "herdr-app", "falling back to `hc` labels"):
    assert needle in launch_sec, f"missing herdr-app launch phrase: {needle}"
for needle in ("herdr-app", "right-then-down", "focus"):
    assert needle in limits_sec, f"missing focus flash phrase in Limits: {needle}"
words = len(doc.split())
assert words <= 850, f"hc-dispatch.md exceeds 850 word cap: {words}"
'
check_py "hc-dispatch.md documents herdr-app right-then-down stacking, hc label fallback, and focus flash within 850 words" "$HC_DOC"

# 19e-9: Doc contract for reason: "message" non-idle re-wait rule in ## Wait for completion
CHECK_CODE='
import sys
doc = open(sys.argv[1], encoding="utf-8").read()
wait_sec = doc.split("## Wait for completion", 1)[1].split("\n## ", 1)[0]
msg_line = next((line for line in wait_sec.splitlines() if "reason: \"message\"" in line), "")
assert msg_line, "missing reason: \"message\" rule in ## Wait for completion"
for needle in (
    "end only the shell tool call",
    "never end your turn idle while workers remain active",
    "unless waiting on the person",
    "report_file",
    "hc get <terminal> --json",
    "fresh `hc wait`",
):
    assert needle in msg_line, f"missing reason:message rule phrase: {needle}"
words = len(doc.split())
assert words <= 850, f"hc-dispatch.md exceeds 850 word cap: {words}"
'
check_py "hc-dispatch.md forbids ending turn idle on reason:message and requires report/hc get check + fresh hc wait" "$HC_DOC"

# 19e-10: Pending terminal.keep polls status until new pane appears before restoring p-orig
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="pending-settle" herdr_app_ls_mode="with-subagent" herdr_app_keep_mode="pending" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "ha-pending" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert data["visible"] is True and "layout_warning" not in data, data
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
assert ha_calls == [
    ["status"],
    ["ls"],
    ["ls"],
    ["status"],
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["status"],
    ["status"],
    ["status"],
    ["do", "pane.focus", "--pane", "p-orig"],
], ha_calls
'
check_py "herdr-app pending terminal.keep polls status until new pane before restoring p-orig" "$ec" "$out" "$T/herdr-app.log"

# 19e-11: Batch of 3 with pending terminal.keep and status reflecting newly-kept pane restores p-orig for all 3
out=$(override_hc_cli="$hc_cli" override_herdr_app_cli="$herdr_app_cli" override_tid="t37" \
  hc_get_mode="space" herdr_app_status_mode="pending-batch" herdr_app_ls_mode="with-subagent" herdr_app_keep_mode="pending-batch" \
  run_hc batch --manifest "$T/manifests/three-explore.json" --cwd "$T/work" --json)
ec=$?
CHECK_CODE='
import json, sys
ec, out, ha_log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
assert ec == 0, f"ec={ec} out={out}"
data = json.loads(out)
assert [w["tab"] for w in data["workers"]] == ["tab-9", "tab-9", "tab-9"], data
assert all(w["visible"] is True and "layout_warning" not in w for w in data["workers"]), data["workers"]
ha_calls = [json.loads(line) for line in open(ha_log, encoding="utf-8") if line.strip()]
do_calls = [c for c in ha_calls if c[0] == "do"]
assert do_calls == [
    ["do", "pane.focus", "--terminal", "t37"],
    ["do", "terminal.keep", "--terminal", "t99", "--place", "right"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t99"],
    ["do", "terminal.keep", "--terminal", "t100", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
    ["do", "pane.focus", "--terminal", "t100"],
    ["do", "terminal.keep", "--terminal", "t101", "--place", "down"],
    ["do", "pane.focus", "--pane", "p-orig"],
], do_calls
keep_indices = [i for i, c in enumerate(ha_calls) if c[:2] == ["do", "terminal.keep"]]
restore_indices = [i for i, c in enumerate(ha_calls) if c == ["do", "pane.focus", "--pane", "p-orig"]]
assert len(keep_indices) == 3 and len(restore_indices) == 3, ha_calls
for ki, ri in zip(keep_indices, restore_indices):
    assert ha_calls[ki + 1:ri] == [["status"], ["status"], ["status"]], (ki, ri, ha_calls[ki:ri + 1])
'
check_py "herdr-app batch of 3 with pending terminal.keep restores p-orig for all 3 workers" "$ec" "$out" "$T/herdr-app.log"

echo "passed=$pass failed=$fail scratch=$T"
[ "$fail" -eq 0 ]
