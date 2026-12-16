#!/usr/bin/env bash
# Exercise the read-only installer diagnosis without the real HOME or CLIs.
set -eu
unset ODD_ORCHESTRATOR_MODE ODD_PROFILE CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID \
    CODEX_SESSION_ID ANTIGRAVITY_CONVERSATION_ID ORCA_PANE_KEY
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python=$(command -v python3)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
cd -L -- "$scratch"
scratch=$PWD
windows=
platform=$("$python" -I -c 'import sys; print(sys.platform)')
[[ "$platform" == win32* ]] && windows=1

native() {
    if [[ -n "$windows" ]]; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}

set_home() {
    export HOME="$1"
    if [[ -n "$windows" ]]; then
        USERPROFILE=$(native "$HOME")
        export USERPROFILE
        unset HOMEDRIVE HOMEPATH
    fi
    export ODD_FLOW_HOME="$HOME/odd-state"
    export CLAUDE_CONFIG_DIR="$HOME/claude-config" CODEX_HOME="$HOME/codex-config"
}

link_fixture() {
    if [[ -n "$windows" ]]; then
        MSYS=winsymlinks:nativestrict ln -s "$@"
    else
        ln -s "$@" || exit 1
    fi
}

set_home "$scratch/home"
bin="$scratch/bin"
mkdir -p "$bin" "$scratch/empty-bin" "$HOME"

claude="$HOME/claude-folder"
codex="$CODEX_HOME/plugins/cache/odd-flow/odd-flow"
agy="$HOME/.gemini/config/plugins/odd-flow"
manifest=.codex-plugin/plugin.json
version=$("$python" -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$root/$manifest")
codex_install="$codex/$version"

copy_install() {
    mkdir -p "$1"
    for item in skills scripts hooks hooks.json .claude-plugin .codex-plugin .antigravity-plugin .agents; do
        cp -R "$root/$item" "$1/"
    done
}

for install in "$claude" "$codex_install" "$agy"; do
    copy_install "$install"
done
codex_path=$(CDPATH= cd -- "$codex_install" && pwd -P)
shown_claude=$(native "$claude")
shown_codex_path=$(native "$codex_path")
shown_agy=$(native "$agy")
shown_checkout=$(native "$(CDPATH= cd -- "$root" && pwd -P)")
quote=\'

hint_path() {
    if [[ -n "$windows" ]]; then
        printf "'%s'" "${1//$quote/$quote$quote}"
    elif [[ "$1" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
        printf '%s' "$1"
    else
        printf "'%s'" "${1//$quote/$quote\"$quote\"$quote}"
    fi
}

copy_checkout() {
    copy_install "$1"
    cp -R "$root/orca-plugin" "$root/orca-catalog.json" "$1/"
}
mkdir -p "$codex_install/.git" "$codex_install/skills/odd-flow/scripts/__pycache__" "$HOME/.odd-flow/worker-tokens"
printf 'ignored\n' > "$codex_install/.git/config"
printf 'ignored\n' > "$codex_install/untracked"
printf 'ignored\n' > "$codex_install/skills/odd-flow/scripts/__pycache__/ignored.pyc"
printf 'worker-token-secret\n' > "$HOME/.odd-flow/worker-tokens/test"

claude_data="$CLAUDE_CONFIG_DIR/plugins/data/odd-flow-test"
claude_default_data="$HOME/.claude/plugins/data/odd-flow-test"
codex_data="$CODEX_HOME/plugins/data/odd-flow-test"
agy_data="$HOME/.gemini/antigravity-cli/plugin_data/odd-flow"
export CLAUDE_PLUGIN_DATA="$HOME/foreign-data" PLUGIN_DATA="$HOME/foreign-data"
record=$(printf '%064d' 1)
mkdir -p "$ODD_FLOW_HOME/sessions" "$claude_data/prompt-sessions" \
    "$claude_default_data/session-modes" \
    "$codex_data/session-modes" \
    "$agy_data/session-modes" \
    "$PLUGIN_DATA/prompt-sessions"
printf '{}\n' > "$ODD_FLOW_HOME/sessions/recent.json"
printf '{}\n' > "$ODD_FLOW_HOME/sessions/old.json"
touch -t 200001010000 "$ODD_FLOW_HOME/sessions/old.json"
printf 'not a binding\n' > "$ODD_FLOW_HOME/sessions/unrelated"
printf 'prompt\n' > "$claude_data/prompt-sessions/$record"
touch -t 200001010000 "$claude_data/prompt-sessions/$record"
if ! link_fixture "$record" "$claude_data/prompt-sessions/$(printf '%064d' 2)"; then
    echo 'SKIP prompt session symlink: native symlinks are unavailable on Windows'
fi
printf 'foreign prompt\n' > "$PLUGIN_DATA/prompt-sessions/$record"
for data in "$claude_default_data" "$codex_data" "$agy_data"; do
    printf 'organic\n' > "$data/session-modes/$record"
    touch -t 200001010000 "$data/session-modes/$record"
done

export CLAUDE_FOLDER="$claude" CLAUDE_VERSION="$version"
if [[ -n "$windows" ]]; then
    export CLAUDE_FOLDER="$(cygpath -m "$claude")"
fi
export ORCA_VERSION
ORCA_VERSION=$("$python" -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$root/orca-plugin/orca-plugin.json")
cat > "$bin/claude" <<'SH'
#!/bin/bash
[[ "$*" = "plugin list --json" ]] || exit 99
printf '[{"id":"odd-flow@odd-flow","version":"0.3.0","installPath":"/not-used","readFromFolder":"%s","folderVersion":"%s"}]\n' "$CLAUDE_FOLDER" "$CLAUDE_VERSION"
SH
cat > "$bin/orca" <<'SH'
#!/bin/bash
[[ "$*" = "plugin list --json" ]] || exit 99
source_field=${ORCA_SOURCE-',"source":{"kind":"local-path","resolvedCommit":null}'}
printf '{"ok":true,"result":{"plugins":[{"pluginKey":"local.odd-flow-profiles","version":"%s","status":"%s","error":"%s"%s}%s]}}\n' "$ORCA_VERSION" "${ORCA_STATUS:-running}" "${ORCA_ERROR:-plugin local.odd-flow-profiles is errored after repeated failures}" "$source_field" "${ORCA_EXTRA:-}"
SH
chmod +x "$bin/claude" "$bin/orca"
if [[ -n "$windows" ]]; then
    for cli in claude orca; do
        printf '@"%s" "%s" %%*\r\n' "$(native "$(command -v sh)")" "$(native "$bin/$cli")" > "$bin/$cli.cmd"
    done
fi

check() {
    label=$1 expected=$2
    shift 2
    result=0
    PATH="$bin" "$python" -I "${check_root:-$root}/skills/odd-flow/scripts/install_check.py" "$@" > out 2> err || result=$?
    if [[ -n "$windows" ]]; then
        sed -i 's/\r$//' out err
    fi
    if [ "$result" -ne "$expected" ]; then
        printf 'FAIL %s: expected exit %s, got %s\n' "$label" "$expected" "$result" >&2
        cat out err >&2
        exit 1
    fi
}

assert_json() {
    "$python" -I - "$1" "$version" "$shown_claude" "$shown_codex_path" "$shown_agy" "$ORCA_VERSION" <<'PY'
import json
from pathlib import Path
import sys

case, version, folder, codex_path, agy, orca_version = sys.argv[1:]
lines = Path("out").read_text().splitlines()
assert len(lines) == 1, lines
assert not Path("err").read_text()
assert "worker-token-secret" not in lines[0]
report = json.loads(lines[0])
assert report["schema"] == "odd-flow.install-check/v1"
rows = {row["runtime"]: row for row in report["installs"]}
assert set(rows) == {"claude", "codex", "antigravity", "orca"}, rows
if case in ("orca-catalog", "orca-duplicate", "orca-commit-diff"):
    orca = {row["plugin_key"]: row for row in report["installs"] if row["runtime"] == "orca"}
    _, catalog_version, catalog_commit = Path("catalog-release").read_text().split()
    local_key = "local.odd-flow-profiles"
    catalog_key = "mirror.odd-flow-profiles" if case == "orca-duplicate" else "alvag.odd-flow-profiles"
    assert set(orca) == {local_key, catalog_key}, orca
    assert orca[local_key]["source"] == "folder", orca
    assert orca[local_key]["version"] == orca[local_key]["expected_version"] == "9.8.7", orca
    assert orca[local_key]["status"] == "in sync", orca
    assert orca[catalog_key]["source"] == "catalog", orca
    assert orca[catalog_key]["source_commit"] == (
        catalog_commit if case == "orca-catalog" else "different-commit"
    ), orca
    assert orca[catalog_key]["plugin_status"] == "idle", orca
    assert orca[catalog_key]["expected_version"] == catalog_version, orca
    if case == "orca-catalog":
        assert orca[local_key]["plugin_status"] == "disabled", orca
        assert orca[catalog_key]["version"] == catalog_version, orca
        assert orca[catalog_key]["status"] == "in sync", orca
        assert report["warnings"] == [], report
    elif case == "orca-commit-diff":
        assert orca[catalog_key]["version"] == catalog_version, orca
        assert orca[catalog_key]["expected_commit"] == catalog_commit, orca
        assert orca[catalog_key]["status"] == "commit differs", orca
    else:
        assert orca[catalog_key]["version"] == "0.0.1", orca
        assert orca[catalog_key]["status"] == "version differs", orca
        assert report["warnings"] == [
            "More than one ODD Flow Orca plugin copy is enabled; each copy runs a worker and a prompt hook."
        ], report
elif case in ("sync", "antigravity-drift"):
    legacy_report = {key: value for key, value in report.items()
                     if key not in ("session_state", "init_blocks", "hc", "herdr_app")}
    assert report.get("hc") == {"status": "not installed"}, report
    assert report.get("herdr_app") == {"status": "not installed"}, report
    assert report.get("init_blocks") == {
        "expected_mode": "organic", "mode_source": "default",
        "runtimes": [{"runtime": runtime, "status": "not installed"}
                     for runtime in ("claude", "codex", "antigravity")],
    }, report
    assert rows["orca"]["plugin_key"] == "local.odd-flow-profiles", rows["orca"]
    assert rows["orca"]["source"] == "folder", rows["orca"]
    legacy_report["installs"] = [
        {key: value for key, value in row.items() if key not in ("plugin_key", "source")}
        for row in report["installs"]
    ]
    expected = {
        "schema": "odd-flow.install-check/v1",
        "installs": [
            {"runtime": runtime, "status": "in sync", "path": path, "version": version,
             "expected_version": version, "files_differ": []}
            for runtime, path in (("claude", folder), ("codex", codex_path), ("antigravity", agy))
        ] + [
            {"runtime": "orca", "status": "in sync", "version": orca_version,
             "expected_version": orca_version, "plugin_status": "running"}
        ],
        "warnings": [],
    }
    if case == "antigravity-drift":
        antigravity = next(row for row in expected["installs"] if row["runtime"] == "antigravity")
        antigravity.update(status="files differ", files_differ=["hooks.json"])
    assert legacy_report == expected, legacy_report
    assert report.get("session_state") == {
        "session_bindings": 2, "prompt_sessions": 1, "session_modes": 3,
    }, report
elif case == "unrelated-session-root":
    assert report.get("session_state") == {
        "session_bindings": 2, "prompt_sessions": 0, "session_modes": 3,
    }, report
elif case == "unreadable-session-state":
    assert report.get("session_state") == {
        "status": "unreadable", "reason": "cannot scan session state directories",
    }, report
    assert all(row["status"] == "in sync" for row in rows.values()), rows
    assert "reason" not in report, report
elif case == "marketplace":
    assert rows["claude"]["status"] == "files differ", rows["claude"]
    assert rows["claude"]["path"] == str(Path(folder).with_name("claude-marketplace"))
    assert rows["claude"]["version"] == version
    assert rows["claude"]["files_differ"] == ["hooks.json"]
elif case == "extra-shipped":
    assert rows["codex"]["status"] == "files differ", rows["codex"]
    assert rows["codex"]["files_differ"] == ["skills/stale-skill/SKILL.md"]
elif case == "hostile-claude":
    assert rows["claude"]["status"] == "files differ", rows["claude"]
    assert rows["claude"]["path"] == str(Path(folder).with_name("claude-\u202efolder"))
    assert rows["claude"]["files_differ"] == ["skills/stale\n\u202escript"]
elif case == "shipped-directory-is-file":
    assert rows["codex"]["status"] == "unreadable", rows["codex"]
    assert rows["codex"]["reason"] == "cannot read shipped files", rows["codex"]
    assert "path" not in rows["codex"], rows["codex"]
elif case in ("orca-error", "orca-error-controls"):
    assert rows["orca"]["status"] == "in sync", rows["orca"]
    assert rows["orca"]["plugin_status"] == "errored"
    assert rows["orca"].get("plugin_error") == (
        "plugin local.odd-flow-profiles is errored after repeated failures"
    ), rows["orca"]
elif case == "orca-error-format":
    assert rows["orca"].get("plugin_error") == "plugin\u202e error\u200b", rows["orca"]
elif case == "orca-error-long":
    assert rows["orca"].get("plugin_error") == "x" * 200 + "tail", rows["orca"]
elif case == "cli-timeout":
    for runtime in ("claude", "orca"):
        assert rows[runtime]["status"] == "unreadable", rows[runtime]
        assert "timed out" in rows[runtime]["reason"] and "30" in rows[runtime]["reason"], rows[runtime]
        assert "path" not in rows[runtime]
    assert rows["codex"]["status"] == rows["antigravity"]["status"] == "in sync", rows
    blocks = report["init_blocks"]
    assert blocks.get("status") != "unreadable", blocks
    assert "expected_mode" in blocks, blocks
    assert blocks["runtimes"] == [{"runtime": runtime, "status": "not installed"}
                                  for runtime in ("claude", "codex", "antigravity")], blocks
elif case == "drift":
    assert rows["claude"]["status"] == "version differs"
    assert rows["codex"]["status"] == "files differ"
    assert rows["codex"]["files_differ"] == ["hooks/codex-hooks.json", "scripts/session-start.py"]
    assert rows["orca"]["status"] == "version differs"
    assert report["warnings"] == [
        "Claude Code 0.3.0: the Orca tokened marker requires odd-flow hooks 0.4.0 or newer."
    ]
elif case == "unreadable":
    assert rows["claude"]["status"] == rows["antigravity"]["status"] == "unreadable", rows
    assert rows["claude"]["reason"] and rows["antigravity"]["reason"]
    reason_text = rows["claude"]["reason"] + rows["antigravity"]["reason"]
    assert str(Path(folder).parent) not in reason_text
    assert "cli-secret" not in lines[0]
    assert "path" not in rows["claude"] and "path" not in rows["antigravity"]
    assert rows["codex"]["status"] == "files differ"
else:
    assert all(row["status"] == "not installed" for row in rows.values()), rows
    assert report.get("hc") == {"status": "not installed"}, report
    assert report.get("herdr_app") == {"status": "not installed"}, report
    assert report.get("session_state") == {
        "session_bindings": 0, "prompt_sessions": 0, "session_modes": 0,
    }, report
    assert [row["status"] for row in report["init_blocks"]["runtimes"]] == ["not installed"] * 3, report
PY
}

init_script=$("$python" -I -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' \
    "$root/skills/odd-flow/scripts/init.py")
rerun_codex=$("$python" -I -c 'import shlex, sys; print(shlex.join(["python3", sys.argv[1], "plan", "--runtime", "codex"]))' \
    "$init_script")

assert_init() {
    "$python" -I - "$1" "$init_script" "$symlink_init" <<'PY'
import json
import os
from pathlib import Path
import shlex
import sys

case, init_script, symlink_init = sys.argv[1:]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
blocks, warnings = report["init_blocks"], report["warnings"]
home = Path(os.environ["HOME"])
codex_file = str(home / ".codex/AGENTS.md")
rerun = "re-run /odd-flow init: " + shlex.join(["python3", init_script, "plan", "--runtime", "codex"])
absent = [{"runtime": runtime, "status": "not installed"} for runtime in ("claude", "codex", "antigravity")]
if case == "mode-unreadable":
    assert blocks == {"status": "unreadable", "reason": "cannot resolve orchestrator mode"}, blocks
    assert warnings == [], warnings
elif case == "unreadable":
    reasons = {
        "claude": "instructions file is a symlink",
        "codex": "the file has an unbalanced odd-flow marker; fix it by hand first",
        "antigravity": "cannot read instructions file",
    }
    expected_rows = [
        {"runtime": runtime, "status": "unreadable", "reason": reason}
        for runtime, reason in reasons.items()
    ]
    if not symlink_init:
        del reasons["claude"]
        expected_rows[0] = absent[0]
    assert blocks["runtimes"] == expected_rows, blocks
    assert len(warnings) == len(reasons), warnings
    for (runtime, reason), warning in zip(reasons.items(), warnings):
        assert reason in warning and warning.endswith(f"--runtime {runtime}"), warning
        assert str(home) not in warning, warning
else:
    mode = "full-delegation" if case == "in-sync" else "organic"
    assert blocks["expected_mode"] == mode, blocks
    assert blocks["mode_source"] == ("default" if case == "none" else "profile p"), blocks
    row = {"runtime": "codex", "path": codex_file}
    if case == "none":
        row = absent[1]
        expected_warnings = []
    elif case == "in-sync":
        row.update(status="in sync", installed_mode="full-delegation")
        expected_warnings = []
    elif case == "mode-differs":
        row.update(status="mode differs", installed_mode="full-delegation", expected_mode="organic")
        expected_warnings = [
            "Codex init block: installed for full-delegation mode, but the resolved mode is organic; " + rerun
        ]
    else:
        row.update(status="block differs", installed_mode="unknown", expected_mode="organic")
        expected_warnings = [
            "Codex init block: matches no mode asset, and the resolved mode is organic; " + rerun
        ]
    assert blocks["runtimes"] == [absent[0], row, absent[2]], blocks
    assert warnings == expected_warnings, warnings
PY
}

assert_session() {
    "$python" -I - "$1" "$2" <<'PY'
import json
import os
from pathlib import Path
import sys

case, source = sys.argv[1:]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
blocks, warnings = report["init_blocks"], report["warnings"]
row = {"runtime": "codex", "path": str(Path(os.environ["HOME"]) / ".codex/AGENTS.md")}
expected = {"session_only": True, "session_mode": "organic", "session_mode_source": source}
expected_warnings = []
if case == "unresolved":
    expected["persistent_mode_error"] = "cannot resolve persistent orchestrator mode"
    row.update(status="installed", installed_mode="full-delegation")
else:
    expected.update(expected_mode="full-delegation", mode_source="profile p")
    if case == "in-sync":
        row.update(status="in sync", installed_mode="full-delegation")
    elif case == "mode-differs":
        row.update(status="mode differs", installed_mode="organic", expected_mode="full-delegation")
        expected_warnings = [
            "Codex init block: installed for organic mode, but the persistent mode is full-delegation; "
            "the current organic mode is session-only"
        ]
    else:
        row.update(status="block differs", installed_mode="unknown", expected_mode="full-delegation")
        expected_warnings = [
            "Codex init block: matches no mode asset, and the persistent mode is full-delegation; "
            "the current organic mode is session-only"
        ]
runtimes = blocks.pop("runtimes")
assert blocks == expected, blocks
assert runtimes == [
    {"runtime": "claude", "status": "not installed"}, row,
    {"runtime": "antigravity", "status": "not installed"},
], runtimes
assert warnings == expected_warnings, warnings
PY
}

refute_output() {
    if grep -E "$1" out; then
        printf 'FAIL unexpected output: %s\n' "$1" >&2
        exit 1
    fi
}

# The checkout and the catalog intentionally disagree about the newest version.
check_root="$scratch/orca-checkout"
copy_install "$check_root"
mkdir -p "$check_root/orca-plugin"
printf '{"version":"9.8.7"}\n' > "$check_root/orca-plugin/orca-plugin.json"
cp "$root/orca-catalog.json" "$check_root/orca-catalog.json"
"$python" -I - "$check_root/orca-catalog.json" > catalog-release <<'PYTHON'
import json
import sys

plugin, = json.load(open(sys.argv[1]))["plugins"]
release = plugin["releases"][0]
print(plugin["id"], release["version"], release["commit"])
PYTHON
read -r catalog_key catalog_version catalog_commit < catalog-release
if [[ -n "$windows" ]]; then
    catalog_commit=${catalog_commit%$'\r'}
fi
ORCA_VERSION="$catalog_version" ORCA_SOURCE= check human-orca-no-source 1
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: version differs (ODD Flow Orca plugin $catalog_version; checkout ODD Flow Orca plugin 9.8.7; Orca status: running; source: folder)" out
catalog_row=',{"pluginKey":"%s","version":"%s","status":"idle","source":{"kind":"marketplace","resolvedCommit":"%s","marketplace":{"resolvedCommit":"different-commit"}}},{"pluginKey":"example.unrelated","version":"0.0.1","status":"running"}'
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" "$catalog_commit") check orca-catalog 0 --json
assert_json orca-catalog
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" different-commit) check orca-commit-diff 1 --json
assert_json orca-commit-diff
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" different-commit) check human-orca-commit-diff 1
grep -Fx "ODD Flow Orca plugin [$catalog_key]: commit differs (ODD Flow Orca plugin $catalog_version; Orca status: idle; source: catalog; commit: different-commit; catalog commit: $catalog_commit)" out
cp "$check_root/orca-catalog.json" "$scratch/catalog-original.json"
"$python" -I - "$check_root/orca-catalog.json" <<'PYTHON'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
catalog = json.loads(path.read_bytes())
del catalog["plugins"][0]["releases"][0]["commit"]
path.write_text(json.dumps(catalog))
PYTHON
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" "$catalog_commit") check human-orca-no-release-commit 0
grep -Fx "ODD Flow Orca plugin [$catalog_key]: in sync (ODD Flow Orca plugin $catalog_version; Orca status: idle; source: catalog; commit: unknown)" out || { cat out >&2; exit 1; }
mv "$scratch/catalog-original.json" "$check_root/orca-catalog.json"
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" '') check human-orca-no-installed-commit 0
grep -Fx "ODD Flow Orca plugin [$catalog_key]: in sync (ODD Flow Orca plugin $catalog_version; Orca status: idle; source: catalog; commit: unknown)" out
ORCA_VERSION=9.8.7 ORCA_EXTRA=$(printf "$catalog_row" mirror.odd-flow-profiles 0.0.1 different-commit) check orca-duplicate 1 --json
assert_json orca-duplicate
ORCA_VERSION=9.8.7 ORCA_EXTRA=$(printf "$catalog_row" mirror.odd-flow-profiles 0.0.1 different-commit) check human-orca-duplicate 1
grep -Fx "ODD Flow Orca plugin [mirror.odd-flow-profiles]: version differs (ODD Flow Orca plugin 0.0.1; catalog ODD Flow Orca plugin $catalog_version; Orca status: idle; source: catalog; commit: different-commit)" out
grep -Fx 'Warning: More than one ODD Flow Orca plugin copy is enabled; each copy runs a worker and a prompt hook.' out
ORCA_VERSION=9.8.7 ORCA_STATUS=errored ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" "$catalog_commit") check human-orca-errored-dup 0
grep -Fx 'Warning: More than one ODD Flow Orca plugin copy is enabled; each copy runs a worker and a prompt hook.' out
ORCA_VERSION=9.8.7 ORCA_STATUS=invalid_status ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" "$catalog_commit") check human-orca-invalid-status 3
grep -F '[local.odd-flow-profiles]: unreadable (invalid Orca plugin status)' out
if grep -F 'More than one ODD Flow Orca plugin copy' out; then
    exit 1
fi

mv "$check_root/orca-catalog.json" "$scratch/catalog-original.json"
ORCA_VERSION=9.8.7 ORCA_STATUS=disabled ORCA_ERROR=' ' ORCA_EXTRA=$(printf "$catalog_row" "$catalog_key" "$catalog_version" "$catalog_commit") check human-orca-no-catalog 3
grep -F "[$catalog_key]: unreadable (cannot read newest release from orca-catalog.json)" out
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin 9.8.7; Orca status: disabled; source: folder)" out
mv "$scratch/catalog-original.json" "$check_root/orca-catalog.json"
unset check_root

cp -R "$HOME" "$scratch/before"
check sync 0 --json
assert_json sync
check human 0
grep -Fx "Claude Code: in sync [$shown_claude] (odd-flow $version)" out
grep -Fx "Codex: in sync [$shown_codex_path] (odd-flow $version)" out
grep -Fx "Antigravity: in sync [$shown_agy] (odd-flow $version)" out
! grep -F 'Hint:' out || exit 1
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin $ORCA_VERSION; Orca status: running; source: folder)" out
grep -F 'ignored' out
grep -Fx 'Session state: 2 session binding(s), 1 prompt-hook record(s), 3 mode-notice record(s)' out
grep -Fx 'hc: not installed; herdr-app: not installed' out
diff -r "$scratch/before" "$HOME"

printf '\n' >> "$agy/hooks.json"
check antigravity-drift 1 --json
assert_json antigravity-drift
check human-antigravity-drift 1
hint_tail='On Windows, close Antigravity sessions and editors that have %USERPROFILE%\.gemini open first. If the rename fails with "Access is denied", the folder may still be in use.'
grep -Fx "Hint: to reinstall for Antigravity, run \`agy plugin install $(hint_path "$shown_checkout")\`. $hint_tail" out || {
    echo 'FAIL human-antigravity-drift: missing reinstall hint' >&2
    exit 1
}

quirky="$scratch/it${quote}s \$x \`y  z"
copy_checkout "$quirky"
shown_quirky=$(native "$(CDPATH= cd -- "$quirky" && pwd -P)")
check_root=$(native "$quirky") check human-hint-quoting 1
grep -Fx "Hint: to reinstall for Antigravity, run \`agy plugin install $(hint_path "$shown_quirky")\`. $hint_tail" out || {
    echo 'FAIL human-hint-quoting: reinstall hint does not quote the checkout path' >&2
    exit 1
}

format_dir="$scratch/format$(printf '\342\200\213')dir"
copy_checkout "$format_dir"
check_root=$(native "$format_dir") check human-hint-format-path 1
grep -Fx "Hint: to reinstall for Antigravity, run \`agy plugin install <odd-flow checkout path>\`. $hint_tail" out || {
    echo 'FAIL human-hint-format-path: expected the placeholder for a path with format characters' >&2
    exit 1
}

unreadable_checkout="$scratch/unreadable-checkout"
copy_checkout "$unreadable_checkout"
rm -r "$unreadable_checkout/hooks"
printf 'not a directory\n' > "$unreadable_checkout/hooks"
check_root=$(native "$unreadable_checkout") check human-hint-unreadable-checkout 3
grep -Fx 'Antigravity: unreadable (cannot read checkout files)' out
grep -Fx 'Checkout: unreadable (cannot read checkout files)' out
if grep -F 'Hint:' out; then
    exit 1
fi

"$python" -I - "$root/skills/odd-flow/scripts/install_check.py" <<'PY'
import os
import runpy
import sys
from unittest.mock import patch

shell_quoted_path = runpy.run_path(sys.argv[1])["shell_quoted_path"]
placeholder = "<odd-flow checkout path>"
cases = {
    "posix": [
        ("/tmp/odd-flow", "/tmp/odd-flow"),
        ("/tmp/it's $x `y  z", "'/tmp/it'\"'\"'s $x `y  z'"),
        ("/tmp/a\u200bb", placeholder),
        ("/tmp/a\tb", placeholder),
        ("/tmp/a\u00a0b", placeholder),
    ],
    "nt": [
        ("C:\\odd-flow", "'C:\\odd-flow'"),
        ("C:\\it's $x `y  z", "'C:\\it''s $x `y  z'"),
        ("C:\\\u2018\u2019\u201a\u201b", "'C:\\\u2018\u2018\u2019\u2019\u201a\u201a\u201b\u201b'"),
        ("C:\\a\u200bb", placeholder),
        ("C:\\a\tb", placeholder),
        ("C:\\a\u00a0b", placeholder),
    ],
}
for name, pairs in cases.items():
    with patch.object(os, "name", name):
        for path, expected in pairs:
            assert shell_quoted_path(path) == expected, (name, path, shell_quoted_path(path))
PY
cp "$root/hooks.json" "$agy/hooks.json"

ORCA_EXTRA=',5,{"pluginKey":123,"version":"0.0.1","status":"running"}' check orca-malformed-entry 0 --json
assert_json sync
ORCA_EXTRA=',5,{"pluginKey":123,"version":"0.0.1","status":"running"}' check human-orca-malformed-entry 0
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin $ORCA_VERSION; Orca status: running; source: folder)" out

cp "$bin/orca" "$scratch/orca-fake"
cp "$bin/claude" "$scratch/claude-fake"
cat > "$bin/orca" <<'SH'
#!/bin/bash
printf '%s\n' "$ORCA_RESPONSE"
SH
ORCA_RESPONSE='{"ok":true,"result":{"plugins":[5,{"pluginKey":123}]}}' check human-orca-only-malformed 0
grep -Fx 'ODD Flow Orca plugin: not installed' out
for response in '{"ok":true,"result":{"plugins":{}}}' '{"ok":false,"result":{"plugins":[]}}'; do
    ORCA_RESPONSE="$response" check human-orca-invalid-list 3
    grep -Fx 'ODD Flow Orca plugin: unreadable (cannot read plugin list)' out
done
cp "$scratch/orca-fake" "$bin/orca"
cat > "$bin/claude" <<'SH'
#!/bin/bash
printf '[{"id":"odd-flow@odd-flow"},5]\n'
SH
check human-claude-malformed-entry 3
grep -Fx 'Claude Code: unreadable (cannot read plugin list)' out
cp "$scratch/claude-fake" "$bin/claude"

if [[ -n "$windows" ]]; then
    echo 'SKIP unreadable unrelated session root: chmod 400 does not remove Windows directory access'
elif [ "$(id -u)" -ne 0 ]; then
    unrelated_config="$HOME/unrelated-config"
    unrelated_data="$unrelated_config/plugins/data"
    mkdir -p "$unrelated_data/other-plugin"
    chmod 400 "$unrelated_data"
    CLAUDE_CONFIG_DIR="$unrelated_config" check unrelated-session-root 0 --json
    chmod 700 "$unrelated_data"
    assert_json unrelated-session-root
else
    echo 'SKIP unreadable unrelated session root (running as root)'
fi

printf 'not a directory\n' > "$codex_data/prompt-sessions"
check unreadable-session-state 0 --json
assert_json unreadable-session-state
check human-unreadable-session-state 0
grep -Fx 'Session state: unreadable (cannot scan session state directories)' out
rm "$codex_data/prompt-sessions"

if [[ -n "$windows" ]]; then
    echo 'SKIP hostile Claude filename: Windows filenames cannot contain newlines'
else
    hostile_claude=$(printf '%s/claude-\342\200\256folder' "$HOME")
    hostile_name=$(printf 'stale\n\342\200\256script')
    cp -R "$claude" "$hostile_claude"
    touch "$hostile_claude/skills/$hostile_name"
    CLAUDE_FOLDER="$hostile_claude" check hostile-claude 1 --json
    assert_json hostile-claude
    CLAUDE_FOLDER="$hostile_claude" check human-hostile-claude 1
    grep -Fx "Claude Code: files differ [$claude] (odd-flow $version): skills/stale script" out
fi

cp "$bin/claude" "$scratch/claude-folder"
cp -R "$claude" "$HOME/claude-marketplace"
printf '\n' >> "$HOME/claude-marketplace/hooks.json"
cat > "$bin/claude" <<'SH'
#!/bin/bash
[[ "$*" = "plugin list --json" ]] || exit 99
printf '[{"id":"odd-flow@odd-flow","version":"%s","installPath":"%s/claude-marketplace"}]\n' "$CLAUDE_VERSION" "${CLAUDE_FOLDER%/*}"
SH
check marketplace 1 --json
assert_json marketplace
cp "$scratch/claude-folder" "$bin/claude"

mkdir -p "$codex_install/skills/stale-skill"
printf -- '---\nname: stale\n---\n' > "$codex_install/skills/stale-skill/SKILL.md"
check extra-shipped 1 --json
assert_json extra-shipped
rm -r "$codex_install/skills/stale-skill"

mv "$codex_install/hooks" "$scratch/codex-hooks"
printf 'not a directory\n' > "$codex_install/hooks"
check shipped-directory-is-file 3 --json
assert_json shipped-directory-is-file
rm "$codex_install/hooks"
mv "$scratch/codex-hooks" "$codex_install/hooks"

export ORCA_STATUS=errored
check orca-error 0 --json
assert_json orca-error
check human-orca-error 0
grep -F 'Orca status: errored; source: folder; plugin local.odd-flow-profiles is errored after repeated failures' out
export ORCA_ERROR='\nplugin local.odd-flow-profiles is errored\r\n\t after\u001b\u009b repeated\u2028failures\u007f'
check orca-error-controls 0 --json
assert_json orca-error-controls
check human-orca-error-controls 0
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin $ORCA_VERSION; Orca status: errored; source: folder; plugin local.odd-flow-profiles is errored after repeated failures)" out
grep -F 'Orca reports its listed version, state, and any error for a non-running plugin.' out
export ORCA_ERROR='plugin\u202e error\u200b'
check orca-error-format 0 --json
assert_json orca-error-format
check human-orca-error-format 0
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin $ORCA_VERSION; Orca status: errored; source: folder; plugin error)" out
error_prefix=$(printf '%200s' '' | tr ' ' x)
export ORCA_ERROR="${error_prefix}tail"
check orca-error-long 0 --json
assert_json orca-error-long
check human-orca-error-long 0
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: in sync (ODD Flow Orca plugin $ORCA_VERSION; Orca status: errored; source: folder; ${error_prefix}...)" out
unset ORCA_ERROR
unset ORCA_STATUS

result=0
PATH="$bin" "$python" -I - "$root/skills/odd-flow/scripts/install_check.py" --json > out 2> err <<'PY' || result=$?
import runpy
import subprocess
import sys
from unittest.mock import patch


original_run = subprocess.run


def timed_out(command, *args, **kwargs):
    if command[1:4] != ["plugin", "list", "--json"]:
        return original_run(command, *args, **kwargs)
    timeout = kwargs.get("timeout")
    assert timeout == 30, (command, timeout)
    raise subprocess.TimeoutExpired(command, timeout)


sys.argv.pop(0)
with patch("subprocess.run", side_effect=timed_out):
    runpy.run_path(sys.argv[0], run_name="__main__")
PY
if [ "$result" -ne 3 ]; then
    printf 'FAIL cli-timeout: expected exit 3, got %s\n' "$result" >&2
    cat out err >&2
    exit 1
fi
assert_json cli-timeout

CLAUDE_VERSION=0.3.0
orca_checkout_version=$ORCA_VERSION
ORCA_VERSION=0.0.1
printf '\n' >> "$codex_install/hooks/codex-hooks.json"
rm "$codex_install/scripts/session-start.py"
check drift 1 --json
assert_json drift
check human-drift 1
grep -Fx "Claude Code: version differs [$shown_claude] (odd-flow $CLAUDE_VERSION; checkout odd-flow $version)" out
grep -Fx "ODD Flow Orca plugin [local.odd-flow-profiles]: version differs (ODD Flow Orca plugin $ORCA_VERSION; checkout ODD Flow Orca plugin $orca_checkout_version; Orca status: running; source: folder)" out
grep -Fx "Warning: Claude Code (odd-flow $CLAUDE_VERSION): the Orca tokened marker requires odd-flow hooks 0.4.0 or newer." out
grep -Fx "Codex: files differ [$shown_codex_path] (odd-flow $version): hooks/codex-hooks.json, scripts/session-start.py" out

cat > "$bin/claude" <<'SH'
#!/bin/bash
printf 'cli-secret\n' >&2
printf 'invalid JSON\n'
SH
rm "$agy/.antigravity-plugin/plugin.json"
mkdir "$agy/.antigravity-plugin/plugin.json"
check unreadable 3 --json
assert_json unreadable
check human-antigravity-unreadable 3
grep -F "Hint: to reinstall for Antigravity, run \`agy plugin install $(hint_path "$shown_checkout")\`." out || {
    echo 'FAIL human-antigravity-unreadable: missing reinstall hint with checkout path' >&2
    exit 1
}

bin="$scratch/empty-bin"
set_home "$scratch/missing-home"
check absent 0 --json
assert_json absent

decoy="$scratch/decoy-home"
copy_install "$decoy/.codex/plugins/cache/odd-flow/odd-flow/$version"
copy_install "$decoy/.gemini/config/plugins/odd-flow"
printf '<!-- odd-flow:core -->\ndecoy\n<!-- /odd-flow:core -->\n' > "$decoy/.codex/AGENTS.md"
cp -R "$decoy" "$scratch/decoy-before"
(
    unset CLAUDE_CONFIG_DIR CODEX_HOME
    isolated_home="$HOME"
    if [[ -n "$windows" ]]; then
        export HOME="$decoy"
    else
        export USERPROFILE="$decoy"
    fi
    check isolated-home 0 --json
    assert_json absent
    "$python" -I "$root/skills/odd-flow/scripts/init.py" apply --runtime codex --mode organic > /dev/null
    test -f "$isolated_home/.codex/AGENTS.md"
    diff -r "$scratch/decoy-before" "$decoy"
)

set_home "$(printf '%s/init-\342\200\256home' "$scratch")"
unset CLAUDE_CONFIG_DIR CODEX_HOME
mkdir -p "$HOME/.claude" "$ODD_FLOW_HOME"
printf 'My own rules.\n' > "$HOME/.claude/CLAUDE.md"
shown_codex_file=$(native "$scratch/init-home/.codex/AGENTS.md")
symlink_init=

check init-none 0 --json
assert_init none
check human-init-none 0
grep -Fx 'Init blocks: none installed' out

assert_claude_init_unreadable() {
    PATH="$bin" "$python" -I - "$root/skills/odd-flow/scripts/install_check.py" "$1" <<'PY'
import json
import subprocess
import sys

script, reason = sys.argv[1:]
try:
    done = subprocess.run([sys.executable, "-I", script, "--json"], capture_output=True, timeout=5)
except subprocess.TimeoutExpired:
    sys.exit(f"install check timed out; expected: {reason}")
assert done.returncode == 0 and not done.stderr, (done.returncode, done.stderr)
report = json.loads(done.stdout)
row = next(row for row in report["init_blocks"]["runtimes"] if row["runtime"] == "claude")
assert row == {"runtime": "claude", "status": "unreadable", "reason": reason}, row
print(f"PASS Claude init block is unreadable: {reason}")
PY
}

init_read_fail=0
claude_instructions="$HOME/.claude/CLAUDE.md"
if [[ -n "$windows" ]]; then
    echo 'SKIP FIFO instructions file: Windows has no filesystem FIFOs'
    echo 'SKIP inaccessible instructions directory: chmod 000 does not remove Windows directory access'
else
    rm -- "$claude_instructions"
    mkfifo "$claude_instructions"
    assert_claude_init_unreadable 'instructions file is not a regular file' || init_read_fail=1
    rm -- "$claude_instructions"
    printf 'My own rules.\n' > "$claude_instructions"
    if [[ $(id -u) == 0 ]]; then
        echo 'SKIP inaccessible instructions directory (running as root)'
    else
        trap 'chmod 700 "$HOME/.claude"; rm -rf -- "$scratch"' EXIT
        chmod 000 "$HOME/.claude"
        assert_claude_init_unreadable 'cannot read instructions file' || init_read_fail=1
        chmod 700 "$HOME/.claude"
        trap 'rm -rf -- "$scratch"' EXIT
    fi
fi
test "$init_read_fail" -eq 0

# An unresolvable home directory leaves every init block unreadable without failing the report.
result=0
PATH="$bin" "$python" -I - "$root/skills/odd-flow/scripts/install_check.py" --json > out 2> err <<'PY' || result=$?
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

original_home = Path.home.__func__


def unresolvable_home(cls):
    # The install rows need a home directory too; fail only the init-block lookup.
    frame = sys._getframe(1)
    while frame is not None:
        if frame.f_code.co_name == "check_init_blocks":
            raise RuntimeError("Could not determine home directory.")
        frame = frame.f_back
    return original_home(cls)


sys.argv.pop(0)
with patch.object(Path, "home", classmethod(unresolvable_home)):
    runpy.run_path(sys.argv[0], run_name="__main__")
PY
if [ "$result" -ne 0 ]; then
    printf 'FAIL init-no-home: expected exit 0, got %s\n' "$result" >&2
    cat out err >&2
    exit 1
fi
"$python" -I - <<'PY'
import json
from pathlib import Path

assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
assert report["init_blocks"]["runtimes"] == [
    {"runtime": runtime, "status": "unreadable", "reason": "cannot read instructions file"}
    for runtime in ("claude", "codex", "antigravity")
], report
assert len(report["warnings"]) == 3, report
PY

set_mode() {
    printf '{"default":"p","profiles":{"p":{}},"workflow":{"p":{"orchestratorMode":"%s"}}}\n' "$1" \
        > "$ODD_FLOW_HOME/profiles.json"
}
set_mode full-delegation
"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex > /dev/null
check init-in-sync 0 --json
assert_init in-sync
check human-init-in-sync 0
grep -Fx "  Codex: in sync [$shown_codex_file] (installed mode: full-delegation)" out
if grep -F 'Warning:' out; then
    exit 1
fi

set_mode organic
cp -R "$HOME" "$scratch/init-before"
check init-mode-differs 0 --json
assert_init mode-differs
check human-init-mode-differs 0
grep -Fx "  Codex: mode differs [$shown_codex_file] (installed mode: full-delegation; expected mode: organic)" out
grep -Fx "Warning: Codex init block: installed for full-delegation mode, but the resolved mode is organic; re-run /odd-flow init: $rerun_codex" out
diff -r "$scratch/init-before" "$HOME"

printf '<!-- odd-flow:core -->\nedited by hand\n<!-- /odd-flow:core -->\n' > "$HOME/.codex/AGENTS.md"
check init-block-differs 0 --json
assert_init block-differs
check human-init-block-differs 0
grep -Fx "  Codex: block differs [$shown_codex_file] (installed mode: unknown; expected mode: organic)" out
grep -Fx "Warning: Codex init block: matches no mode asset, and the resolved mode is organic; re-run /odd-flow init: $rerun_codex" out

# Session-only overrides are compared against the persistent mode and never suggest init.
set_mode full-delegation
"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex > /dev/null
cp -R "$HOME" "$scratch/session-before"
env_source='env ODD_ORCHESTRATOR_MODE'
ODD_ORCHESTRATOR_MODE=organic check session-env-in-sync 0 --json
assert_session in-sync "$env_source"
ODD_ORCHESTRATOR_MODE=organic check human-session-env-in-sync 0
grep -Fx "  Current mode: organic ($env_source) is session-only; comparing against persistent mode: full-delegation (profile p)" out
grep -Fx "  Codex: in sync [$shown_codex_file] (installed mode: full-delegation)" out
refute_output 'Warning:|re-run|init\.py'
diff -r "$scratch/session-before" "$HOME"

CLAUDE_CODE_SESSION_ID=s1 "$python" -I "$root/skills/odd-flow/scripts/profile.py" session-mode organic > /dev/null
CLAUDE_CODE_SESSION_ID=s1 check session-binding-in-sync 0 --json
assert_session in-sync 'session (CLAUDE_CODE_SESSION_ID)'
CLAUDE_CODE_SESSION_ID=s1 check human-session-binding-in-sync 0
grep -Fx '  Current mode: organic (session (CLAUDE_CODE_SESSION_ID)) is session-only; comparing against persistent mode: full-delegation (profile p)' out
grep -Fx "  Codex: in sync [$shown_codex_file] (installed mode: full-delegation)" out
refute_output 'Warning:|re-run|init\.py'

"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex --mode organic > /dev/null
ODD_ORCHESTRATOR_MODE=organic check session-mode-differs 0 --json
assert_session mode-differs "$env_source"
CLAUDE_CODE_SESSION_ID=s1 check session-binding-mode-differs 0 --json
assert_session mode-differs 'session (CLAUDE_CODE_SESSION_ID)'
ODD_ORCHESTRATOR_MODE=organic check human-session-mode-differs 0
grep -Fx "  Current mode: organic ($env_source) is session-only; comparing against persistent mode: full-delegation (profile p)" out
grep -Fx "  Codex: mode differs [$shown_codex_file] (installed mode: organic; expected mode: full-delegation)" out
grep -Fx 'Warning: Codex init block: installed for organic mode, but the persistent mode is full-delegation; the current organic mode is session-only' out
refute_output 're-run|init\.py'

printf '{"default":"p","profiles":{"p":{},"p_org":{},"p_implicit":{}},"workflow":{"p":{"orchestratorMode":"full-delegation"},"p_org":{"orchestratorMode":"organic"}}}\n' \
    > "$ODD_FLOW_HOME/profiles.json"

check_session_profile() {
    local selection=$1 source=$2
    check "session-profile-$selection" 0 --json
    assert_session mode-differs "$source"
    check "human-session-profile-$selection" 0
    grep -Fx "  Current mode: organic ($source) is session-only; comparing against persistent mode: full-delegation (profile p)" out
    grep -Fx "  Codex: mode differs [$shown_codex_file] (installed mode: organic; expected mode: full-delegation)" out
    grep -Fx 'Warning: Codex init block: installed for organic mode, but the persistent mode is full-delegation; the current organic mode is session-only' out
    refute_output 're-run /odd-flow init|init\.py'
}

ODD_PROFILE=p_org check_session_profile env 'profile p_org'
CLAUDE_CODE_SESSION_ID=profile-test "$python" -I "$root/skills/odd-flow/scripts/profile.py" use p_org > /dev/null
CLAUDE_CODE_SESSION_ID=profile-test check_session_profile binding 'profile p_org'
CLAUDE_CODE_SESSION_ID=profile-test "$python" -I "$root/skills/odd-flow/scripts/profile.py" use p_implicit > /dev/null
CLAUDE_CODE_SESSION_ID=profile-test check_session_profile implicit default

printf '<!-- odd-flow:core -->\nedited by hand\n<!-- /odd-flow:core -->\n' > "$HOME/.codex/AGENTS.md"
ODD_ORCHESTRATOR_MODE=organic check session-block-differs 0 --json
assert_session block-differs "$env_source"

"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex > /dev/null
printf 'not json\n' > "$ODD_FLOW_HOME/profiles.json"
ODD_ORCHESTRATOR_MODE=organic check session-unresolved 0 --json
assert_session unresolved "$env_source"
ODD_ORCHESTRATOR_MODE=organic check human-session-unresolved 0
grep -Fx "  Current mode: organic ($env_source) is session-only; persistent mode could not be resolved" out
grep -Fx "  Codex: installed [$shown_codex_file] (installed mode: full-delegation)" out
refute_output 'Warning:|re-run|init\.py'
set_mode organic

mkdir -p "$HOME/.gemini"
if link_fixture -f "$HOME/.codex/AGENTS.md" "$HOME/.claude/CLAUDE.md"; then
    symlink_init=1
else
    echo 'SKIP symlinked instructions file: native symlinks are unavailable on Windows'
fi
printf '<!-- odd-flow:core -->\n' > "$HOME/.codex/AGENTS.md"
printf '\377\n' > "$HOME/.gemini/GEMINI.md"
check init-unreadable 0 --json
assert_init unreadable
check human-init-unreadable 0
if [[ -n "$symlink_init" ]]; then
    grep -Fx '  Claude Code: unreadable (instructions file is a symlink)' out
    grep -F 'Warning: Claude Code init block: unreadable (instructions file is a symlink)' out
fi
set_mode full-delegation
ODD_ORCHESTRATOR_MODE=organic check human-session-unreadable 0
if [[ -n "$symlink_init" ]]; then
    grep -Fx 'Warning: Claude Code init block: unreadable (instructions file is a symlink); fix the file' out
fi
refute_output 're-run|init\.py'

printf 'not json\n' > "$ODD_FLOW_HOME/profiles.json"
check init-mode-unreadable 0 --json
assert_init mode-unreadable
check human-init-mode-unreadable 0
grep -Fx 'Init blocks: unreadable (cannot resolve orchestrator mode)' out

# Unsafe or ambiguous instructions files are unreadable; non-target files are ignored.
set_mode organic
rm -rf -- "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"
if link_fixture "$HOME/missing-target" "$HOME/.claude/CLAUDE.md"; then
    symlink_init=1
else
    symlink_init=
    touch "$HOME/.claude/CLAUDE.md"
    echo 'SKIP dangling instructions symlink: native symlinks are unavailable on Windows'
fi
printf '<!-- odd-flow:core -->\none\n<!-- /odd-flow:core -->\n<!-- odd-flow:core -->\ntwo\n<!-- /odd-flow:core -->\n' \
    > "$HOME/.codex/AGENTS.md"
mkdir "$HOME/.gemini/GEMINI.md"
printf '<!-- odd-flow:core -->\nstale\n<!-- /odd-flow:core -->\n' > "$HOME/.claude/OTHER.md"
check init-unreadable-edge 0 --json
"$python" -I - "$symlink_init" <<'PY'
import json
from pathlib import Path
import sys

assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
reasons = {
    "claude": "instructions file is a symlink",
    "codex": "the file has more than one odd-flow block; fix it by hand first",
    "antigravity": "instructions file is not a regular file",
}
expected_rows = [
    {"runtime": runtime, "status": "unreadable", "reason": reason}
    for runtime, reason in reasons.items()
]
if not sys.argv[1]:
    del reasons["claude"]
    expected_rows[0] = {"runtime": "claude", "status": "not installed"}
assert report["init_blocks"]["runtimes"] == expected_rows, report
assert len(report["warnings"]) == len(reasons), report
assert "OTHER.md" not in json.dumps(report), report
PY

# Session overrides never replace the persistent mode of the default profile.
printf '{"default":"p_full","profiles":{"p_full":{},"p_org":{}},"workflow":{"p_full":{"orchestratorMode":"full-delegation"}}}\n' \
    > "$ODD_FLOW_HOME/profiles.json"
rm -r -- "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"
"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex > /dev/null
ORCA_PANE_KEY=pane1 "$python" -I "$root/skills/odd-flow/scripts/profile.py" session-mode organic > /dev/null
ODD_PROFILE=p_org ORCA_PANE_KEY=pane1 ODD_ORCHESTRATOR_MODE=organic check session-multi-override 0 --json
"$python" -I - <<'PY'
import json
from pathlib import Path

assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
blocks = report["init_blocks"]
assert blocks["expected_mode"] == "full-delegation", blocks
assert blocks["mode_source"] == "profile p_full", blocks
assert report["warnings"] == [], report
PY

# Probe hc and herdr-app from PATH with read-only checks.
hc_bin="$scratch/hc-bin"
mkdir -p "$hc_bin"
export HC_LOG="$scratch/hc.log" HERDR_LOG="$scratch/herdr.log"
cat > "$hc_bin/hc" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HC_LOG"
case "$*" in
    --version)
        if [ -n "${HC_VERSION_STDERR:-}" ]; then
            printf '%s\n' "$HC_VERSION_STDERR" >&2
        fi
        if [ -n "${HC_VERSION_OUT:-}" ]; then
            printf '%s\n' "$HC_VERSION_OUT"
        fi
        exit "${HC_VERSION_EXIT:-0}"
        ;;
    "server status --json")
        if [ -n "${HC_CORE_STDERR:-}" ]; then
            printf '%s\n' "$HC_CORE_STDERR" >&2
        fi
        if [ -n "${HC_CORE_OUT:-}" ]; then
            printf '%s\n' "$HC_CORE_OUT"
        fi
        exit "${HC_CORE_EXIT:-0}"
        ;;
    *)
        exit 99
        ;;
esac
SH
cat > "$hc_bin/herdr-app" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$*" in
    --version)
        if [ -n "${HERDR_VERSION_STDERR:-}" ]; then
            printf '%s\n' "$HERDR_VERSION_STDERR" >&2
        fi
        if [ -n "${HERDR_VERSION_OUT:-}" ]; then
            printf '%s\n' "$HERDR_VERSION_OUT"
        fi
        exit "${HERDR_VERSION_EXIT:-0}"
        ;;
    *)
        exit 99
        ;;
esac
SH
chmod +x "$hc_bin/hc" "$hc_bin/herdr-app"
if [[ -n "$windows" ]]; then
    for cli in hc herdr-app; do
        printf '@"%s" "%s" %%*\r\n' "$(native "$(command -v sh)")" "$(native "$hc_bin/$cli")" > "$hc_bin/$cli.cmd"
    done
fi

set_home "$scratch/hc-home"
mkdir -p "$HOME"
# Env overrides must not be honored when probing hc or herdr-app.
HC_CLI_COMMAND="$hc_bin/hc" HERDR_APP_CLI_COMMAND="$hc_bin/herdr-app" check hc-env-ignored 0 --json
"$python" -I - <<'PY'
import json
from pathlib import Path

assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
assert report["hc"] == {"status": "not installed"}, report
assert report["herdr_app"] == {"status": "not installed"}, report
PY

saved_bin=$bin
bin=$hc_bin
: > "$HC_LOG"
: > "$HERDR_LOG"
export HC_VERSION_OUT="hc 0.1.23" HERDR_VERSION_OUT="herdr-app 0.1.20"
export HC_CORE_OUT='{"pid":1234}' HC_CORE_EXIT=0
check hc-installed 0 --json
"$python" -I - "${windows:-}" "$HC_LOG" "$HERDR_LOG" <<'PY'
import json
from pathlib import Path
import sys

is_windows, hc_log, herdr_log = sys.argv[1:]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
assert {row["runtime"] for row in report["installs"]} == {"claude", "codex", "antigravity", "orca"}, report
assert report["herdr_app"] == {"status": "installed", "version": "0.1.20"}, report
herdr_calls = Path(herdr_log).read_text().splitlines()
assert herdr_calls == ["--version"], herdr_calls
hc_calls = Path(hc_log).read_text().splitlines()
if is_windows:
    assert report["hc"] == {"status": "installed", "version": "0.1.23", "core": "running"}, report
    assert hc_calls == ["--version", "server status --json"], hc_calls
else:
    assert report["hc"] == {
        "status": "installed",
        "version": "0.1.23",
        "core": "unknown",
        "core_reason": "not checked on this platform",
    }, report
    assert hc_calls == ["--version"], hc_calls
PY

: > "$HC_LOG"
: > "$HERDR_LOG"
check human-hc-installed 0
if [[ -n "$windows" ]]; then
    grep -Fx 'hc: 0.1.23 (core: running); herdr-app: 0.1.20' out
    HC_CORE_OUT='' HC_CORE_EXIT=1 check hc-win-stopped 0 --json
    "$python" -I - <<'PY'
import json
from pathlib import Path
report = json.loads(Path("out").read_text())
assert report["hc"] == {"status": "installed", "version": "0.1.23", "core": "stopped"}, report
PY
    HC_CORE_OUT='' HC_CORE_EXIT=1 check human-hc-win-stopped 0
    grep -Fx 'hc: 0.1.23 (core: stopped); herdr-app: 0.1.20' out
    HC_CORE_OUT='not-json' HC_CORE_EXIT=0 check hc-win-unknown 0 --json
    "$python" -I - <<'PY'
import json
from pathlib import Path
report = json.loads(Path("out").read_text())
assert report["hc"]["status"] == "installed", report
assert report["hc"]["core"] == "unknown", report
assert report["hc"].get("core_reason"), report
PY
else
    grep -Fx 'hc: 0.1.23 (core: not checked); herdr-app: 0.1.20' out
    test "$(cat "$HC_LOG")" = "--version"
fi

: > "$HC_LOG"
: > "$HERDR_LOG"
HC_VERSION_OUT="garbage output" HC_VERSION_STDERR="hc-secret" HC_VERSION_EXIT=1 \
HERDR_VERSION_OUT="herdr-app 01.2.3" HERDR_VERSION_STDERR="herdr-secret" HERDR_VERSION_EXIT=0 \
check hc-unreadable 0 --json
"$python" -I - "${windows:-}" "$HC_LOG" <<'PY'
import json
from pathlib import Path
import sys

is_windows, hc_log = sys.argv[1:]
raw = Path("out").read_text()
assert not Path("err").read_text()
assert "hc-secret" not in raw and "herdr-secret" not in raw, raw
report = json.loads(raw)
assert report["hc"]["status"] == "unreadable" and report["hc"]["reason"], report
assert "version" not in report["hc"] and "core" not in report["hc"], report
assert report["herdr_app"]["status"] == "unreadable" and report["herdr_app"]["reason"], report
assert "version" not in report["herdr_app"], report
if not is_windows:
    assert Path(hc_log).read_text().splitlines() == ["--version"], Path(hc_log).read_text()
PY

HC_VERSION_OUT="garbage output" HC_VERSION_STDERR="hc-secret" HC_VERSION_EXIT=1 \
HERDR_VERSION_OUT="herdr-app 01.2.3" HERDR_VERSION_STDERR="herdr-secret" HERDR_VERSION_EXIT=0 \
check human-hc-unreadable 0
grep -E '^hc: unreadable \([^)]+\); herdr-app: unreadable \([^)]+\)$' out
refute_output 'hc-secret|herdr-secret'

# Focused Python unit test for Windows core-status probing (os.name == "nt").
PATH="$hc_bin" "$python" -I - "$root/skills/odd-flow/scripts/install_check.py" "$HC_LOG" "$root" <<'PY'
import contextlib
import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
from unittest.mock import patch

script, hc_log, root_path = sys.argv[1:]
hc_log_path = Path(hc_log)
root_dir = Path(root_path)
ns = runpy.run_path(script)
check_hc = ns["check_hc"]
check_herdr_app = ns["check_herdr_app"]
print_report = ns["print_report"]

def base_report(hc_state, herdr_state):
    return {
        "schema": ns["SCHEMA"],
        "installs": [{"runtime": r, "status": "not installed"} for r in ("claude", "codex", "antigravity", "orca")],
        "warnings": [],
        "session_state": {"session_bindings": 0, "prompt_sessions": 0, "session_modes": 0},
        "init_blocks": {
            "expected_mode": "organic",
            "mode_source": "default",
            "runtimes": [{"runtime": r, "status": "not installed"} for r in ("claude", "codex", "antigravity")],
        },
        "hc": hc_state,
        "herdr_app": herdr_state,
    }

def render(hc_state, herdr_state):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        print_report(base_report(hc_state, herdr_state), root_dir)
    return buf.getvalue().splitlines()

with patch.object(os, "name", "nt"):
    for payload in ('{"running":true}', '{"pid":42}', '{"core":"ok"}', '{"version":"0.1.23"}'):
        hc_log_path.write_text("")
        with patch.dict(os.environ, {"HC_VERSION_OUT": "hc 0.1.23", "HC_CORE_OUT": payload, "HC_CORE_EXIT": "0"}):
            res = check_hc()
        assert res == {"status": "installed", "version": "0.1.23", "core": "running"}, (payload, res)
        assert hc_log_path.read_text().splitlines() == ["--version", "server status --json"], hc_log_path.read_text()
        lines = render(res, {"status": "not installed"})
        assert "hc: 0.1.23 (core: running); herdr-app: not installed" in lines, lines

    for payload, code in (('{"running":false}', "0"), ("", "1")):
        with patch.dict(os.environ, {"HC_VERSION_OUT": "hc 0.1.23", "HC_CORE_OUT": payload, "HC_CORE_EXIT": code}):
            res = check_hc()
        assert res == {"status": "installed", "version": "0.1.23", "core": "stopped"}, (payload, code, res)
        lines = render(res, {"status": "installed", "version": "0.1.20"})
        assert "hc: 0.1.23 (core: stopped); herdr-app: 0.1.20" in lines, lines

    for payload in ("{}", "not-json"):
        with patch.dict(os.environ, {"HC_VERSION_OUT": "hc 0.1.23", "HC_CORE_OUT": payload, "HC_CORE_EXIT": "0"}):
            res = check_hc()
        assert res["status"] == "installed" and res["core"] == "unknown" and res.get("core_reason"), (payload, res)
        lines = render(res, {"status": "not installed"})
        assert f'hc: 0.1.23 (core: unknown, {res["core_reason"]}); herdr-app: not installed' in lines, lines

    orig_run = subprocess.run

    def core_timeout(cmd, *args, **kwargs):
        if cmd[1:] == ["server", "status", "--json"]:
            assert kwargs.get("timeout") == 5, (cmd, kwargs)
            raise subprocess.TimeoutExpired(cmd, kwargs.get("timeout"))
        return orig_run(cmd, *args, **kwargs)

    with patch.dict(os.environ, {"HC_VERSION_OUT": "hc 0.1.23"}):
        with patch("subprocess.run", side_effect=core_timeout):
            res = check_hc()
    assert res["status"] == "installed" and res["core"] == "unknown" and "timed out" in res.get("core_reason", ""), res

    def core_oserror(cmd, *args, **kwargs):
        if cmd[1:] == ["server", "status", "--json"]:
            raise OSError("boom")
        return orig_run(cmd, *args, **kwargs)

    with patch.dict(os.environ, {"HC_VERSION_OUT": "hc 0.1.23"}):
        with patch("subprocess.run", side_effect=core_oserror):
            res = check_hc()
    assert res["status"] == "installed" and res["core"] == "unknown" and res.get("core_reason"), res

    def version_timeout(cmd, *args, **kwargs):
        assert kwargs.get("timeout") == 5, (cmd, kwargs)
        raise subprocess.TimeoutExpired(cmd, kwargs.get("timeout"))

    hc_log_path.write_text("")
    with patch("subprocess.run", side_effect=version_timeout):
        hc_res = check_hc()
        herdr_res = check_herdr_app()
    assert hc_res["status"] == "unreadable" and "timed out" in hc_res["reason"], hc_res
    assert herdr_res["status"] == "unreadable" and "timed out" in herdr_res["reason"], herdr_res
    assert hc_log_path.read_text() == ""
PY
bin=$saved_bin
unset HC_VERSION_OUT HC_VERSION_STDERR HC_VERSION_EXIT HC_CORE_OUT HC_CORE_STDERR HC_CORE_EXIT \
    HERDR_VERSION_OUT HERDR_VERSION_STDERR HERDR_VERSION_EXIT HC_LOG HERDR_LOG

# T3 Code runs Antigravity on private profiles that load only the plugins linked there.
set_home "$scratch/t3 home"
mkdir -p "$HOME"
check t3-no-profile 0 --json
cp out t3-no-profile.json
check human-t3-no-profile 0
refute_output 'T3 Code'

t3_profiles="$HOME/.t3/userdata/providers/antigravity"
mkdir -p "$t3_profiles"
printf 'ignored\n' > "$t3_profiles/.DS_Store"
check t3-empty-profiles 0 --json
diff t3-no-profile.json out

t3_install="$HOME/.gemini/config/plugins/odd-flow"
copy_install "$t3_install"
mkdir -p "$t3_profiles/linked/config/plugins" "$t3_profiles/missing profile" \
    "$t3_profiles/dangling/config/plugins" "$t3_profiles/no hooks/config/plugins" \
    "$t3_profiles/shared plugins/config" "$HOME/empty-t3-target"
copy_install "$t3_profiles/copied/config/plugins/odd-flow"
if [[ -n "$windows" ]]; then
    # Junctions need no privilege and read as links to the installer check.
    mkdir "$HOME/gone"
    for target in "$t3_install:linked" "$HOME/gone:dangling" "$HOME/empty-t3-target:no hooks"; do
        "$python" -I -c 'import _winapi, sys; _winapi.CreateJunction(sys.argv[1], sys.argv[2])' \
            "$(native "${target%:*}")" "$(native "$t3_profiles/${target##*:}/config/plugins/odd-flow")"
    done
    "$python" -I -c 'import _winapi, sys; _winapi.CreateJunction(sys.argv[1], sys.argv[2])' \
        "$(native "$HOME/.gemini/config/plugins")" "$(native "$t3_profiles/shared plugins/config/plugins")"
    rmdir "$HOME/gone"
else
    link_fixture "$t3_install" "$t3_profiles/linked/config/plugins/odd-flow"
    link_fixture "$HOME/gone" "$t3_profiles/dangling/config/plugins/odd-flow"
    link_fixture "$HOME/empty-t3-target" "$t3_profiles/no hooks/config/plugins/odd-flow"
    link_fixture "$HOME/.gemini/config/plugins" "$t3_profiles/shared plugins/config/plugins"
fi
find "$HOME" | sort > t3-before
check t3-profiles 0 --json
"$python" -I - "${windows:-}" "$(native "$t3_profiles")" "$(native "$t3_install")" > t3-warnings <<'PY'
import json
from pathlib import Path
import re
import shlex
import sys

is_windows, profiles, install = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())

def plugin(name):
    return str(profiles / name / "config/plugins/odd-flow")

def ps_quote(value):
    return "'" + re.sub("['\u2018\u2019\u201a\u201b]", r"\g<0>\g<0>", value) + "'"

def link_cmd(name):
    parent = profiles / name / "config/plugins"
    target = plugin(name)
    if is_windows:
        return (
            f"New-Item -ItemType Directory -Force -Path {ps_quote(str(parent))} | Out-Null; "
            f"New-Item -ItemType Junction -Path {ps_quote(target)} -Target {ps_quote(install)}"
        )
    return f"{shlex.join(['mkdir', '-p', str(parent)])} && {shlex.join(['ln', '-s', install, target])}"

run_prefix = "run in PowerShell: " if is_windows else "run: "
copied_cmd = link_cmd("copied")
missing_cmd = link_cmd("missing profile")
assert report["t3_antigravity"] == [
    {"path": plugin("copied"), "status": "broken", "reason": "not a link", "command": copied_cmd},
    {"path": plugin("dangling"), "status": "broken", "reason": "dangling link"},
    {"path": plugin("linked"), "status": "linked"},
    {"path": plugin("missing profile"), "status": "missing", "command": missing_cmd},
    {"path": plugin("no hooks"), "status": "broken", "reason": "no hooks.json"},
    {"path": plugin("shared plugins"), "status": "linked"},
], report["t3_antigravity"]
warnings = [
    (f"T3 Code Antigravity profile: odd-flow link is broken (not a link) [{plugin('copied')}]; "
     f"remove that copy or move it out of config/plugins first, then {run_prefix}{copied_cmd}"),
    f"T3 Code Antigravity profile: odd-flow link is broken (dangling link) [{plugin('dangling')}]",
    f"T3 Code Antigravity profile: odd-flow is not linked, so its hooks and skill do not load there; {run_prefix}{missing_cmd}",
    f"T3 Code Antigravity profile: odd-flow link is broken (no hooks.json) [{plugin('no hooks')}]",
]
assert report["warnings"] == warnings, report["warnings"]
print("\n".join(f"Warning: {warning}" for warning in warnings))
PY
if [[ -n "$windows" ]]; then sed -i 's/\r$//' t3-warnings; fi
check human-t3-profiles 0
while IFS= read -r line; do
    grep -Fx -- "$line" out
done < t3-warnings
for state in 'copied:broken (not a link)' 'dangling:broken (dangling link)' 'linked:linked' 'missing profile:missing' 'no hooks:broken (no hooks.json)' 'shared plugins:linked'; do
    grep -Fx "T3 Code Antigravity profile: ${state#*:} [$(native "$t3_profiles/${state%%:*}/config/plugins/odd-flow")]" out
done
find "$HOME" | sort | diff t3-before -
cp out t3-human.out
if [[ -z "$windows" ]]; then
    # The printed commands link the profiles they name (after removing any plain copy).
    missing_cmd=$(sed -n '/missing profile/s/^Warning: .* run: //p' t3-human.out)
    copied_cmd=$(sed -n '/copied/s/^Warning: .* then run: //p' t3-human.out)
    test -n "$missing_cmd" && test -n "$copied_cmd"
    sh -c "$missing_cmd"
    rm -rf -- "$t3_profiles/copied/config/plugins/odd-flow"
    sh -c "$copied_cmd"
    check t3-linked-by-command 0
    grep -Fx "T3 Code Antigravity profile: linked [$t3_profiles/missing profile/config/plugins/odd-flow]" out
    grep -Fx "T3 Code Antigravity profile: linked [$t3_profiles/copied/config/plugins/odd-flow]" out
else
    win_cmd=$(sed -n '/missing profile/s/^Warning: .* run in PowerShell: //p' t3-human.out)
    copied_win_cmd=$(sed -n '/copied/s/^Warning: .* then run in PowerShell: //p' t3-human.out)
    test -n "$win_cmd" && test -n "$copied_win_cmd"
    powershell.exe -NoProfile -Command "$win_cmd"
    rm -rf -- "$t3_profiles/copied/config/plugins/odd-flow"
    powershell.exe -NoProfile -Command "$copied_win_cmd"
    "$python" -I - "$(native "$t3_profiles/missing profile/config/plugins/odd-flow")" \
        "$(native "$t3_profiles/copied/config/plugins/odd-flow")" "$(native "$t3_install")" <<'PY'
import os
from pathlib import Path
import sys

install = Path(sys.argv[3])
for raw in sys.argv[1:3]:
    plugin = Path(raw)
    assert os.path.isjunction(plugin), f"expected junction: {plugin}"
    probe = install / "live-link-probe"
    probe.write_text("from-source\n")
    try:
        assert (plugin / "live-link-probe").read_text() == "from-source\n"
    finally:
        probe.unlink()
PY
    check t3-linked-by-command 0
    grep -Fx "T3 Code Antigravity profile: linked [$(native "$t3_profiles/missing profile/config/plugins/odd-flow")]" out
    grep -Fx "T3 Code Antigravity profile: linked [$(native "$t3_profiles/copied/config/plugins/odd-flow")]" out
    if command -v pwsh >/dev/null 2>&1; then
        mkdir -p "$t3_profiles/missing pwsh"
        copy_install "$t3_profiles/copied pwsh/config/plugins/odd-flow"
        check human-t3-pwsh 0
        pwsh_cmd=$(sed -n '/missing pwsh/s/^Warning: .* run in PowerShell: //p' out)
        copied_pwsh_cmd=$(sed -n '/copied pwsh/s/^Warning: .* then run in PowerShell: //p' out)
        test -n "$pwsh_cmd" && test -n "$copied_pwsh_cmd"
        pwsh -NoProfile -Command "$pwsh_cmd"
        rm -rf -- "$t3_profiles/copied pwsh/config/plugins/odd-flow"
        pwsh -NoProfile -Command "$copied_pwsh_cmd"
        "$python" -I - "$(native "$t3_profiles/missing pwsh/config/plugins/odd-flow")" \
            "$(native "$t3_profiles/copied pwsh/config/plugins/odd-flow")" "$(native "$t3_install")" <<'PY'
import os
from pathlib import Path
import sys

install = Path(sys.argv[3])
for raw in sys.argv[1:3]:
    plugin = Path(raw)
    assert os.path.isjunction(plugin), f"expected junction: {plugin}"
    probe = install / "live-link-probe"
    probe.write_text("from-source-pwsh\n")
    try:
        assert (plugin / "live-link-probe").read_text() == "from-source-pwsh\n"
    finally:
        probe.unlink()
PY
        check t3-linked-by-pwsh 0
        grep -Fx "T3 Code Antigravity profile: linked [$(native "$t3_profiles/missing pwsh/config/plugins/odd-flow")]" out
        grep -Fx "T3 Code Antigravity profile: linked [$(native "$t3_profiles/copied pwsh/config/plugins/odd-flow")]" out
    else
        echo 'SKIP pwsh T3 link command: pwsh is not installed'
    fi
fi

# Consecutive ASCII spaces in paths and commands are preserved in both JSON and human output.
mkdir -p "$t3_profiles/two  spaces"
check t3-two-spaces 0 --json
"$python" -I - "${windows:-}" "$(native "$t3_profiles")" "$(native "$t3_install")" > t3-two-spaces-warning <<'PY'
import json
from pathlib import Path
import re
import shlex
import sys

is_windows, profiles, install = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
parent = profiles / "two  spaces/config/plugins"
plugin = parent / "odd-flow"
if is_windows:
    def ps_quote(value):
        return "'" + re.sub("['\u2018\u2019\u201a\u201b]", r"\g<0>\g<0>", str(value)) + "'"
    command = (
        f"New-Item -ItemType Directory -Force -Path {ps_quote(parent)} | Out-Null; "
        f"New-Item -ItemType Junction -Path {ps_quote(plugin)} -Target {ps_quote(install)}"
    )
    run_hint = f"run in PowerShell: {command}"
else:
    command = f"{shlex.join(['mkdir', '-p', str(parent)])} && {shlex.join(['ln', '-s', install, str(plugin)])}"
    run_hint = f"run: {command}"
row = next(entry for entry in report["t3_antigravity"] if "two  spaces" in entry["path"])
assert row == {"path": str(plugin), "status": "missing", "command": command}, row
warning = f"T3 Code Antigravity profile: odd-flow is not linked, so its hooks and skill do not load there; {run_hint}"
assert warning in report["warnings"], report["warnings"]
print(f"Warning: {warning}")
PY
if [[ -n "$windows" ]]; then sed -i 's/\r$//' t3-two-spaces-warning; fi
check human-t3-two-spaces 0
grep -Fx -- "$(cat t3-two-spaces-warning)" out
grep -Fx "T3 Code Antigravity profile: missing [$(native "$t3_profiles/two  spaces/config/plugins/odd-flow")]" out
if [[ -z "$windows" ]]; then
    spaces_cmd=$(sed -n '/two  spaces/s/^Warning: .* run: //p' out)
    test -n "$spaces_cmd"
    sh -c "$spaces_cmd"
else
    spaces_cmd=$(sed -n '/two  spaces/s/^Warning: .* run in PowerShell: //p' out)
    test -n "$spaces_cmd"
    powershell.exe -NoProfile -Command "$spaces_cmd"
fi
check t3-two-spaces-linked 0
grep -Fx "T3 Code Antigravity profile: linked [$(native "$t3_profiles/two  spaces/config/plugins/odd-flow")]" out

# Focused Python unit tests for T3 link detection, command/warning generation, and output sanitization.
"$python" -I - "$root/skills/odd-flow/scripts/install_check.py" "$(native "$scratch")" <<'PY'
import os
from pathlib import Path
import re
import runpy
import shlex
import stat
import sys
from types import SimpleNamespace
from unittest.mock import patch

ns = runpy.run_path(sys.argv[1])
t3_antigravity_profile = ns["t3_antigravity_profile"]
check_t3_antigravity = ns["check_t3_antigravity"]
sanitize_human_output = ns["sanitize_human_output"]

unit_home = Path(sys.argv[2]) / "t3 unit's \u2018\u2019\u201a\u201b home"
profile = unit_home / ".t3/userdata/providers/antigravity/it's \u2018my\u2019 profile"
profile.mkdir(parents=True)
plugin = profile / "config/plugins/odd-flow"
install = unit_home / ".gemini/config/plugins/odd-flow"

def ps_quote(value):
    return "'" + re.sub("['\u2018\u2019\u201a\u201b]", r"\g<0>\g<0>", str(value)) + "'"

nt_cmd = (
    f"New-Item -ItemType Directory -Force -Path {ps_quote(plugin.parent)} | Out-Null; "
    f"New-Item -ItemType Junction -Path {ps_quote(plugin)} -Target {ps_quote(install)}"
)
posix_cmd = f"{shlex.join(['mkdir', '-p', str(plugin.parent)])} && {shlex.join(['ln', '-s', str(install), str(plugin)])}"
expected = {
    "nt": (nt_cmd, "run in PowerShell"),
    "posix": (posix_cmd, "run"),
}

with patch.object(Path, "home", classmethod(lambda cls: unit_home)):
    for name, (command, action) in expected.items():
        missing_warning = f"T3 Code Antigravity profile: odd-flow is not linked, so its hooks and skill do not load there; {action}: {command}"
        with patch.object(os, "name", name):
            row = t3_antigravity_profile(profile)
            assert row == {"path": str(plugin), "status": "missing", "command": command}, (name, row)
            warnings = []
            rows = check_t3_antigravity(warnings)
            assert rows == [row], (name, rows)
            assert warnings == [missing_warning], (name, warnings)

    # Regular file and copied directory are both reported as broken (not a link).
    plugin.parent.mkdir(parents=True)
    plugin.write_text("not a link\n")
    for name, (command, action) in expected.items():
        broken_warning = (
            f"T3 Code Antigravity profile: odd-flow link is broken (not a link) [{plugin}]; "
            f"remove that copy or move it out of config/plugins first, then {action}: {command}"
        )
        with patch.object(os, "name", name):
            row = t3_antigravity_profile(profile)
            assert row == {"path": str(plugin), "status": "broken", "reason": "not a link", "command": command}, (name, row)
            warnings = []
            rows = check_t3_antigravity(warnings)
            assert rows == [row], (name, rows)
            assert warnings == [broken_warning], (name, warnings)

    plugin.unlink()
    plugin.mkdir()
    (plugin / "hooks.json").write_text("{}\n")
    for name, (command, action) in expected.items():
        broken_warning = (
            f"T3 Code Antigravity profile: odd-flow link is broken (not a link) [{plugin}]; "
            f"remove that copy or move it out of config/plugins first, then {action}: {command}"
        )
        with patch.object(os, "name", name):
            row = t3_antigravity_profile(profile)
            assert row == {"path": str(plugin), "status": "broken", "reason": "not a link", "command": command}, (name, row)
            warnings = []
            rows = check_t3_antigravity(warnings)
            assert rows == [row], (name, rows)
            assert warnings == [broken_warning], (name, warnings)

    # Symlink on nt counts as linked even when isjunction is False.
    with patch.object(os, "name", "nt"), \
            patch.object(os.path, "islink", return_value=True), \
            patch.object(os.path, "isjunction", return_value=False, create=True):
        assert t3_antigravity_profile(profile) == {"path": str(plugin), "status": "linked"}

    # Junction via os.path.isjunction counts as linked.
    with patch.object(os, "name", "nt"), \
            patch.object(os.path, "islink", return_value=False), \
            patch.object(os.path, "isjunction", return_value=True, create=True):
        assert t3_antigravity_profile(profile) == {"path": str(plugin), "status": "linked"}

    # Fallback when os.path.isjunction is absent (Python < 3.12): mount-point reparse tag vs other reparse tags.
    orig_lstat = os.lstat
    real_mode = orig_lstat(plugin).st_mode
    mount_point_tag = getattr(stat, "IO_REPARSE_TAG_MOUNT_POINT", 0xA0000003)
    reparse_point_attr = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0x0400)

    def lstat_with(**attrs):
        plugin_str = str(plugin)
        def _lstat(target, *args, **kwargs):
            if os.fspath(target) == plugin_str:
                return SimpleNamespace(st_mode=real_mode, **attrs)
            return orig_lstat(target, *args, **kwargs)
        return _lstat

    had_isjunction = hasattr(os.path, "isjunction")
    if had_isjunction:
        orig_isjunction = os.path.isjunction
        delattr(os.path, "isjunction")
    try:
        with patch.object(os, "name", "nt"), patch.object(os, "lstat", side_effect=lstat_with(st_reparse_tag=mount_point_tag)):
            assert t3_antigravity_profile(profile) == {"path": str(plugin), "status": "linked"}
        for attrs in ({"st_reparse_tag": 0x8000001B}, {"st_file_attributes": reparse_point_attr}):
            with patch.object(os, "name", "nt"), patch.object(os, "lstat", side_effect=lstat_with(**attrs)):
                assert t3_antigravity_profile(profile) == {
                    "path": str(plugin), "status": "broken", "reason": "not a link", "command": nt_cmd,
                }
    finally:
        if had_isjunction:
            os.path.isjunction = orig_isjunction

assert sanitize_human_output("two  spaces   here") == "two  spaces   here"
assert sanitize_human_output("a\u202e  b\u200b\u2066") == "a  b"
assert sanitize_human_output("a\x1bb\x9bc\x00d\x7fe  f") == "a b c d e  f"
assert sanitize_human_output("\t a\tb\r\nc\u00a0d\u2028e  f \n") == "a b c d e  f"
PY
rm -rf -- "$t3_profiles"
printf 'not a directory\n' > "$t3_profiles"
check t3-unreadable 0 --json
"$python" -I - <<'PY'
import json
from pathlib import Path

report = json.loads(Path("out").read_text())
assert report["t3_antigravity"] == {
    "status": "unreadable", "reason": "cannot read T3 Code profiles",
}, report
PY
check human-t3-unreadable 0
grep -Fx 'T3 Code Antigravity profiles: unreadable (cannot read T3 Code profiles)' out

bin="$scratch/bin"
rm -f "$bin/orca" "$bin/orca.cmd"
live_claude="$HOME/claude-live"
copy_install "$live_claude"
cat > "$bin/claude" <<'SH'
#!/bin/bash
[[ "$*" = "plugin list --json" ]] || exit 99
printf '[{"id":"odd-flow@odd-flow","version":"%s","installPath":"%s","readFromFolder":"%s","folderVersion":"%s"}]\n' "$CLAUDE_CACHE_VERSION" "$CLAUDE_INSTALL_PATH" "$LIVE_FOLDER" "$LIVE_VERSION"
SH
export LIVE_FOLDER=$(if [[ -n "$windows" ]]; then cygpath -m "$live_claude"; else printf '%s' "$live_claude"; fi) LIVE_VERSION=$version

claude_cache_json() {
    "$python" -I - "$1" <<'PY'
import json
import sys
from pathlib import Path

lines = Path("out").read_text().splitlines()
assert len(lines) == 1, lines
assert not Path("err").read_text()
report = json.loads(lines[0])
rows = {row["runtime"]: row for row in report["installs"]}
assert rows["claude"]["status"] == "in sync", rows["claude"]
cache = report.get("claude_cache")
case = sys.argv[1]
if case == "omitted":
    assert "claude_cache" not in report, cache
    assert report["warnings"] == [], report["warnings"]
    raise SystemExit
assert isinstance(cache, list) and len(cache) == 1, cache
row = cache[0]
assert "runtime" not in row, row
warnings = [w for w in report["warnings"] if w.startswith("Claude Code cache: ")]
if case == "in-sync":
    assert row["status"] == "in sync" and row["files_differ"] == [], row
    assert report["warnings"] == [], report["warnings"]
    raise SystemExit
assert len(warnings) == 1 and len(report["warnings"]) == 1, report["warnings"]
for text in ("ODD Flow Orca panel", "profile.py", "claude plugin marketplace update odd-flow",
             "claude plugin uninstall odd-flow@odd-flow --scope user --keep-data",
             "claude plugin install odd-flow@odd-flow --scope user"):
    assert text in warnings[0], warnings
assert "&&" not in warnings[0], warnings
if case == "files-differ":
    assert row["status"] == "files differ", row
    assert row["files_differ"] == ["skills/odd-flow/scripts/profile.py"], row
elif case == "version-differs":
    assert row["status"] == "version differs" and row["version"] == "0.6.0", row
else:
    assert row == {"status": "unreadable", "reason": "plugin path is not a directory"}, row
    assert "ODD Flow Orca panel" in warnings[0] and "unreadable" in warnings[0], warnings
PY
}

cache_native() { if [[ -n "$windows" ]]; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }

stale_cache="$HOME/claude-cache-stale"
copy_install "$stale_cache"
printf '# stale\n' >> "$stale_cache/skills/odd-flow/scripts/profile.py"
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$stale_cache") check claude-cache-files-differ 0 --json
claude_cache_json files-differ
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$stale_cache") check human-claude-cache-files-differ 0
grep -Fx "Claude Code cache: files differ [$(native "$(CDPATH= cd -- "$stale_cache" && pwd -P)")] (odd-flow $version): skills/odd-flow/scripts/profile.py" out
grep -Fx 'Warning: Claude Code cache: the ODD Flow Orca panel can run a stale profile.py from this copy; refresh it by running, in order: claude plugin marketplace update odd-flow; claude plugin uninstall odd-flow@odd-flow --scope user --keep-data; claude plugin install odd-flow@odd-flow --scope user' out

old_cache="$HOME/claude-cache-old"
copy_install "$old_cache"
CLAUDE_CACHE_VERSION=0.6.0 CLAUDE_INSTALL_PATH=$(cache_native "$old_cache") check claude-cache-version-differs 0 --json
claude_cache_json version-differs
CLAUDE_CACHE_VERSION=0.6.0 CLAUDE_INSTALL_PATH=$(cache_native "$old_cache") check human-claude-cache-version-differs 0
grep -Fx "Claude Code cache: version differs [$(native "$(CDPATH= cd -- "$old_cache" && pwd -P)")] (odd-flow 0.6.0; checkout odd-flow $version)" out
grep -F 'Warning: Claude Code cache: the ODD Flow Orca panel' out

synced_cache="$HOME/claude-cache-synced"
copy_install "$synced_cache"
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$synced_cache") check claude-cache-in-sync 0 --json
claude_cache_json in-sync
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$synced_cache") check human-claude-cache-in-sync 0
grep -Fx "Claude Code cache: in sync [$(native "$(CDPATH= cd -- "$synced_cache" && pwd -P)")] (odd-flow $version)" out
refute_output '^Warning: Claude Code cache'

cache_file="$HOME/claude-cache-file"
printf 'not a directory\n' > "$cache_file"
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$cache_file") check claude-cache-unreadable 0 --json
claude_cache_json unreadable
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$cache_file") check human-claude-cache-unreadable 0
grep -Fx 'Claude Code cache: unreadable (plugin path is not a directory)' out
grep -F 'Warning: Claude Code cache: unreadable (plugin path is not a directory)' out
refute_output 'claude-cache-file'

CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$LIVE_FOLDER check claude-cache-same-folder 0 --json
claude_cache_json omitted
CLAUDE_CACHE_VERSION=$version CLAUDE_INSTALL_PATH=$(cache_native "$HOME/missing-cache") check claude-cache-missing 0 --json
claude_cache_json omitted

# Config-dir env overrides (CLAUDE_CONFIG_DIR / CODEX_HOME), CRLF init block classification, and Codex cache SemVer ordering.
bin="$scratch/empty-bin"
set_home "$scratch/env-override-home"
mkdir -p "$HOME/.claude" "$HOME/.codex" "$CLAUDE_CONFIG_DIR" "$CODEX_HOME" "$ODD_FLOW_HOME"
printf '{"default":"p","profiles":{"p":{}},"workflow":{"p":{"orchestratorMode":"organic"}}}\n' > "$ODD_FLOW_HOME/profiles.json"

# Decoys at default paths must be ignored when CLAUDE_CONFIG_DIR / CODEX_HOME are set.
printf '<!-- odd-flow:core -->\ndecoy claude\n<!-- /odd-flow:core -->\n' > "$HOME/.claude/CLAUDE.md"
printf '<!-- odd-flow:core -->\ndecoy codex\n<!-- /odd-flow:core -->\n' > "$HOME/.codex/AGENTS.md"
copy_install "$HOME/.codex/plugins/cache/odd-flow/odd-flow/0.1.0"

# Install a CRLF block in CLAUDE_CONFIG_DIR/CLAUDE.md and an LF block in CODEX_HOME/AGENTS.md.
"$python" -I - "$CLAUDE_CONFIG_DIR/CLAUDE.md" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_bytes(b"header\r\n")
PY
"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime claude --mode organic > /dev/null
"$python" -I -X utf8 "$root/skills/odd-flow/scripts/init.py" apply --runtime codex --mode organic > /dev/null

# Codex cache SemVer ordering: 0.10.0 > 0.2.0; .orphaned_at is ignored for Codex.
semver_root="$scratch/semver-checkout"
copy_checkout "$semver_root"
"$python" -I - "$semver_root/.codex-plugin/plugin.json" <<'PY'
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
data = json.loads(p.read_text())
data["version"] = "0.10.0"
p.write_text(json.dumps(data) + "\n")
PY
codex_cache="$CODEX_HOME/plugins/cache/odd-flow/odd-flow"
copy_install "$codex_cache/0.2.0"
printf 'stale\n' >> "$codex_cache/0.2.0/hooks.json"
"$python" -I - "$codex_cache/0.2.0/.codex-plugin/plugin.json" <<'PY'
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
data = json.loads(p.read_text())
data["version"] = "0.2.0"
p.write_text(json.dumps(data) + "\n")
PY
copy_install "$codex_cache/0.10.0"
cp "$semver_root/.codex-plugin/plugin.json" "$codex_cache/0.10.0/.codex-plugin/plugin.json"
printf '12345\n' > "$codex_cache/0.10.0/.orphaned_at"
check_root="$semver_root" check env-override-semver 0 --json
"$python" -I - "$(native "$CLAUDE_CONFIG_DIR/CLAUDE.md")" "$(native "$CODEX_HOME/AGENTS.md")" "$(native "$codex_cache/0.10.0")" "$(native "$codex_cache/0.2.0")" <<'PY'
import json
from pathlib import Path
import sys

claude_file, codex_file, active_codex, stale_codex = sys.argv[1:]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
codex_rows = [r for r in report["installs"] if r["runtime"] == "codex"]
assert len(codex_rows) == 1, codex_rows
assert codex_rows[0]["status"] == "in sync", codex_rows[0]
assert codex_rows[0]["version"] == "0.10.0", codex_rows[0]
assert Path(codex_rows[0]["path"]).resolve() == Path(active_codex).resolve(), codex_rows[0]
assert report["init_blocks"]["runtimes"] == [
    {"runtime": "claude", "status": "in sync", "path": claude_file, "installed_mode": "organic"},
    {"runtime": "codex", "status": "in sync", "path": codex_file, "installed_mode": "organic"},
    {"runtime": "antigravity", "status": "not installed"},
], report["init_blocks"]
warnings = report["warnings"]
assert len(warnings) == 1, warnings
assert "0.2.0" in warnings[0] and str(Path(stale_codex).resolve()) in warnings[0], warnings
PY
check_root="$semver_root" check human-env-override-semver 0
grep -F "Warning:" out | grep -F "0.2.0" > /dev/null

# Stale newest Codex cache (0.10.0) exits 1 while still warning about retained 0.2.0.
printf 'drift\n' >> "$codex_cache/0.10.0/hooks.json"
check_root="$semver_root" check codex-newest-stale 1 --json
"$python" -I - <<'PY'
import json
from pathlib import Path
report = json.loads(Path("out").read_text())
codex_rows = [r for r in report["installs"] if r["runtime"] == "codex"]
assert len(codex_rows) == 1 and codex_rows[0]["version"] == "0.10.0" and codex_rows[0]["status"] == "files differ", codex_rows
assert any("0.2.0" in w for w in report["warnings"]), report["warnings"]
PY

# Empty CLAUDE_CONFIG_DIR and CODEX_HOME fall back to ~/.claude and ~/.codex.
cp "$semver_root/.codex-plugin/plugin.json" "$HOME/.codex/plugins/cache/odd-flow/odd-flow/0.1.0/.codex-plugin/plugin.json"
CLAUDE_CONFIG_DIR="" CODEX_HOME="" check_root="$semver_root" check env-empty-fallback 0 --json
"$python" -I - "$(native "$HOME/.claude/CLAUDE.md")" "$(native "$HOME/.codex/AGENTS.md")" "$(native "$HOME/.codex/plugins/cache/odd-flow/odd-flow/0.1.0")" <<'PY'
import json
from pathlib import Path
import sys

claude_file, codex_file, codex_default = sys.argv[1:]
report = json.loads(Path("out").read_text())
codex_rows = [r for r in report["installs"] if r["runtime"] == "codex"]
assert len(codex_rows) == 1 and Path(codex_rows[0]["path"]).resolve() == Path(codex_default).resolve(), codex_rows
assert codex_rows[0]["version"] == "0.10.0" and codex_rows[0]["status"] == "in sync", codex_rows
assert report["init_blocks"]["runtimes"] == [
    {"runtime": "claude", "status": "block differs", "installed_mode": "unknown", "expected_mode": "organic", "path": claude_file},
    {"runtime": "codex", "status": "block differs", "installed_mode": "unknown", "expected_mode": "organic", "path": codex_file},
    {"runtime": "antigravity", "status": "not installed"},
], report["init_blocks"]
PY

# Stray regular file named like a newer version (0.10.0) next to directory 0.2.0 is ignored.
stray_codex_home="$scratch/stray-codex-home"
stray_cache="$stray_codex_home/plugins/cache/odd-flow/odd-flow"
copy_install "$stray_cache/0.2.0"
cp "$codex_cache/0.2.0/.codex-plugin/plugin.json" "$semver_root/.codex-plugin/plugin.json"
cp "$codex_cache/0.2.0/.codex-plugin/plugin.json" "$stray_cache/0.2.0/.codex-plugin/plugin.json"
printf 'not a directory\n' > "$stray_cache/0.10.0"
CODEX_HOME="$stray_codex_home" check_root="$semver_root" check codex-stray-version-file 0 --json
"$python" -I - "$(native "$stray_cache/0.2.0")" <<'PY'
import json
from pathlib import Path
import sys

expected_dir = sys.argv[1]
assert not Path("err").read_text()
report = json.loads(Path("out").read_text())
codex_rows = [r for r in report["installs"] if r["runtime"] == "codex"]
assert len(codex_rows) == 1, codex_rows
assert codex_rows[0]["status"] == "in sync", codex_rows[0]
assert codex_rows[0]["version"] == "0.2.0", codex_rows[0]
assert Path(codex_rows[0]["path"]).resolve() == Path(expected_dir).resolve(), codex_rows[0]
assert report["warnings"] == [], report["warnings"]
PY
unset check_root

check usage 2 --unknown
test ! -s out
grep -F 'usage:' err
printf 'install-check: passed\n'
