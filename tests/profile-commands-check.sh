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
mkdir -p "$T/m/listed" "$T/m/fail" "$T/m/badjson" "$T/m/empty" "$T/m/hang"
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

cat >"$T/timing.py" <<'PY'
import json, runpy, sys, time

ns = runpy.run_path(sys.argv[1])
ns["discover"].__globals__["ORCA_MODELS_TIMEOUT_SECS"] = int(sys.argv[2])
start = time.monotonic()
result = ns["discover"]()
print(json.dumps({"elapsed": round(time.monotonic() - start, 1), "agents": result["agents"]}))
PY
for agent in claude antigravity pi; do printf 20 >"$T/m/hang/$agent.sleep"; printf '%s' '{}' >"$T/m/hang/$agent.json"; done
cp "$T/m/listed/codex.json" "$T/m/hang/codex.json"
out=$(run ORCA_FAKE_AGENTS=claude,codex,antigravity,pi ORCA_FAKE_MODELS="$T/m/hang" python3 -I "$T/timing.py" "$P" 5); ec=$?
elapsed=$(printf '%s' "$out" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["elapsed"] < 12)')
expect "discover: queries run together under one limit" "True" "$elapsed" 0 $?
expect "discover: an agent that answers keeps its Orca models while others hang" '"id": "codex", "models": [{"id": "gpt-orca", "efforts": ["medium", "high"]}], "verified": true, "source": "orca agent models"}' "$out" 0 $ec
expect "discover: a timed out claude query falls back to the built-in list" '"verified": false, "source": "built-in list"' "$out" 0 $ec
expect "discover: timed out antigravity and pi appear without models" '"id": "antigravity", "models": [], "verified": null, "source": null}, {"id": "pi", "models": [], "verified": null, "source": null}' "$out" 0 $ec
expect "discover: agents keep their order" "claude codex antigravity pi" "$(printf '%s' "$out" | python3 -I -c 'import json, sys; print(" ".join(a["id"] for a in json.load(sys.stdin)["agents"]))')" 0 0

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

# Orca-free PATH discovery and pre-launch readiness checks
if python3 -I - "$P" "$T" "$orca_cli" <<'PY'
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import unittest

script, scratch, orca_cli = sys.argv[1:]
sys.argv[1:] = []
root = Path(scratch) / "readiness"
path_bin = root / "path-only"
orca_bin = root / "orca-bin"
odd_home = root / "odd-home"
user_home = root / "user-home"
codex_home = root / "codex-home"
state_dir = root / "state"
for folder in (path_bin, orca_bin, odd_home, user_home, codex_home, state_dir):
    folder.mkdir(parents=True)

(codex_home / "models_cache.json").write_text(json.dumps({
    "models": [
        {"slug": "gpt-path", "visibility": "list", "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]},
        {"slug": "gpt-hidden", "visibility": "hide", "supported_reasoning_levels": []},
    ],
}), encoding="utf-8")


def write_cli(directory, name, body):
    sh_path = directory / name
    sh_path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
    sh_path.chmod(0o755)
    if sys.platform == "win32":
        sh_exe = shutil.which("sh") or "sh"
        cmd_path = directory / f"{name}.cmd"
        cmd_path.write_text(f'@"{sh_exe}" "{sh_path}" %*\r\n', encoding="utf-8")
        return str(cmd_path)
    return str(sh_path)


for cli in ("claude", "codex", "agy"):
    write_cli(path_bin, cli, "exit 0")

models_log = root / "orca-models.log"
orca_ok = write_cli(orca_bin, "orca-ok", 'printf \'{"ok":true,"result":{"agents":[{"id":"antigravity"},{"id":"claude"},{"id":"codex"}]}}\'')
orca_fail = write_cli(orca_bin, "orca-fail", (
    f'if [ "$1 $2" = "agent models" ]; then printf "%s\\n" "$*" >> "{models_log}"; exit 0; fi\n'
    'echo "orca offline" >&2\nexit 1'
))
orca_empty = write_cli(orca_bin, "orca-empty", 'printf \'{"ok":true,"result":{"agents":[]}}\'')
orca_badjson = write_cli(orca_bin, "orca-badjson", 'printf "not json"')

base_env = {
    "HOME": str(user_home),
    "USERPROFILE": str(user_home),
    "PATH": str(path_bin),
    "ODD_FLOW_HOME": str(odd_home),
    "CODEX_HOME": str(codex_home),
    "ODD_FLOW_STATE_DIR": str(state_dir),
    "CLAUDE_CODE_SESSION_ID": "s1",
}
for key in ("SYSTEMROOT", "COMSPEC"):
    if key in os.environ:
        base_env[key] = os.environ[key]


def run_profile(*args, env_overrides=None, script_path=script):
    env = dict(base_env)
    if env_overrides:
        env.update(env_overrides)
    return subprocess.run(
        [sys.executable, "-I", str(script_path), *args],
        env=env, capture_output=True, text=True, encoding="utf-8",
    )


def set_profiles(profiles, *, default="p"):
    (odd_home / "profiles.json").write_text(json.dumps({"default": default, "profiles": profiles}), encoding="utf-8")


def chmod_755_enforced(folder):
    probe = folder / "chmod-probe"
    probe.mkdir(exist_ok=True)
    probe.chmod(0o755)
    mode = stat.S_IMODE(probe.stat().st_mode)
    probe.chmod(0o700)
    probe.rmdir()
    return mode == 0o755


if os.name == "nt":
    EXPECTED_AGY_RULE = r"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\r\n]*)"
    ALT_AGY_RULE = r"unsandboxed(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\r\n]*)"
else:
    EXPECTED_AGY_RULE = "command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"
    ALT_AGY_RULE = "unsandboxed(regex:orca orchestration (brief|send|check|ask|reply|task-update))"


class DiscoverAndReadinessTests(unittest.TestCase):
    def setUp(self):
        models_log.write_text("", encoding="utf-8")
        set_profiles({"p": {"explore": {"agent": "codex"}, "write": {"agent": "claude"}}})
        settings = user_home / ".gemini" / "antigravity-cli" / "settings.json"
        if settings.exists():
            settings.unlink()
        tokens = state_dir / "worker-tokens"
        if tokens.exists():
            tokens.chmod(0o700)
            shutil.rmtree(tokens)

    def test_discover_orca_reports_source(self):
        done = run_profile("discover", "--json", env_overrides={"ORCA_CLI_COMMAND": orca_ok})
        self.assertEqual(done.returncode, 0, done.stderr)
        data = json.loads(done.stdout)
        self.assertEqual(data["discovery"], "orca")
        self.assertNotIn("orca_error", data)
        self.assertEqual([a["id"] for a in data["agents"]], ["antigravity", "claude", "codex"])

    def test_discover_orca_empty_list_does_not_fallback_to_path(self):
        done = run_profile("discover", "--json", env_overrides={"ORCA_CLI_COMMAND": orca_empty})
        self.assertEqual(done.returncode, 0, done.stderr)
        data = json.loads(done.stdout)
        self.assertEqual(data, {"discovery": "orca", "agents": []})

        check = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": orca_empty})
        self.assertEqual(check.returncode, 1)
        self.assertTrue(check.stdout.startswith("Orca agents: "), check.stdout)
        self.assertIn("is not installed or enabled in Orca", check.stdout)

    def test_discover_path_fallback_on_missing_and_nonzero_orca(self):
        for label, cmd in (("missing", str(root / "missing-orca")), ("nonzero", orca_fail)):
            with self.subTest(orca=label):
                models_log.write_text("", encoding="utf-8")
                done = run_profile("discover", "--json", env_overrides={"ORCA_CLI_COMMAND": cmd})
                self.assertEqual(done.returncode, 0, done.stderr)
                data = json.loads(done.stdout)
                self.assertEqual(data["discovery"], "path")
                self.assertIn("orca_error", data)
                self.assertEqual([a["id"] for a in data["agents"]], ["claude", "codex", "antigravity"])
                by_id = {a["id"]: a for a in data["agents"]}
                self.assertFalse(by_id["claude"]["verified"])
                self.assertEqual(by_id["claude"]["source"], "built-in list")
                self.assertEqual(by_id["codex"]["models"], [{"id": "gpt-path", "efforts": ["low", "high"]}])
                self.assertTrue(by_id["codex"]["verified"])
                self.assertEqual(by_id["codex"]["source"], "codex models cache")
                self.assertEqual(by_id["antigravity"], {"id": "antigravity", "models": [], "verified": None, "source": None})
                self.assertEqual(models_log.read_text(encoding="utf-8"), "")

                text = run_profile("discover", env_overrides={"ORCA_CLI_COMMAND": cmd})
                self.assertEqual(text.returncode, 0, text.stderr)
                first_line = text.stdout.splitlines()[0]
                self.assertTrue(first_line.startswith("Agents from PATH (Orca unavailable: "), first_line)
                self.assertIn("codex: gpt-path (low, high) [verified: codex models cache]", text.stdout)
                self.assertIn("antigravity: agent default model only (no model list found)", text.stdout)

    def test_discover_and_check_fail_closed_on_malformed_orca_json(self):
        disc = run_profile("discover", "--json", env_overrides={"ORCA_CLI_COMMAND": orca_badjson})
        self.assertEqual(disc.returncode, 0, disc.stderr)
        data = json.loads(disc.stdout)
        self.assertEqual(data["discovery"], "orca")
        self.assertEqual(data["agents"], [])
        self.assertIn("orca_error", data)

        chk = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": orca_badjson})
        self.assertEqual(chk.returncode, 2)
        self.assertIn("cannot list Orca agents", chk.stderr)

    def test_check_path_agents_and_missing(self):
        set_profiles({"p": {
            "explore": {"agent": "antigravity"},
            "write": {"agent": "claude"},
            "verify": {"agent": "codex"},
        }})
        for label, cmd in (("missing", str(root / "missing-orca")), ("nonzero", orca_fail)):
            with self.subTest(orca=label):
                ok = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": cmd})
                self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
                self.assertIn("PATH agents: antigravity, claude, codex\n", ok.stdout)
                self.assertIn("Orca unavailable: ", ok.stdout)
                self.assertNotIn("warning:", ok.stdout)

        set_profiles({"p": {
            "write": {"agent": "claude"},
            "verify": {"agent": "codex", "fallback": {"agent": "pi", "model": "m"}},
            "review": {"agent": "pi"},
        }})
        miss = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": str(root / "missing-orca")})
        self.assertEqual(miss.returncode, 1)
        self.assertIn("p.review: agent 'pi' is not installed on PATH", miss.stdout)
        self.assertIn("p.verify.fallback: agent 'pi' is not installed on PATH", miss.stdout)

    def test_check_fallback_usability_warnings(self):
        set_profiles({"p": {
            "write": {"agent": "claude", "model": "m-write"},
            "verify": {"agent": "codex", "model": "g-a", "fallback": {"agent": "codex", "model": "g-a"}},
            "review": {"agent": "codex", "model": "g-a", "fallback": {"agent": "claude", "model": "m-write"}},
        }})
        ok = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": str(root / "missing-orca")})
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertIn("warning: p.verify.fallback: unusable: same agent and model as primary", ok.stdout)
        self.assertIn("warning: p.review.fallback: unusable: matches writer (claude / m-write); independent role cannot use it", ok.stdout)

        set_profiles({"p": {
            "write": {"agent": "claude", "model": "m-write"},
            "verify": {"agent": "pi", "model": "g-a", "fallback": {"agent": "pi", "model": "g-a"}},
        }})
        miss = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": str(root / "missing-orca")})
        self.assertEqual(miss.returncode, 1)
        self.assertIn("p.verify: agent 'pi' is not installed on PATH", miss.stdout)
        self.assertIn("warning: p.verify.fallback: unusable: same agent and model as primary", miss.stdout)

    def test_check_worker_tokens_readiness(self):
        cmd_env = {"ORCA_CLI_COMMAND": str(root / "missing-orca")}
        tokens = state_dir / "worker-tokens"

        # Absent: no warning
        absent = run_profile("check", env_overrides=cmd_env)
        self.assertEqual(absent.returncode, 0)
        self.assertNotIn("worker-tokens", absent.stdout)

        # Mode 0700: no warning
        tokens.mkdir(mode=0o700)
        clean = run_profile("check", env_overrides=cmd_env)
        self.assertEqual(clean.returncode, 0)
        self.assertNotIn("worker-tokens", clean.stdout)

        # Mode 0755 on POSIX: warning with fix hint, exit 0
        if os.name != "nt" and chmod_755_enforced(root):
            tokens.chmod(0o755)
            bad = run_profile("check", env_overrides=cmd_env)
            self.assertEqual(bad.returncode, 0, bad.stdout + bad.stderr)
            self.assertIn("warning: ", bad.stdout)
            self.assertIn(str(tokens), bad.stdout)
            self.assertIn("with mode 0700", bad.stdout)
            self.assertIn("chmod 700", bad.stdout)

        # Relative ODD_FLOW_STATE_DIR: warning, exit 0
        rel = run_profile("check", env_overrides={**cmd_env, "ODD_FLOW_STATE_DIR": "rel/state"})
        self.assertEqual(rel.returncode, 0)
        self.assertIn("warning: ", rel.stdout)
        self.assertIn("ODD_FLOW_STATE_DIR must be an absolute path", rel.stdout)

        # Missing prompt-submit.py hook: skipped warning, exit 0
        no_hook = root / "no-hook" / "skills" / "odd-flow" / "scripts" / "profile.py"
        no_hook.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(script, no_hook)
        skipped = run_profile("check", env_overrides=cmd_env, script_path=no_hook)
        self.assertEqual(skipped.returncode, 0)
        self.assertIn("warning: worker-tokens check skipped:", skipped.stdout)

    def test_check_antigravity_lifecycle_allow_rule(self):
        orca_env = {"ORCA_CLI_COMMAND": orca_ok}
        settings_path = user_home / ".gemini" / "antigravity-cli" / "settings.json"
        set_profiles({"p": {
            "explore": {"agent": "antigravity"},
            "write": {"agent": "claude"},
            "verify": {"agent": "codex", "fallback": {"agent": "antigravity", "model": "gem-a"}},
        }})

        # Missing settings.json -> single warning naming roles, settings path, OS rule JSON string; file not created
        missing = run_profile("check", env_overrides=orca_env)
        self.assertEqual(missing.returncode, 0, missing.stdout + missing.stderr)
        agy_warnings = [line for line in missing.stdout.splitlines() if line.startswith("warning:") and "settings.json" in line]
        self.assertEqual(len(agy_warnings), 1, missing.stdout)
        warn = agy_warnings[0]
        self.assertIn("p.explore", warn)
        self.assertIn("p.verify.fallback", warn)
        self.assertIn(str(settings_path), warn)
        self.assertIn(json.dumps(EXPECTED_AGY_RULE), warn)
        self.assertFalse(settings_path.exists())

        # Invalid JSON -> warning, file preserved
        settings_path.parent.mkdir(parents=True, exist_ok=True)
        settings_path.write_text("{bad", encoding="utf-8")
        bad = run_profile("check", env_overrides=orca_env)
        self.assertEqual(bad.returncode, 0)
        self.assertIn(json.dumps(EXPECTED_AGY_RULE), bad.stdout)
        self.assertEqual(settings_path.read_text(encoding="utf-8"), "{bad")

        # Valid settings with command(...) or unsandboxed(...) -> warning disappears
        for rule in (EXPECTED_AGY_RULE, ALT_AGY_RULE):
            with self.subTest(rule=rule):
                settings_path.write_text(json.dumps({"permissions": {"allow": [rule]}}), encoding="utf-8")
                clean = run_profile("check", env_overrides=orca_env)
                self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
                self.assertNotIn("warning:", clean.stdout)

        # PATH discovery does not emit the Orca Antigravity rule warning
        settings_path.unlink()
        path_only = run_profile("check", env_overrides={"ORCA_CLI_COMMAND": str(root / "missing-orca")})
        self.assertEqual(path_only.returncode, 0)
        self.assertNotIn("warning:", path_only.stdout)

        # Orca discovery without Antigravity roles does not emit the warning
        set_profiles({"p": {"write": {"agent": "claude"}, "verify": {"agent": "codex"}}})
        no_agy = run_profile("check", env_overrides=orca_env)
        self.assertEqual(no_agy.returncode, 0)
        self.assertNotIn("warning:", no_agy.stdout)


suite = unittest.defaultTestLoader.loadTestsFromTestCase(DiscoverAndReadinessTests)
result = unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(0 if result.wasSuccessful() else 1)
PY
then pass=$((pass+1)); echo "PASS Orca-free discovery and pre-launch readiness checks"
else fail=$((fail+1)); echo "FAIL Orca-free discovery and pre-launch readiness checks"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
