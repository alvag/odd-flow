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
    case "${HC_RUN_MODE:-ok}" in
      ok)
        printf '{"id":"t99","address":"t99","state":"running"}\n'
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
  *)
    echo "unexpected hc subcommand: $sub" >&2
    exit 99
    ;;
esac
SH
chmod +x "$T/hc-bin/hc"

hc_cli="$T/hc-bin/hc"
if [[ "$platform" == win32 ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/hc-bin/hc")" >"$T/hc-bin/hc.cmd"
  hc_cli=$(cygpath -w "$T/hc-bin/hc.cmd")
fi

pass=0
fail=0

run_hc() {
  : >"$T/hc.log"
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
    ${override_profile+ODD_PROFILE="$override_profile"} \
    ${override_hc_cli+HC_CLI_COMMAND="$override_hc_cli"} \
    ${override_tid+HC_TERMINAL_ID="$override_tid"} \
    ${hc_get_mode+HC_GET_MODE="$hc_get_mode"} \
    ${hc_run_mode+HC_RUN_MODE="$hc_run_mode"} \
    ${hc_kill_mode+HC_KILL_MODE="$hc_kill_mode"} \
    ${hc_rm_mode+HC_RM_MODE="$hc_rm_mode"} \
    "$PYEXE" -I "$W" "$@" 2>&1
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
rc = [c for c in calls if c[0] == "run"][0]
hc_part = rc[:rc.index("--")]
assert "--label" not in hc_part, hc_part
'
check_py "launch --hidden omits herdr.space and herdr.tab labels even when parent has both" "$ec" "$out" "$T/hc.log"

# 8. Text output without --json
out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="space" \
  run_hc launch --spec-file "$T/specs/explore.md" --name "txt-1" --cwd "$T/work")
ec=$?
assert_exit_and_contains "launch text output shows terminal and visible: yes" 0 "$ec" "terminal: t99 (name: txt-1, visible: yes)" "$out"
assert_exit_and_contains "launch text output shows report_file" 0 "$ec" "report_file: " "$out"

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
  assert_exit_and_contains "launch rejects invalid --name ($bad_name)" 2 "$ec" "odd-flow:" "$out"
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
  HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" \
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
  HC_CLI_COMMAND="$hc_cli" HC_TERMINAL_ID="t37" HC_GET_MODE="space" HC_RUN_MODE="timeout" \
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
assert_exit_and_contains "release text output reports terminal" 0 "$ec" "t99" "$out"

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

# 18. release: invalid terminal id exits 2; missing hc CLI exits 1
out=$(override_hc_cli="$hc_cli" run_hc release 'bad$tid' --json)
ec=$?
assert_exit_and_contains "release rejects invalid terminal id" 2 "$ec" "odd-flow:" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release invalid terminal id makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" run_hc release --json -- --all)
ec=$?
assert_exit_and_contains "release rejects leading-dash terminal id" 2 "$ec" "odd-flow:" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release leading-dash terminal id makes zero hc calls" "$T/hc.log"

out=$(override_path="$T/empty-path" override_tid="t37" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release fails when hc CLI is missing" 1 "$ec" "missing" "$out"

# 19. release: caller validation, self-release refusal, and child ownership enforcement (R1-003)
out=$(override_hc_cli="$hc_cli" run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects unset HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release unset HC_TERMINAL_ID makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid='bad$id' run_hc release t99 --json)
ec=$?
assert_exit_and_contains "release rejects malformed HC_TERMINAL_ID" 2 "$ec" "HC_TERMINAL_ID" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release malformed HC_TERMINAL_ID makes zero hc calls" "$T/hc.log"

out=$(override_hc_cli="$hc_cli" override_tid="t37" run_hc release t37 --json)
ec=$?
assert_exit_and_contains "release refuses releasing parent itself" 2 "$ec" "t37" "$out"
CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [], calls
'
check_py "release self-release makes zero hc calls" "$T/hc.log"

for get_case in "fail" "bad-json" "non-object" "no-address"; do
  out=$(override_hc_cli="$hc_cli" override_tid="t37" hc_get_mode="$get_case" \
    run_hc release t99 --json)
  ec=$?
  assert_exit_and_contains "release fails cleanly when hc get returns $get_case" 1 "$ec" "odd-flow:" "$out"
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
assert_exit_and_contains "release refuses parent alias resolved via hc get address" 2 "$ec" "t37" "$out"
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
  assert_exit_and_contains "release refuses non-child ($owner_case)" 2 "$ec" "not a child" "$out"
  CHECK_CODE='
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert calls == [["get", "--json", "--", "t99"]], calls
'
  check_py "release $owner_case makes zero kill/rm calls" "$T/hc.log"
done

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
    "single sequential worker",
):
    assert needle in doc, f"missing preserved rule: {needle}"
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

echo "passed=$pass failed=$fail scratch=$T"
[ "$fail" -eq 0 ]
