#!/usr/bin/env bash
# Behavioral checks for writer-independence warnings and --author in scripts/profile.py.
set -u
P="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/skills/odd-flow/scripts/profile.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
logical_T=$(CDPATH= cd -L -- "$T" && pwd -L) || exit 1
T=$logical_T
export HOME="$T/home" CLAUDE_CONFIG_DIR="$T/claude" CODEX_HOME="$T/codex"
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR" "$CODEX_HOME"
platform=$(python3 -I -c 'import sys; print(sys.platform)')
if [[ "$platform" == win32 ]]; then
  export USERPROFILE="$(cygpath -w "$HOME")"
else
  export USERPROFILE="$HOME"
fi

if python3 -I - "$P" "$T" "$HOME" "$PATH" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

script, scratch, home, path = sys.argv[1:]
root = Path(scratch) / "independence"
root.mkdir()
profiles = root / "profiles.json"
agents_json = '{"result":{"agents":[{"id":"claude"},{"id":"codex"}]}}'
if sys.platform == "win32":
    stub = root / "orca-stub.cmd"
    stub.write_text(f"@echo off\r\necho {agents_json}\r\n")
else:
    stub = root / "orca-stub"
    stub.write_text(f"#!/bin/sh\necho '{agents_json}'\n")
    stub.chmod(0o755)
base_env = {
    "HOME": home,
    "USERPROFILE": home,
    "PATH": path,
    "ODD_FLOW_HOME": str(root),
    "ODD_PROFILE": "p",
    "CLAUDE_CODE_SESSION_ID": "s1",
    "ORCA_CLI_COMMAND": str(stub),
}
base_env.update({
    key: os.environ[key]
    for key in ("CLAUDE_CONFIG_DIR", "CODEX_HOME", "SYSTEMROOT", "COMSPEC")
    if key in os.environ
})


def run(*args, **env):
    done = subprocess.run(
        [sys.executable, "-I", script, *args],
        env={**base_env, **env},
        capture_output=True,
        text=True,
    )
    return done.returncode, done.stdout.replace("\r\n", "\n"), done.stderr


def setup(roles):
    profiles.write_text(json.dumps({"profiles": {"p": roles}}))


def resolve_json(role, *flags, **env):
    code, out, err = run("resolve", role, "--json", *flags, **env)
    assert code == 0 and not err, (role, flags, code, out, err)
    return json.loads(out)


def show_json(*flags, **env):
    code, out, err = run("show", "--json", *flags, **env)
    assert code == 0 and not err, (flags, code, out, err)
    return json.loads(out)


WRITER = {"agent": "claude", "model": "m-write", "effort": "high"}
OTHER = {"agent": "codex", "model": "g-a", "effort": "high"}

# 1. Warning on verify/review/refute matching write (same model; one model unset), exit code 0
for label, roles_extra, expected_writer_text in (
    ("same model", {"agent": "claude", "model": "m-write", "effort": "low"}, "claude / m-write"),
    ("role model unset", {"agent": "claude"}, "claude / m-write"),
):
    setup({"write": WRITER, "verify": roles_extra, "review": roles_extra, "refute": roles_extra})
    for role in ("verify", "review", "refute"):
        data = resolve_json(role)
        warn = data.get("independence_warning", "")
        assert expected_writer_text in warn and "not independent" in warn, (label, role, data)
        code, out, err = run("resolve", role)
        assert code == 0 and not err, (label, role, code, err)
        lines = out.splitlines()
        assert len(lines) >= 2 and lines[0].startswith("profile: ") and lines[1] == f"warning: {warn}", (label, role, lines)

setup({"write": {"agent": "claude"}, "verify": {"agent": "claude", "model": "m-v"}})
data = resolve_json("verify")
warn = data.get("independence_warning", "")
assert "claude / agent default model" in warn and "not independent" in warn, data

# Non-independent roles do not warn even when matching write
setup({"write": WRITER, "explore": WRITER, "advise": WRITER})
for role in ("explore", "write", "advise"):
    data = resolve_json(role)
    assert "independence_warning" not in data, (role, data)
    code, out, err = run("resolve", role)
    assert code == 0 and "warning:" not in out, (role, out, err)

# 2. No warning when different
setup({"write": WRITER, "verify": OTHER, "review": {"agent": "claude", "model": "m-other"}, "refute": OTHER})
for role in ("verify", "review", "refute"):
    data = resolve_json(role)
    assert "independence_warning" not in data, (role, data)
    code, out, err = run("resolve", role)
    assert code == 0 and "warning:" not in out, (role, out, err)

# 3. No warning when no profile is selected
profiles.unlink()
for role in ("verify", "review", "refute"):
    data = resolve_json(role, ODD_PROFILE="")
    assert "independence_warning" not in data, (role, data)
    code, out, err = run("resolve", role, ODD_PROFILE="")
    assert code == 0 and "warning:" not in out, (role, out, err)
assert all("independence_warning" not in v for v in show_json(ODD_PROFILE="")["roles"].values())
code, out, err = run("show", ODD_PROFILE="")
assert code == 0 and "warning:" not in out, (out, err)

# 4. --author overrides a non-matching write (and works with no profile)
setup({"write": WRITER, "verify": OTHER})
assert "independence_warning" not in resolve_json("verify")
overridden = resolve_json("verify", "--author", "codex/g-a")
assert "codex / g-a" in overridden.get("independence_warning", "") and "not independent" in overridden["independence_warning"], overridden
overridden_unset = resolve_json("verify", "--author", "codex")
assert "codex / agent default model" in overridden_unset.get("independence_warning", ""), overridden_unset
no_prof_author = resolve_json("verify", "--author", "claude", ODD_PROFILE="")
assert "claude / agent default model" in no_prof_author.get("independence_warning", ""), no_prof_author
no_prof_diff = resolve_json("verify", "--author", "codex", ODD_PROFILE="")
assert "independence_warning" not in no_prof_diff, no_prof_diff
# Slash in model splits on the first slash
setup({"write": WRITER, "verify": {"agent": "openrouter", "model": "org/model"}})
slash_model = resolve_json("verify", "--author", "openrouter/org/model")
assert "openrouter / org/model" in slash_model.get("independence_warning", ""), slash_model

# 5. --author with --fallback refuses a matching fallback, while allowing non-matching
setup({"write": WRITER, "verify": {**OTHER, "fallback": {"agent": "claude", "model": "m-fb"}}})
# Matches write? No (m-fb != m-write). Matches --author claude/m-fb? Yes -> exit 2!
assert resolve_json("verify", "--fallback")["model"] == "m-fb"
code, out, err = run("resolve", "verify", "--fallback", "--author", "claude/m-fb")
assert code == 2 and not out and "matches writer (claude / m-fb)" in err, (code, out, err)
code, out, err = run("resolve", "verify", "--fallback", "--json", "--author", "claude")
assert code == 2 and not out and "matches writer (claude / agent default model)" in err, (code, out, err)
assert resolve_json("verify", "--fallback", "--author", "claude/m-other")["model"] == "m-fb"

# 6. Malformed --author rejected (exit 2, message on stderr)
for bad in ("", "   ", "/model", " /model", "codex/", "codex/   ", "/"):
    for cmd in (("resolve", "verify"), ("resolve", "advise"), ("resolve", "verify", "--json"), ("show",), ("show", "--json")):
        code, out, err = run(*cmd, "--author", bad)
        assert code == 2 and not out and "odd-flow:" in err, (cmd, bad, code, out, err)

# Leading/trailing whitespace around agent and model in --author is stripped before matching
setup({"write": WRITER, "verify": OTHER})
ws_author = resolve_json("verify", "--author", " codex/g-a ")
assert "codex / g-a" in ws_author.get("independence_warning", ""), ws_author
setup({"write": OTHER, "verify": {"agent": "claude", "model": "m-write"}})
ws_claude = resolve_json("verify", "--author", " claude/m-write")
assert "claude / m-write" in ws_claude.get("independence_warning", ""), ws_claude

# 7. show text and JSON, plus configured review-<lens> and review-second override warnings
setup({
    "write": WRITER,
    "verify": {"agent": "claude", "model": "m-write"},
    "review": OTHER,
    "refute": OTHER,
    "review-risk": {"agent": "claude", "model": "m-write"},
    "review-second": {"agent": "claude"},
})
shown = show_json()
assert "claude / m-write" in shown["roles"]["verify"].get("independence_warning", ""), shown
assert "independence_warning" not in shown["roles"]["review"], shown
assert "independence_warning" not in shown["roles"]["write"], shown
assert "review-risk" not in shown["roles"] and "review-second" not in shown["roles"], shown
assert shown.get("independence_warnings") == {
    "review-risk": "matches writer (claude / m-write); role is not independent",
    "review-second": "matches writer (claude / m-write); role is not independent",
}, shown
code, text_out, err = run("show")
assert code == 0 and not err, (code, err)
assert "  verify -> claude / m-write - warning: matches writer (claude / m-write)" in text_out, text_out
assert "  warning: review-risk matches writer (claude / m-write)" in text_out, text_out
assert "  warning: review-second matches writer (claude / m-write)" in text_out, text_out
assert "  review -> codex / g-a / effort high\n" in text_out, text_out

# show --author overrides writer in both JSON and text; independence_warnings omitted when none warn
shown_auth = show_json("--author", "codex/g-a")
assert "codex / g-a" in shown_auth["roles"]["review"].get("independence_warning", ""), shown_auth
assert "independence_warning" not in shown_auth["roles"]["verify"], shown_auth
assert "independence_warnings" not in shown_auth, shown_auth
code, text_auth, err = run("show", "--author", "codex/g-a")
assert code == 0 and not err, (code, err)
assert "  review -> codex / g-a / effort high - warning: matches writer (codex / g-a)" in text_auth, text_auth
assert "  warning: review-risk" not in text_auth and "  warning: review-second" not in text_auth, text_auth

# Hidden-role ProfileError in show text is printed rather than swallowed, and show --json omits that role with exit 0
setup({"explore": OTHER, "write": WRITER, "verify": OTHER, "review": OTHER, "refute": OTHER, "review-second": {"model": "x"}})
code, err_out, err_stderr = run("show", CLAUDE_CODE_SESSION_ID="", ORCA_PANE_KEY="tab:pane")
assert code == 0 and not err_stderr, (code, err_out, err_stderr)
assert "  review-second -> error: cannot determine the agent for role 'review-second'" in err_out, err_out
hidden_err_json = show_json(CLAUDE_CODE_SESSION_ID="", ORCA_PANE_KEY="tab:pane")
assert "independence_warnings" not in hidden_err_json and "review-second" not in hidden_err_json["roles"], hidden_err_json
setup({"explore": OTHER, "write": WRITER, "verify": OTHER, "review": OTHER, "refute": OTHER, "review-risk": WRITER, "review-second": {"model": "x"}})
mixed_err_json = show_json(CLAUDE_CODE_SESSION_ID="", ORCA_PANE_KEY="tab:pane")
assert list(mixed_err_json.get("independence_warnings", {})) == ["review-risk"], mixed_err_json

print("PASS profile independence checks")
PY
then
  exit 0
else
  exit 1
fi
