#!/usr/bin/env bash
# Behavioral checks for profile.py discover, save and default, against an isolated
# ODD_FLOW_HOME, a fake Orca CLI and a fake Codex models cache.
set -u
. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/sha256.sh"
P="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/scripts/profile.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
expect() { # name, expected substring, actual, expected exit, actual exit
  if [[ "$3" == *"$2"* && "$4" == "$5" ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  want exit $4 and: $2"; echo "  got  exit $5: $3"; fi
}
refute() { # name, unexpected substring, actual
  if [[ "$3" != *"$2"* ]]; then pass=$((pass+1)); echo "PASS $1";
  else fail=$((fail+1)); echo "FAIL $1"; echo "  did not want: $2"; echo "  got: $3"; fi
}
same() { # name, file, expected sha
  local got; got=$(sha256 2>/dev/null <"$2")
  if [[ "$got" == "$3" ]]; then pass=$((pass+1)); echo "PASS $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "  file changed: $2"; fi
}

mkdir -p "$T/bin" "$T/codex"
cat >"$T/bin/orca" <<'SH'
#!/bin/sh
if [ "$1 $2" = "agent models" ] && [ -n "${ORCA_FAKE_MODELS:-}" ]; then
  [ -n "${ORCA_FAKE_LOG:-}" ] && echo "$4" >>"$ORCA_FAKE_LOG"
  if [ -f "$ORCA_FAKE_MODELS/$4.json" ]; then
    [ -f "$ORCA_FAKE_MODELS/$4.sleep" ] && exec sleep "$(cat "$ORCA_FAKE_MODELS/$4.sleep")"
    cat "$ORCA_FAKE_MODELS/$4.json"
    [ -f "$ORCA_FAKE_MODELS/$4.rc" ] && exit "$(cat "$ORCA_FAKE_MODELS/$4.rc")"
    exit 0
  fi
fi
list=
for a in $(echo "${ORCA_FAKE_AGENTS:-claude,codex,pi}" | tr , ' '); do list="$list${list:+,}{\"id\":\"$a\"}"; done
printf '%s' "{\"ok\":true,\"result\":{\"agents\":[$list]}}"
SH
chmod +x "$T/bin/orca"
orca_cli=orca
if [[ "$(python3 -I -c 'import sys; print(sys.platform)')" == win32 ]]; then
  printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$(command -v sh)")" "$(cygpath -w "$T/bin/orca")" >"$T/bin/orca.cmd"
  orca_cli=$(cygpath -w "$T/bin/orca.cmd")
fi
printf '%s' '{"models":[{"slug":"gpt-a","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]},{"slug":"gpt-hidden","visibility":"hide","supported_reasoning_levels":[]}]}' >"$T/codex/models_cache.json"
run() { env -i HOME="$T" PATH="$T/bin:$PATH" ODD_FLOW_HOME="$T/home" CODEX_HOME="$T/codex" CLAUDE_CODE_SESSION_ID=s1 ORCA_CLI_COMMAND="$orca_cli" "$@" 2>&1; }

# discover
out=$(run python3 -I "$P" discover --json); ec=$?
expect "discover: lists Orca agents" '"id": "pi"' "$out" 0 $ec
expect "discover: codex models from the cache, verified" '"id": "codex", "models": [{"id": "gpt-a", "efforts": ["low", "high"]}], "verified": true' "$out" 0 $ec
refute "discover: hidden codex models are left out" "gpt-hidden" "$out"
expect "discover: claude models are marked unverified" '"verified": false' "$out" 0 $ec
expect "discover: agents without a source report no models" '"id": "pi", "models": [], "verified": null' "$out" 0 $ec

out=$(run ORCA_CLI_COMMAND="$T/missing-orca" python3 -I "$P" discover --json); ec=$?
expect "discover: Orca unavailable is reported, not fatal" '"orca_error"' "$out" 0 $ec

out=$(run python3 -I "$P" discover); ec=$?
expect "discover: text mode names each agent" "codex: gpt-a (low, high) [verified: codex models cache]" "$out" 0 $ec

# discover: models from `orca agent models`
mkdir -p "$T/m/listed" "$T/m/fail" "$T/m/badjson" "$T/m/empty" "$T/m/hang" "$T/m/budget"
printf '%s' '{"ok":true,"result":{"agent":"claude","origin":"probe","models":[{"id":"claude-opus-5-5","resolvedModel":"claude-opus-5-5","isDefault":true,"efforts":[{"value":"low"},{"value":"high"}]},{"id":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","effortsKnown":false,"efforts":[{"value":"low"}]},{"id":"opus","resolvedModel":"claude-opus-5-5","efforts":[{"value":"low"},{"value":"high"}]},{"id":"best","resolvedModel":"claude-unlisted-9","efforts":[{"value":"low"}]}]}}' >"$T/m/listed/claude.json"
printf '%s' '{"ok":true,"result":{"agent":"codex","origin":"probe","models":[{"id":"gpt-orca","efforts":[{"value":"medium"},{"value":"high"}]}]}}' >"$T/m/listed/codex.json"
printf '%s' '{"ok":true,"result":{"agent":"antigravity","origin":"probe","models":[{"id":"gem-a","efforts":[{"value":"low"},{"value":"medium"},{"value":"high"},{"value":"xhigh"}]}]}}' >"$T/m/listed/antigravity.json"
for agent in claude codex; do
  printf 1 >"$T/m/fail/$agent.rc"; printf '%s' '{"ok":true,"result":{"models":[{"id":"x","efforts":[]}]}}' >"$T/m/fail/$agent.json"
  printf '%s' 'not json' >"$T/m/badjson/$agent.json"
  printf '%s' '{"ok":true,"result":{"agent":"x","origin":"unknown"}}' >"$T/m/empty/$agent.json"
done
printf '%s' '{"ok":true,"result":{"models":[]}}' >"$T/m/empty/claude.json"

out=$(run ORCA_FAKE_AGENTS=claude,codex,antigravity,pi ORCA_FAKE_MODELS="$T/m/listed" python3 -I "$P" discover --json); ec=$?
expect "discover: claude models come from Orca without aliases of listed models" '"id": "claude", "models": [{"id": "claude-opus-5-5", "efforts": ["low", "high"]}, {"id": "claude-haiku-4-5-20251001", "efforts": []}, {"id": "best", "efforts": ["low"]}], "verified": true, "source": "orca agent models"}' "$out" 0 $ec
refute "discover: an alias of a listed model is dropped" '"id": "opus"' "$out"
expect "discover: codex models come from Orca, not the cache" '"id": "codex", "models": [{"id": "gpt-orca", "efforts": ["medium", "high"]}], "verified": true, "source": "orca agent models"}' "$out" 0 $ec
refute "discover: the codex cache is not used when Orca lists models" "gpt-a" "$out"
expect "discover: antigravity efforts exclude xhigh" '"id": "antigravity", "models": [{"id": "gem-a", "efforts": ["low", "medium", "high"]}], "verified": true' "$out" 0 $ec
expect "discover: agents Orca lists nothing for keep their old shape" '"id": "pi", "models": [], "verified": null, "source": null' "$out" 0 $ec

out=$(run ORCA_FAKE_MODELS="$T/m/listed" python3 -I "$P" discover); ec=$?
expect "discover: text mode names the Orca source" "codex: gpt-orca (medium, high) [verified: orca agent models]" "$out" 0 $ec
expect "discover: text mode lists a model without efforts by id" "claude-haiku-4-5-20251001," "$out" 0 $ec

for scenario in fail badjson empty; do
  out=$(run ORCA_FAKE_MODELS="$T/m/$scenario" python3 -I "$P" discover --json); ec=$?
  expect "discover: $scenario falls back to the codex cache" '"id": "codex", "models": [{"id": "gpt-a", "efforts": ["low", "high"]}], "verified": true, "source": "codex models cache"}' "$out" 0 $ec
  expect "discover: $scenario falls back to the built-in claude list" '"id": "claude", "models": [{"id": "claude-opus-5-5", "efforts": ["low", "medium", "high", "xhigh", "max"]}' "$out" 0 $ec
  expect "discover: $scenario marks the claude list unverified" '"verified": false, "source": "built-in list"' "$out" 0 $ec
done

printf 20 >"$T/m/hang/claude.sleep"; printf '%s' '{}' >"$T/m/hang/claude.json"
cat >"$T/timing.py" <<'PY'
import json, runpy, sys, time

ns = runpy.run_path(sys.argv[1])
scope = ns["discover"].__globals__
scope["ORCA_MODELS_TIMEOUT_SECS"] = int(sys.argv[2])
scope["ORCA_MODELS_BUDGET_SECS"] = int(sys.argv[3])
start = time.monotonic()
result = ns["discover"]()
print(json.dumps({"elapsed": round(time.monotonic() - start, 1), "agents": result["agents"]}))
PY
out=$(run ORCA_FAKE_MODELS="$T/m/hang" python3 -I "$T/timing.py" "$P" 1 30); ec=$?
expect "discover: a timed out query falls back to the built-in claude list" '"source": "built-in list"' "$out" 0 $ec
elapsed=$(printf '%s' "$out" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["elapsed"] < 10)')
expect "discover: a timed out query does not wait for the command" "True" "$elapsed" 0 $?

for agent in claude codex antigravity pi; do printf 20 >"$T/m/budget/$agent.sleep"; printf '%s' '{}' >"$T/m/budget/$agent.json"; done
: >"$T/queries.log"
out=$(run ORCA_FAKE_AGENTS=claude,codex,antigravity,pi ORCA_FAKE_MODELS="$T/m/budget" ORCA_FAKE_LOG="$T/queries.log" python3 -I "$T/timing.py" "$P" 4 6); ec=$?
elapsed=$(printf '%s' "$out" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["elapsed"] < 10)')
expect "discover: slow queries stop at the shared budget" "True" "$elapsed" 0 $?
expect "discover: every agent still appears after the budget runs out" '"id": "pi"' "$out" 0 $ec
expect "discover: codex still falls back to its cache after the budget runs out" '"source": "codex models cache"' "$out" 0 $ec
expect "discover: agents are queried in order until the deadline" "claude codex" "$(tr '\n' ' ' <"$T/queries.log" | sed 's/ $//')" 0 0

# save: dry run, write, refuse overwrite, validation
printf '%s' '{"explore": {"agent": "codex", "model": "gpt-a", "effort": "low"}}' >"$T/roles.json"
out=$(run python3 -I "$P" save fast --roles-file "$T/roles.json"); ec=$?
expect "save: dry run shows the diff" '+    "fast": {' "$out" 0 $ec
expect "save: dry run says how to write" "re-run with --yes" "$out" 0 $ec
[ -e "$T/home/profiles.json" ] && { fail=$((fail+1)); echo "FAIL save: dry run wrote the file"; } || { pass=$((pass+1)); echo "PASS save: dry run writes nothing"; }

out=$(run python3 -I "$P" save fast --roles-file "$T/roles.json" --yes); ec=$?
expect "save --yes: writes the profile" "profile 'fast' saved" "$out" 0 $ec
out=$(run ODD_PROFILE=fast python3 -I "$P" resolve explore --json); ec=$?
expect "save --yes: resolve uses the saved values" '"--model", "gpt-a", "--effort", "low"' "$out" 0 $ec

sha=$(sha256 <"$T/home/profiles.json")
out=$(run python3 -I "$P" save fast --roles-file "$T/roles.json" --yes); ec=$?
expect "save: existing profile needs --replace" "already exists" "$out" 2 $ec
same "save: refused overwrite leaves the file unchanged" "$T/home/profiles.json" "$sha"

printf '%s' '{"explore": {"agent": "codex", "model": "gpt-b"}}' >"$T/roles2.json"
out=$(run python3 -I "$P" save fast --roles-file "$T/roles2.json" --replace --yes); ec=$?
expect "save --replace --yes: replaces the profile" "profile 'fast' saved" "$out" 0 $ec

printf '%s' '{"writer": {"agent": "codex"}}' >"$T/bad.json"
sha=$(sha256 <"$T/home/profiles.json")
out=$(run python3 -I "$P" save other --roles-file "$T/bad.json" --yes); ec=$?
expect "save: invalid roles are rejected" "unknown role" "$out" 2 $ec
same "save: rejected roles leave the file unchanged" "$T/home/profiles.json" "$sha"

printf '%s' '{"explore": {"effort": "low"}}' >"$T/bad2.json"
out=$(run python3 -I "$P" save other --roles-file "$T/bad2.json" --yes); ec=$?
expect "save: effort without model is rejected" "'effort' requires 'model'" "$out" 2 $ec

printf '%s' '{"profiles": {"keep": {}}, "note": "mine"}' >"$T/home/profiles.json"
out=$(run python3 -I "$P" save fast --roles-file "$T/roles.json" --yes); ec=$?
expect "save: other profiles are kept" '"keep"' "$(cat "$T/home/profiles.json")" 0 $ec
expect "save: unknown top-level keys are kept" '"note": "mine"' "$(cat "$T/home/profiles.json")" 0 $ec

# default
sha=$(sha256 <"$T/home/profiles.json")
out=$(run python3 -I "$P" default fast); ec=$?
expect "default: dry run shows the diff" '+  "default": "fast",' "$out" 0 $ec
same "default: dry run leaves the file unchanged" "$T/home/profiles.json" "$sha"
changed=$(printf '%s\n' "$out" | grep -E '^[+-]' | grep -vcE '^(\+\+\+|---) ')
expect "default: on a file the script wrote, the diff holds only the new line" "1" "$changed" 0 0

out=$(run python3 -I "$P" default fast --yes); ec=$?
expect "default --yes: writes the default" "default profile: fast" "$out" 0 $ec
out=$(run python3 -I "$P" resolve explore --json); ec=$?
expect "default --yes: resolve uses it" '"profile": "fast", "profile_source": "file default"' "$out" 0 $ec

sha=$(sha256 <"$T/home/profiles.json")
out=$(run python3 -I "$P" default nope --yes); ec=$?
expect "default: unknown profile is rejected" "profile 'nope' is not defined" "$out" 2 $ec
same "default: rejected name leaves the file unchanged" "$T/home/profiles.json" "$sha"

# discover survives a Codex cache with an unexpected shape
for bad in '{"models": null}' '{"models": 5}' '{"models":[{"slug":"g","supported_reasoning_levels":null}]}' '{"models":[{"slug":7}]}'; do
  printf '%s' "$bad" >"$T/codex/models_cache.json"
  out=$(run python3 -I "$P" discover --json); ec=$?
  expect "discover: tolerates cache $bad" '"id": "pi"' "$out" 0 $ec
  refute "discover: no traceback for cache $bad" "Traceback" "$out"
done
refute "discover: a non-string slug is not reported as a model" '"id": 7' "$out"

# non-ASCII survives a write unescaped, so the diff shows only the real change
printf '%s\n' '{' '  "profiles": {' '    "señor": {}' '  }' '}' >"$T/home/profiles.json"
out=$(run python3 -I "$P" default "señor"); ec=$?
esc="$(printf '%s%s' "$(printf '\\')" u00f1)"  # a JSON escape for the n with tilde
refute "default: unicode names are not escaped in the diff" "$esc" "$out"
out=$(run python3 -I "$P" default "señor" --yes); ec=$?
expect "default: unicode name written as UTF-8" '"default": "señor"' "$(cat "$T/home/profiles.json")" 0 $ec
out=$(run python3 -I "$P" default "señor" --yes); ec=$?
expect "default: setting the current default writes nothing" "already the default" "$out" 0 $ec

# file mode and symlinks are kept across an atomic write
file_mode() { python3 -I -c 'import stat, sys; from pathlib import Path; print(format(stat.S_IMODE(Path(sys.argv[1]).stat().st_mode), "o"), end="")' "$1"; }
touch "$T/mode-probe"; chmod 644 "$T/mode-probe"
chmod 644 "$T/home/profiles.json"
printf '%s' '{"explore": {"agent": "codex"}}' >"$T/roles3.json"
if [[ "$(file_mode "$T/mode-probe")" == 644 ]]; then
  out=$(run python3 -I "$P" save keepmode --roles-file "$T/roles3.json" --yes); ec=$?
  expect "save: keeps file mode 644" "644" "$(file_mode "$T/home/profiles.json")" 0 $ec
else
  echo "SKIP save: keeps file mode 644: chmod 644 is not reflected in Python stat"
fi
mv "$T/home/profiles.json" "$T/real.json"
python3 -I - "$T/real.json" "$T/home/profiles.json" <<'PY'
import sys
from pathlib import Path

target, link = map(Path, sys.argv[1:])
try:
    link.symlink_to(target)
except OSError as exc:
    if getattr(exc, "winerror", None) != 1314:
        raise
    sys.exit(77)
assert link.is_symlink()
PY
case "$?" in
  0)
    out=$(run python3 -I "$P" save viaLink --roles-file "$T/roles3.json" --yes); ec=$?
    expect "save: a symlinked file is written through the link" '"viaLink"' "$(cat "$T/real.json")" 0 $ec
    [ -L "$T/home/profiles.json" ] && { pass=$((pass+1)); echo "PASS save: the symlink stays a symlink"; } || { fail=$((fail+1)); echo "FAIL save: the symlink stays a symlink"; }
    rm "$T/home/profiles.json"
    ;;
  77)
    echo "SKIP save: a symlinked file is written through the link: symlinks require elevated privilege on Windows (WinError 1314)"
    echo "SKIP save: the symlink stays a symlink: symlinks require elevated privilege on Windows (WinError 1314)"
    ;;
  *) fail=$((fail+1)); echo "FAIL save: could not create the symlink fixture" ;;
esac
mv "$T/real.json" "$T/home/profiles.json"

# failures are odd-flow errors, not tracebacks
printf '\xff\xfe' >"$T/latin.json"
out=$(run python3 -I "$P" save bad --roles-file "$T/latin.json" --yes); ec=$?
expect "save: a non-UTF-8 roles file is an odd-flow error" "odd-flow:" "$out" 2 $ec
mkdir "$T/write-probe"; chmod 500 "$T/write-probe"
python3 -I - "$T/write-probe" <<'PY'
import sys
from pathlib import Path

try:
    (Path(sys.argv[1]) / "new").touch()
except PermissionError:
    sys.exit(77)
PY
probe_status=$?
chmod 700 "$T/write-probe"
if [[ "$probe_status" == 77 ]]; then
  chmod 555 "$T/home"
  out=$(run python3 -I "$P" save ro --roles-file "$T/roles3.json" --yes); ec=$?
  chmod 755 "$T/home"
  expect "save: a read-only directory is an odd-flow error" "odd-flow: cannot write" "$out" 2 $ec
elif [[ "$probe_status" == 0 ]]; then
  echo "SKIP save: a read-only directory is an odd-flow error: chmod 500 does not prevent file creation"
else
  fail=$((fail+1)); echo "FAIL save: could not probe read-only directory permissions"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
