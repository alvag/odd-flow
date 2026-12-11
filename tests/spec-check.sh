#!/usr/bin/env bash
# Check spec.py build and pane.py open --spec-file without touching real Orca terminals.
set -u
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA ORCA_CLI_COMMAND PYTHONUTF8

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P) || exit 1
SPEC_SCRIPT="$ROOT/skills/odd-flow/scripts/spec.py"
PANE_SCRIPT="$ROOT/skills/odd-flow/scripts/pane.py"
SURFACE_SCRIPT="$ROOT/skills/odd-flow/scripts/surface.py"
ROLES_DIR="$ROOT/skills/odd-flow/assets/roles"

T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT

windows=; [[ "$(python3 -I -c 'import sys; print(sys.platform)')" == win32 ]] && windows=1
pass=0; fail=0

# Worker token directories reject access lists inherited from a shared %TEMP%.
if [[ -n "$windows" ]]; then
  sys32=$(cygpath -S)
  sid=$(MSYS2_ARG_CONV_EXCL='*' "$sys32/whoami.exe" /user /fo csv /nh | sed 's/.*,"\(.*\)"/\1/' | tr -d '\r')
  MSYS2_ARG_CONV_EXCL='*' "$sys32/icacls.exe" "$(cygpath -w "$T")" /inheritance:r /grant:r \
    '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*$sid:(OI)(CI)F" >/dev/null || exit 1
fi

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

ko() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

check_nz() {
  local label=$1 ec=$2 out=$3 needle=$4
  if [[ "$ec" -ne 0 && "$out" == *"$needle"* ]]; then
    ok "$label"
  else
    ko "$label" "want non-zero and '$needle', got exit $ec: $out"
  fi
}

# --- Fake orca on PATH ---
mkdir -p "$T/bin"
cat >"$T/bin/orca" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$ORCA_CALLS"
if [ "${ORCA_FORBID:-0}" = 1 ]; then
  echo "orca must not be called" >&2
  exit 99
fi
case "$1 $2" in
  "terminal list")
    echo '{"ok":true,"result":{"visualLayouts":[{"root":{"type":"terminal","handle":"term_parent"}}]}}'
    ;;
  "terminal split")
    echo '{"ok":true,"result":{"split":{"handle":"term_new"}}}'
    ;;
  "terminal set-pane-title")
    echo '{"ok":true}'
    ;;
  *)
    exit 98
    ;;
esac
SH
chmod +x "$T/bin/orca"
orca_cli="$T/bin/orca"
if [[ -n "$windows" ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/bin/orca")" >"$T/bin/orca.cmd"
  orca_cli="$T/bin/orca.cmd"
fi

cat >"$T/profiles.json" <<'JSON'
{
  "default": "test",
  "profiles": {
    "test": {
      "write": {"agent": "claude", "model": "claude-sonnet-5-5", "effort": "medium"},
      "explore": {"agent": "antigravity", "model": "gemini-4", "effort": "low"},
      "verify": {"agent": "claude"},
      "review": {"agent": "claude", "model": "claude-sonnet-5-5", "effort": "medium"},
      "review-second": {"agent": "codex", "model": "gpt-6.2-astra", "effort": "high"},
      "review-risk": {"agent": "antigravity", "model": "gemini-4", "effort": "high"}
    }
  }
}
JSON

# --- 1. spec.py build happy paths ---
utf8_body="$T/body-utf8.md"
cat >"$utf8_body" <<'MD'
## Task

Check UTF-8 round trip: café, naïve, — em-dash, ⏰ clock, 日本語.

## Allowed edit surfaces

src/café.py
MD

for role in explore write verify review refute advise; do
  out_spec="$T/out-$role.md"
  out=$(python3 -I "$SPEC_SCRIPT" build --role "$role" --body "$utf8_body" --out "$out_spec" 2>&1)
  ec=$?
  if [[ "$ec" -ne 0 || ! -f "$out_spec" ]]; then
    ko "spec.py build $role succeeds" "exit=$ec out=$out"
    continue
  fi
  verify_res=$(python3 -I - "$out_spec" "$ROLES_DIR/$role.md" "$utf8_body" "$role" <<'PY'
import sys
from pathlib import Path

spec_text = Path(sys.argv[1]).read_text(encoding="utf-8")
role_text = Path(sys.argv[2]).read_text(encoding="utf-8")
body_text = Path(sys.argv[3]).read_text(encoding="utf-8")
role = sys.argv[4]

lines = spec_text.splitlines()
if not lines or lines[0] != f"# Role: {role}":
    sys.exit(f"first line was {lines[0]!r}")
if role_text.strip() not in spec_text:
    sys.exit("role file body missing")
if body_text.strip() not in spec_text:
    sys.exit("body content missing")
if spec_text.index(role_text.strip()) >= spec_text.index(body_text.strip()):
    sys.exit("role body did not precede body content")
if "café, naïve, — em-dash, ⏰ clock, 日本語" not in spec_text:
    sys.exit("UTF-8 body round trip failed")
PY
  )
  if [[ $? -eq 0 ]]; then
    ok "spec.py build $role header, role body, UTF-8 body order"
  else
    ko "spec.py build $role header, role body, UTF-8 body order" "$verify_res"
  fi
done

surface_out=$(python3 -I "$SURFACE_SCRIPT" check "$T/out-write.md" 2>&1)
if [[ $? -eq 0 ]]; then
  ok "spec.py build write output passes surface.py check"
else
  ko "spec.py build write output passes surface.py check" "$surface_out"
fi

# --- Opt-in worker token ---
printf '## Task\n\nEdit it.\n\n## Allowed edit surfaces\n\nsrc/a.py\n' >"$T/token-body.md"
build_spec() {
  local state=$1 out_spec=$2
  shift 2
  (cd "$T" && ODD_FLOW_STATE_DIR="$state" python3 -I "$SPEC_SCRIPT" build --role write \
    --body "$T/token-body.md" --out "$out_spec" "$@" 2>&1)
}

out=$(build_spec "$T/state-plain" "$T/plain.md")
ec=$?
{ printf '# Role: write\n\n'; tr -d '\r' <"$ROLES_DIR/write.md"; printf '\n'; cat "$T/token-body.md"; } >"$T/plain-expected.md"
if [[ "$ec" -eq 0 && ! -e "$T/state-plain" ]] && cmp -s "$T/plain-expected.md" "$T/plain.md"; then
  ok "spec.py without --worker-token keeps its output and issues nothing"
else
  ko "spec.py without --worker-token keeps its output and issues nothing" "exit=$ec out=$out"
fi

out=$(build_spec "$T/state-token" "$T/tokened.md" --worker-token)
ec=$?
token_res=$(python3 -I - "$T/tokened.md" "$T/plain.md" "$T/state-token/worker-tokens" 2>&1 <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import time

tokened, plain = (Path(name).read_bytes().decode("utf-8") for name in sys.argv[1:3])
tokens = Path(sys.argv[3])
header = "# Role: write\n\n"
match = re.match(header + r"odd-flow-worker: write ([0-9a-f]{32})\n\n", tokened)
assert match, tokened[:120]
assert header + tokened[match.end():] == plain, "the marker is not the only difference"
record, = tokens.iterdir()
assert record.name == hashlib.sha256(match.group(1).encode("ascii")).hexdigest(), record.name
data = json.loads(record.read_text(encoding="utf-8"))
assert set(data) == {"role", "issuedAt"} and data["role"] == "write", data
assert type(data["issuedAt"]) is int and 0 <= time.time() * 1000 - data["issuedAt"] < 60_000, data
if os.name != "nt":
    assert stat.S_IMODE(record.stat().st_mode) == 0o600
    assert stat.S_IMODE(tokens.stat().st_mode) == 0o700
PY
)
if [[ $? -eq 0 && "$ec" -eq 0 ]]; then
  ok "spec.py --worker-token adds the marker after the role line and records its token"
else
  ko "spec.py --worker-token adds the marker after the role line and records its token" "exit=$ec out=$out $token_res"
fi

mkdir -p "$T/unwritable/out-dir"
out=$(build_spec "$T/state-unwritable" "$T/unwritable/out-dir" --worker-token)
ec=$?
check_nz "spec.py --worker-token refuses a directory as --out with a reason" "$ec" "$out" "cannot write spec file"
left=$(find "$T/state-unwritable/worker-tokens" "$T/unwritable" -mindepth 1 ! -path "$T/unwritable/out-dir")
if [[ -d "$T/unwritable/out-dir" && -z "$left" ]]; then
  ok "spec.py --worker-token leaves no token record or partial spec when the write fails"
else
  ko "spec.py --worker-token leaves no token record or partial spec when the write fails" "$left"
fi

check_token_refused() {
  local label=$1 state=$2 needle=$3 out ec
  rm -f "$T/refused.md"
  out=$(build_spec "$state" "$T/refused.md" --worker-token)
  ec=$?
  check_nz "spec.py --worker-token refuses $label with a reason" "$ec" "$out" "$needle"
  if [[ ! -e "$T/refused.md" && -z "$(find "$T" -path "$T/state-token" -prune -o -path '*worker-tokens/*' -print)" ]]; then
    ok "spec.py --worker-token writes no spec or record for $label"
  else
    ko "spec.py --worker-token writes no spec or record for $label" "file created"
  fi
}
check_token_refused "a relative state directory" relative-state "must be an absolute path"
if [[ -n "$windows" ]]; then
  echo "SKIP spec.py --worker-token file mode, directory mode and symlink checks: POSIX only"
else
  file_mode() { python3 -I -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }
  check_mode() {
    local label=$1 want=$2 file=$3 out ec
    shift 3
    out=$(umask 022; build_spec "$T/state-token" "$file" "$@")
    ec=$?
    if [[ "$ec" -eq 0 && "$(file_mode "$file")" == "$want" ]] && grep -q '^# Role: write$' "$file"; then
      ok "$label"
    else
      ko "$label" "exit=$ec mode=$(file_mode "$file") out=$out"
    fi
  }
  echo old >"$T/mode-wide.md"
  echo old >"$T/mode-kept.md"
  chmod 666 "$T/mode-wide.md" "$T/mode-kept.md"
  check_mode "spec.py --worker-token creates an owner-only spec" 0o600 "$T/mode-new.md" --worker-token
  check_mode "spec.py --worker-token makes an existing spec owner-only" 0o600 "$T/mode-wide.md" --worker-token
  check_mode "spec.py without --worker-token creates a spec with the default mode" 0o644 "$T/mode-default.md"
  check_mode "spec.py without --worker-token keeps the mode of an existing spec" 0o666 "$T/mode-kept.md"
  mkdir -p "$T/state-loose/worker-tokens" "$T/state-link" "$T/link-target"
  chmod 755 "$T/state-loose/worker-tokens"
  chmod 700 "$T/link-target"
  ln -s "$T/link-target" "$T/state-link/worker-tokens"
  check_token_refused "a loose token directory" "$T/state-loose" "mode 0700"
  check_token_refused "a symlinked token directory" "$T/state-link" "real directory"
  if [[ -z "$(ls -A "$T/link-target")" ]]; then
    ok "spec.py --worker-token writes nothing through the symlink"
  else
    ko "spec.py --worker-token writes nothing through the symlink" "$(ls -A "$T/link-target")"
  fi
fi

# --- 2. spec.py build failure cases ---
for bad_role in unknown review-risk ../write ""; do
  rm -f "$T/bad-role.md"
  out=$(python3 -I "$SPEC_SCRIPT" build --role "$bad_role" --body "$utf8_body" --out "$T/bad-role.md" 2>&1)
  ec=$?
  if [[ "$ec" -ne 0 && "$out" == *"odd-flow:"* && ! -e "$T/bad-role.md" ]]; then
    ok "spec.py rejects unknown role '$bad_role' without writing --out"
  else
    ko "spec.py rejects unknown role '$bad_role' without writing --out" "exit=$ec exists=$(test -e "$T/bad-role.md" && echo yes || echo no) out=$out"
  fi
done

rm -f "$T/missing-body-out.md"
out=$(python3 -I "$SPEC_SCRIPT" build --role write --body "$T/does-not-exist.md" --out "$T/missing-body-out.md" 2>&1)
ec=$?
check_nz "spec.py fails on missing body file" "$ec" "$out" "does-not-exist.md"
[[ ! -e "$T/missing-body-out.md" ]] && ok "spec.py does not write --out on missing body" || ko "spec.py does not write --out on missing body" "file created"

mkdir -p "$T/dir-body"
out=$(python3 -I "$SPEC_SCRIPT" build --role write --body "$T/dir-body" --out "$T/dir-body-out.md" 2>&1)
ec=$?
check_nz "spec.py fails on unreadable directory body" "$ec" "$out" "odd-flow:"
[[ ! -e "$T/dir-body-out.md" ]] && ok "spec.py does not write --out on directory body" || ko "spec.py does not write --out on directory body" "file created"

printf '\xff\xfeinvalid utf8\n' >"$T/bad-utf8.md"
out=$(python3 -I "$SPEC_SCRIPT" build --role write --body "$T/bad-utf8.md" --out "$T/bad-utf8-out.md" 2>&1)
ec=$?
check_nz "spec.py fails on non-UTF-8 body" "$ec" "$out" "odd-flow:"

printf '\n\n# Role: write\n\n## Task\nAlready has header.\n' >"$T/with-header.md"
out=$(python3 -I "$SPEC_SCRIPT" build --role write --body "$T/with-header.md" --out "$T/with-header-out.md" 2>&1)
ec=$?
check_nz "spec.py rejects body starting with # Role:" "$ec" "$out" "# Role:"
[[ ! -e "$T/with-header-out.md" ]] && ok "spec.py does not write --out when body has # Role:" || ko "spec.py does not write --out when body has # Role:" "file created"

# --- 3. pane.py open --spec-file ---
run_pane() {
  env -i HOME="$T" USERPROFILE="$T" PATH="$T/bin:$PATH" TMPDIR="$T" TEMP="$T" TMP="$T" \
    ODD_FLOW_HOME="$T" ORCA_TERMINAL_HANDLE="term_parent" \
    ORCA_CLI_COMMAND="$orca_cli" ORCA_CALLS="$T/orca.calls" ORCA_FORBID="${ORCA_FORBID:-0}" \
    python3 -I "$PANE_SCRIPT" open "$@" 2>&1
}

rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --spec-file "$T/out-explore.md" --title "T1 explore: check" --cols 200 --json)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *'"role": "explore"'* && "$out" == *'"agent": "antigravity"'* && "$out" == *'"model": "gemini-4"'* && "$out" == *'"effort": "low"'* && "$out" == *'"placement": "split-right"'* ]]; then
  ok "pane.py open --spec-file resolves role, agent, model and effort from spec header"
else
  ko "pane.py open --spec-file resolves role, agent, model and effort from spec header" "exit=$ec out=$out"
fi

# Text output with --spec-file
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --spec-file "$T/out-explore.md" --title "T1 explore: check" --cols 200)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *"explore -> antigravity / gemini-4 / effort low"* ]]; then
  ok "pane.py open --spec-file text output appends resolved role notice"
else
  ko "pane.py open --spec-file text output appends resolved role notice" "exit=$ec out=$out"
fi

# Matching --role and --spec-file agree and succeed
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --role explore --spec-file "$T/out-explore.md" --title "T1 explore: check" --cols 200 --json)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *'"role": "explore"'* ]]; then
  ok "pane.py open accepts matching --role and --spec-file"
else
  ko "pane.py open accepts matching --role and --spec-file" "exit=$ec out=$out"
fi

# Review variants with a "# Role: review" spec resolve the variant's own agent/model/effort
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --spec-file "$T/out-review.md" --role review-second --title "T1 review-second" --cols 200 --json)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *'"role": "review-second"'* && "$out" == *'"agent": "codex"'* && "$out" == *'"model": "gpt-6.2-astra"'* && "$out" == *'"effort": "high"'* ]]; then
  ok "pane.py open --spec-file review spec with --role review-second resolves review-second"
else
  ko "pane.py open --spec-file review spec with --role review-second resolves review-second" "exit=$ec out=$out"
fi

rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --spec-file "$T/out-review.md" --role review-risk --title "T1 review-risk" --cols 200 --json)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *'"role": "review-risk"'* && "$out" == *'"agent": "antigravity"'* && "$out" == *'"model": "gemini-4"'* && "$out" == *'"effort": "high"'* ]]; then
  ok "pane.py open --spec-file review spec with --role review-risk resolves review-risk"
else
  ko "pane.py open --spec-file review spec with --role review-risk resolves review-risk" "exit=$ec out=$out"
fi

# Review spec with --role write fails before any Orca call
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/out-review.md" --role write --title "T1 review write mismatch" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on review spec with --role write" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call on review spec with --role write"
else
  ko "pane.py open makes no Orca call on review spec with --role write" "orca called: $(cat "$T/orca.calls")"
fi

# Unknown review-* variant or wrong base role with --spec-file fails before any Orca call
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/out-review.md" --role review-bogus --title "T1 review bogus" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on review spec with unknown variant" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call on unknown review variant"
else
  ko "pane.py open makes no Orca call on unknown review variant" "orca called: $(cat "$T/orca.calls")"
fi

rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/out-write.md" --role review-second --title "T1 write vs review-second" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on write spec with --role review-second" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call on write spec with --role review-second"
else
  ko "pane.py open makes no Orca call on write spec with --role review-second" "orca called: $(cat "$T/orca.calls")"
fi

# Preservation: --role alone still works unchanged
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=0 run_pane --role write --title "T1 write: check" --cols 200 --json)
ec=$?
if [[ "$ec" -eq 0 && "$out" == *'"role": "write"'* && "$out" == *'"agent": "claude"'* && "$out" == *'"model": "claude-sonnet-5-5"'* && "$out" == *'"effort": "medium"'* ]]; then
  ok "pane.py open --role preservation works unchanged"
else
  ko "pane.py open --role preservation works unchanged" "exit=$ec out=$out"
fi

# Failure before any Orca call: --role conflict with --spec-file
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --role verify --spec-file "$T/out-explore.md" --title "T1 conflict" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on --role vs --spec-file conflict" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call on --role conflict"
else
  ko "pane.py open makes no Orca call on --role conflict" "orca called: $(cat "$T/orca.calls")"
fi

# Failure before any Orca call: spec without a # Role: line
printf '## Task\nNo role header here.\n' >"$T/no-role.md"
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/no-role.md" --title "T1 missing role" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on spec without # Role: line" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call when spec has no role line"
else
  ko "pane.py open makes no Orca call when spec has no role line" "orca called: $(cat "$T/orca.calls")"
fi

# Failure before any Orca call: spec with # Role: not on first non-empty line
printf 'Hello\n# Role: write\n' >"$T/later-role.md"
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/later-role.md" --title "T1 later role" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero when # Role: is not first line" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call when # Role: is not first line"
else
  ko "pane.py open makes no Orca call when # Role: is not first line" "orca called: $(cat "$T/orca.calls")"
fi

# Failure before any Orca call: missing spec file
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/missing-spec.md" --title "T1 missing spec" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on missing --spec-file" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call when --spec-file is missing"
else
  ko "pane.py open makes no Orca call when --spec-file is missing" "orca called: $(cat "$T/orca.calls")"
fi

# Failure before any Orca call: spec with unknown role
printf '# Role: bogus\n\n## Task\nUnknown.\n' >"$T/unknown-role.md"
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --spec-file "$T/unknown-role.md" --title "T1 unknown role" --cols 200 --json)
ec=$?
check_nz "pane.py open exits non-zero on spec with unknown role" "$ec" "$out" "odd-flow:"
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call when spec has unknown role"
else
  ko "pane.py open makes no Orca call when spec has unknown role" "orca called: $(cat "$T/orca.calls")"
fi

# Failure before any Orca call: neither --role nor --spec-file
rm -f "$T/orca.calls"
out=$(ORCA_FORBID=1 run_pane --title "T1 neither" --cols 200 --json)
ec=$?
if [[ "$ec" -ne 0 ]]; then
  ok "pane.py open exits non-zero when neither --role nor --spec-file is given"
else
  ko "pane.py open exits non-zero when neither --role nor --spec-file is given" "exit=$ec out=$out"
fi
if [[ ! -s "$T/orca.calls" ]]; then
  ok "pane.py open makes no Orca call when role source is missing"
else
  ko "pane.py open makes no Orca call when role source is missing" "orca called: $(cat "$T/orca.calls")"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
