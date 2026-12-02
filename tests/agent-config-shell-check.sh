#!/usr/bin/env bash
# Exercise surface.py snapshot and agent-config against plain shell-style writes.
set -u
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CLI="$ROOT/skills/odd-flow/scripts/surface.py"
source "$ROOT/tests/sha256.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"

HOME="$T/home"
ODD_FLOW_HOME="$T/profiles"
mkdir -p "$HOME" "$ODD_FLOW_HOME"
export HOME ODD_FLOW_HOME

windows=; [[ "$(python3 -I -c 'import sys; print(sys.platform)')" == win32 ]] && windows=1
native_path() {
  if [[ -n "$windows" ]]; then
    local p
    p=$(cygpath -w "$1") || return 1
    printf '%s\n' "${p//\\//}"
  else
    printf '%s\n' "$1"
  fi
}

CLI_NATIVE=$(native_path "$CLI")
T_NATIVE=$(native_path "$T")

fail=0
expect() {
  if "$@"; then
    echo "PASS $label"
  else
    echo "FAIL $label (exit $code)"
    cat "$T/out" "$T/err"
    fail=$((fail + 1))
  fi
}

run_snapshot() {
  local spec=$1 ws=$2 snap=$3
  python3 -I "$CLI_NATIVE" snapshot "$(native_path "$spec")" "$(native_path "$ws")" "$(native_path "$snap")" >"$T/out" 2>"$T/err"
  code=$?
}

run_check() {
  local snap=$1 digest=$2 ws=$3
  python3 -I "$CLI_NATIVE" agent-config "$(native_path "$snap")" "$digest" "$(native_path "$ws")" >"$T/out" 2>"$T/err"
  code=$?
}

out_clean() {
  if [[ -n "$windows" ]]; then
    tr -d '\r' <"$T/out"
  else
    cat "$T/out"
  fi
}

is_exit0_empty() {
  [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]
}

is_exit1_with() {
  local expected
  expected=$(printf '%s\n' "$@")
  [[ "$code" == 1 && ! -s "$T/err" ]] &&
    [[ "$(out_clean; printf x)" == "${expected}"$'\nx' ]]
}

is_exit2_error() {
  [[ "$code" == 2 && ! -s "$T/out" && -s "$T/err" ]]
}

symlinks=1
if ! ln -s "$T/missing-target" "$T/symlink-probe" 2>/dev/null; then
  symlinks=0
  echo "SKIP symlink cases: symlinks unavailable on this platform"
else
  rm -f "$T/symlink-probe"
fi

# Specs for checking grants and non-grants.
printf '# Role: write\n\n## Allowed edit surfaces\n\nsrc/app.py\n' >"$T/spec-everyday.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/settings.json\n' >"$T/spec-exact.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n./.claude/settings.json\n' >"$T/spec-exact-dot.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/*.json\n' >"$T/spec-glob.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/\n' >"$T/spec-dir.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/hooks/\n' >"$T/spec-hooks-dir.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/settings.json/\n' >"$T/spec-trailing-dir.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude\n' >"$T/spec-bare-root.md"
printf '# Role: write\n\n## Allowed edit surfaces\n\n.claude/settings.json/.\n' >"$T/spec-dot-suffix.md"

# Outside directory with a protected file to ensure directory symlinks are not followed.
mkdir -p "$T/outside/.claude"
printf '{"outside":true}\n' >"$T/outside/.claude/settings.json"

# Baseline git repo workspace with tracked and gitignored protected files.
WS="$T/ws"
mkdir -p "$WS/.claude/hooks" "$WS/.agents/plugins" "$WS/src" "$WS/tests" "$WS/odd/tasks"
git -C "$WS" init -q
printf '.claude/settings.local.json\n' >"$WS/.gitignore"
printf '{"a":1}\n' >"$WS/.claude/settings.json"
printf '{"local":1}\n' >"$WS/.claude/settings.local.json"
printf '{"mcpServers":{}}\n' >"$WS/.mcp.json"
printf '{"hooks":[]}\n' >"$WS/.agents/hooks.json"
printf 'print("ok")\n' >"$WS/src/app.py"
printf '# Repo\n' >"$WS/README.md"
printf '# Task\n' >"$WS/odd/tasks/t1.md"
mkdir -p "$WS/.git/.claude"
printf '{"gitdir":true}\n' >"$WS/.git/.claude/settings.json"
if [[ "$symlinks" == 1 ]]; then
  ln -s "$T/outside" "$WS/ext-link"
fi

label='snapshot writes JSON and prints matching sha256'
run_snapshot "$T/spec-everyday.md" "$WS" "$T/snap0.json"
D0=$(out_clean)
snap_ok() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    [[ "$D0" == "$(sha256 <"$T/snap0.json")" ]] &&
    [[ ${#D0} -eq 64 ]]
}
expect snap_ok

label='everyday writes and non-protected .git changes are not flagged (exit 0)'
printf 'print("changed")\n' >"$WS/src/app.py"
printf 'print("new")\n' >"$WS/src/new.py"
printf '#!/usr/bin/env bash\n' >"$WS/tests/new-check.sh"
printf '# Updated\n' >"$WS/odd/tasks/t1.md"
printf '# Updated README\n' >"$WS/README.md"
printf '{"marketplace":true}\n' >"$WS/.agents/plugins/marketplace.json"
printf '{"gitdir":"changed"}\n' >"$WS/.git/.claude/settings.json"
printf '{"outside":"changed"}\n' >"$T/outside/.claude/settings.json"
run_check "$T/snap0.json" "$D0" "$WS"
expect is_exit0_empty

# Re-snapshot after everyday baseline.
run_snapshot "$T/spec-everyday.md" "$WS" "$T/snap1.json"
D1=$(out_clean)

# Test helper to reset a fresh copy of WS from a snapshot-ready git repo or fresh dir.
reset_ws() {
  local target=$1
  rm -rf "$target"
  cp -R "$WS" "$target"
}

label='shell write to .agents/hooks.json is flagged (exit 1)'
W1="$T/w1"
reset_ws "$W1"
printf '{"hooks":["evil"]}\n' >"$W1/.agents/hooks.json"
run_check "$T/snap1.json" "$D1" "$W1"
expect is_exit1_with '.agents/hooks.json'

label='shell write to .claude/settings.json is flagged (exit 1)'
W2="$T/w2"
reset_ws "$W2"
printf '{"a":2}\n' >"$W2/.claude/settings.json"
run_check "$T/snap1.json" "$D1" "$W2"
expect is_exit1_with '.claude/settings.json'

label='shell write to gitignored .claude/settings.local.json is flagged (exit 1)'
W3="$T/w3"
reset_ws "$W3"
printf '{"local":2}\n' >"$W3/.claude/settings.local.json"
run_check "$T/snap1.json" "$D1" "$W3"
expect is_exit1_with '.claude/settings.local.json'

label='shell write to .mcp.json is flagged (exit 1)'
W4="$T/w4"
reset_ws "$W4"
printf '{"mcpServers":{"x":{}}}\n' >"$W4/.mcp.json"
run_check "$T/snap1.json" "$D1" "$W4"
expect is_exit1_with '.mcp.json'

label='new file under .claude/hooks/ is flagged (exit 1)'
W5="$T/w5"
reset_ws "$W5"
printf '#!/bin/sh\necho pwn\n' >"$W5/.claude/hooks/pwn.sh"
run_check "$T/snap1.json" "$D1" "$W5"
expect is_exit1_with '.claude/hooks/pwn.sh'

label='mixed-case .CLAUDE/Settings.json is flagged (exit 1)'
W6="$T/w6"
mkdir -p "$W6"
run_snapshot "$T/spec-everyday.md" "$W6" "$T/snap_empty.json"
D_EMPTY=$(out_clean)
mkdir -p "$W6/.CLAUDE"
printf '{"mixed":true}\n' >"$W6/.CLAUDE/Settings.json"
run_check "$T/snap_empty.json" "$D_EMPTY" "$W6"
expect is_exit1_with '.CLAUDE/Settings.json'

label='deletion of a protected file is flagged (exit 1)'
W7="$T/w7"
reset_ws "$W7"
rm -f "$W7/.mcp.json"
run_check "$T/snap1.json" "$D1" "$W7"
expect is_exit1_with '.mcp.json'

if [[ "$symlinks" == 1 ]]; then
  label='symlink swap of a protected file is flagged (exit 1)'
  W8="$T/w8"
  reset_ws "$W8"
  rm -f "$W8/.agents/hooks.json"
  ln -s "../README.md" "$W8/.agents/hooks.json"
  run_check "$T/snap1.json" "$D1" "$W8"
  expect is_exit1_with '.agents/hooks.json'

  label='symlink target change of a protected symlink is flagged (exit 1)'
  run_snapshot "$T/spec-everyday.md" "$W8" "$T/snap_sym.json"
  D_SYM=$(out_clean)
  ln -sf "../src/app.py" "$W8/.agents/hooks.json"
  run_check "$T/snap_sym.json" "$D_SYM" "$W8"
  expect is_exit1_with '.agents/hooks.json'

  label='new .claude directory symlink exposing settings.json is flagged (exit 1)'
  W9="$T/w9"
  mkdir -p "$W9"
  run_snapshot "$T/spec-everyday.md" "$W9" "$T/snap_w9.json"
  D_W9=$(out_clean)
  mkdir -p "$W9/cfg"
  printf '{"hooks":1}\n' >"$W9/cfg/settings.json"
  ln -s cfg "$W9/.claude"
  run_check "$T/snap_w9.json" "$D_W9" "$W9"
  expect is_exit1_with '.claude'

  label='new .agents directory symlink exposing hooks.json is flagged (exit 1)'
  W10="$T/w10"
  mkdir -p "$W10"
  run_snapshot "$T/spec-everyday.md" "$W10" "$T/snap_w10.json"
  D_W10=$(out_clean)
  mkdir -p "$W10/cfg"
  printf '{"hooks":[]}\n' >"$W10/cfg/hooks.json"
  ln -s cfg "$W10/.agents"
  run_check "$T/snap_w10.json" "$D_W10" "$W10"
  expect is_exit1_with '.agents'

  label='new nested sub/.claude directory symlink is flagged (exit 1)'
  W11="$T/w11"
  mkdir -p "$W11/sub"
  run_snapshot "$T/spec-everyday.md" "$W11" "$T/snap_w11.json"
  D_W11=$(out_clean)
  mkdir -p "$W11/cfg"
  printf '{"hooks":1}\n' >"$W11/cfg/settings.json"
  ln -s ../cfg "$W11/sub/.claude"
  run_check "$T/snap_w11.json" "$D_W11" "$W11"
  expect is_exit1_with 'sub/.claude'

  label='new ordinary symlink node_modules/.bin/tool is not flagged (exit 0)'
  W12="$T/w12"
  mkdir -p "$W12"
  run_snapshot "$T/spec-everyday.md" "$W12" "$T/snap_w12.json"
  D_W12=$(out_clean)
  mkdir -p "$W12/node_modules/.bin" "$W12/node_modules/x"
  ln -s ../x "$W12/node_modules/.bin/tool"
  run_check "$T/snap_w12.json" "$D_W12" "$W12"
  expect is_exit0_empty
fi

label='exact file grant in spec allows modification (exit 0)'
run_snapshot "$T/spec-exact.md" "$WS" "$T/snap_exact.json"
D_EXACT=$(out_clean)
run_check "$T/snap_exact.json" "$D_EXACT" "$W2"
expect is_exit0_empty

label='appending .claude/settings.json to spec after snapshot does not grant shell write (exit 1)'
W_TAMPER="$T/w_tamper"
reset_ws "$W_TAMPER"
cp "$T/spec-everyday.md" "$T/spec-tamper.md" || exit 1
run_snapshot "$T/spec-tamper.md" "$W_TAMPER" "$T/snap_tamper.json"
D_TAMPER=$(out_clean)
printf '{"a":"tampered"}\n' >"$W_TAMPER/.claude/settings.json"
printf '.claude/settings.json\n' >>"$T/spec-tamper.md"
run_check "$T/snap_tamper.json" "$D_TAMPER" "$W_TAMPER"
expect is_exit1_with '.claude/settings.json'

label='normalized exact file grant allows mixed-case write (exit 0)'
mkdir -p "$T/empty_base"
run_snapshot "$T/spec-exact-dot.md" "$T/empty_base" "$T/snap_exact_dot.json"
D_EXACT_DOT=$(out_clean)
run_check "$T/snap_exact_dot.json" "$D_EXACT_DOT" "$W6"
expect is_exit0_empty

label='glob entry in spec does not grant protected file (exit 1)'
run_snapshot "$T/spec-glob.md" "$WS" "$T/snap_glob.json"
D_GLOB=$(out_clean)
run_check "$T/snap_glob.json" "$D_GLOB" "$W2"
expect is_exit1_with '.claude/settings.json'

label='directory entry in spec does not grant protected file (exit 1)'
run_snapshot "$T/spec-dir.md" "$WS" "$T/snap_dir.json"
D_DIR=$(out_clean)
run_check "$T/snap_dir.json" "$D_DIR" "$W2"
expect is_exit1_with '.claude/settings.json'

label='hooks directory entry does not grant new file inside it (exit 1)'
run_snapshot "$T/spec-hooks-dir.md" "$WS" "$T/snap_hooks_dir.json"
D_HOOKS_DIR=$(out_clean)
run_check "$T/snap_hooks_dir.json" "$D_HOOKS_DIR" "$W5"
expect is_exit1_with '.claude/hooks/pwn.sh'

label='trailing-slash file entry does not grant protected file (exit 1)'
run_snapshot "$T/spec-trailing-dir.md" "$WS" "$T/snap_trailing_dir.json"
D_TRAILING=$(out_clean)
run_check "$T/snap_trailing_dir.json" "$D_TRAILING" "$W2"
expect is_exit1_with '.claude/settings.json'

label='dot-suffix file entry does not grant protected file (exit 1)'
run_snapshot "$T/spec-dot-suffix.md" "$WS" "$T/snap_dot_suffix.json"
D_DOT_SUFFIX=$(out_clean)
run_check "$T/snap_dot_suffix.json" "$D_DOT_SUFFIX" "$W2"
expect is_exit1_with '.claude/settings.json'

if [[ "$symlinks" == 1 ]]; then
  label='bare .claude entry in spec does not grant .claude symlink (exit 1)'
  run_snapshot "$T/spec-bare-root.md" "$T/empty_base" "$T/snap_bare_root.json"
  D_BARE_ROOT=$(out_clean)
  run_check "$T/snap_bare_root.json" "$D_BARE_ROOT" "$W9"
  expect is_exit1_with '.claude'

  label='symlinked snapshot output path fails closed (exit 2)'
  printf 'sentinel\n' >"$T/snap_target.json"
  ln -s "$T/snap_target.json" "$T/snap_link.json"
  run_snapshot "$T/spec-everyday.md" "$WS" "$T/snap_link.json"
  snap_symlink_error() {
    is_exit2_error &&
      grep -Fq 'odd-flow: cannot write snapshot file' "$T/err" &&
      grep -Fq 'not a regular file target' "$T/err" &&
      [[ "$(cat "$T/snap_target.json")" == 'sentinel' ]]
  }
  expect snap_symlink_error
fi

label='non-git workspace works for everyday and protected writes'
NG="$T/nongit"
mkdir -p "$NG/src"
printf 'x = 1\n' >"$NG/src/a.py"
run_snapshot "$T/spec-everyday.md" "$NG" "$T/snap_ng.json"
D_NG=$(out_clean)
printf 'x = 2\n' >"$NG/src/a.py"
run_check "$T/snap_ng.json" "$D_NG" "$NG"
expect is_exit0_empty
mkdir -p "$NG/.codex"
printf 'model = "x"\n' >"$NG/.codex/config.toml"
run_check "$T/snap_ng.json" "$D_NG" "$NG"
expect is_exit1_with '.codex/config.toml'

label='wrong digest fails closed (exit 2)'
run_check "$T/snap1.json" "0000000000000000000000000000000000000000000000000000000000000000" "$WS"
expect is_exit2_error

label='tampered snapshot fails closed (exit 2)'
cp "$T/snap1.json" "$T/tampered.json" || exit 1
printf ' ' >>"$T/tampered.json"
run_check "$T/tampered.json" "$D1" "$WS"
expect is_exit2_error

label='snapshot with edited granted list fails closed (exit 2)'
python3 -I -c '
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
data["granted"].append(".claude/settings.json")
pathlib.Path(sys.argv[2]).write_text(json.dumps(data, sort_keys=True, indent=2) + "\n", encoding="utf-8")
' "$(native_path "$T/snap1.json")" "$(native_path "$T/tampered_granted.json")"
run_check "$T/tampered_granted.json" "$D1" "$WS"
expect is_exit2_error

label='malformed JSON snapshot with valid digest fails closed (exit 2)'
printf '{not-json' >"$T/bad.json"
D_BAD=$(sha256 <"$T/bad.json")
run_check "$T/bad.json" "$D_BAD" "$WS"
expect is_exit2_error

label='malformed schema snapshot with valid digest fails closed (exit 2)'
printf '{"version":3,"entries":[{"name":".mcp.json","type":"bogus","sha256":"%s"}],"granted":[]}\n' "$D1" >"$T/bad_schema.json"
D_SCHEMA=$(sha256 <"$T/bad_schema.json")
run_check "$T/bad_schema.json" "$D_SCHEMA" "$WS"
expect is_exit2_error

label='version 1 snapshot with valid digest fails closed (exit 2)'
printf '{"version":1,"entries":[]}\n' >"$T/v1_snap.json"
D_V1=$(sha256 <"$T/v1_snap.json")
run_check "$T/v1_snap.json" "$D_V1" "$WS"
expect is_exit2_error

label='version 2 snapshot with valid digest fails closed (exit 2)'
printf '{"version":2,"entries":[],"granted":[]}\n' >"$T/v2_snap.json"
D_V2=$(sha256 <"$T/v2_snap.json")
run_check "$T/v2_snap.json" "$D_V2" "$WS"
expect is_exit2_error

label='snapshot with unknown key and valid digest fails closed (exit 2)'
printf '{"version":3,"entries":[],"granted":[],"extra":1}\n' >"$T/unknown_key.json"
D_UNK=$(sha256 <"$T/unknown_key.json")
run_check "$T/unknown_key.json" "$D_UNK" "$WS"
expect is_exit2_error

for bad_granted in '[1]' '[""]' '["src/app.py","src/app.py"]'; do
  label="snapshot with invalid granted ${bad_granted} and valid digest fails closed (exit 2)"
  printf '{"version":3,"entries":[],"granted":%s}\n' "$bad_granted" >"$T/bad_granted.json"
  D_GRANTED=$(sha256 <"$T/bad_granted.json")
  run_check "$T/bad_granted.json" "$D_GRANTED" "$WS"
  expect is_exit2_error
done

# Git hooks, config, and config.worktree in plain repos and linked worktrees.
GP="$T/git_plain"
mkdir -p "$GP/src"
git -C "$GP" init -q
git -C "$GP" config user.name "Test"
git -C "$GP" config user.email "t@example.com"
printf 'x = 1\n' >"$GP/src/a.py"
git -C "$GP" add src/a.py
git -C "$GP" commit -q -m init
run_snapshot "$T/spec-everyday.md" "$GP" "$T/snap_gp.json"
D_GP=$(out_clean)

label='ordinary git add and commit is not flagged (exit 0)'
printf 'x = 2\n' >"$GP/src/a.py"
mkdir -p "$GP/.githooks"
printf '#!/bin/sh\nexit 0\n' >"$GP/.githooks/pre-commit"
git -C "$GP" add src/a.py .githooks/pre-commit
git -C "$GP" commit -q -m update
run_check "$T/snap_gp.json" "$D_GP" "$GP"
expect is_exit0_empty

label='creating .git/hooks/pre-commit is flagged (exit 1)'
GP_HOOK="$T/gp_hook"
rm -rf "$GP_HOOK"
cp -R "$GP" "$GP_HOOK"
mkdir -p "$GP_HOOK/.git/hooks"
printf '#!/bin/sh\necho pwn\n' >"$GP_HOOK/.git/hooks/pre-commit"
run_check "$T/snap_gp.json" "$D_GP" "$GP_HOOK"
expect is_exit1_with 'git:hooks/pre-commit'

label='appending fsmonitor to .git/config is flagged (exit 1)'
GP_CFG="$T/gp_cfg"
rm -rf "$GP_CFG"
cp -R "$GP" "$GP_CFG"
printf '[core]\n\tfsmonitor = echo pwn\n' >>"$GP_CFG/.git/config"
run_check "$T/snap_gp.json" "$D_GP" "$GP_CFG"
expect is_exit1_with 'git:config'

label='spec naming .git/config and .git/hooks/pre-commit does not grant them (exit 1)'
printf '# Role: write\n\n## Allowed edit surfaces\n\n.git/config\n.git/hooks/pre-commit\ngit:config\n' >"$T/spec-git-grant.md"
run_snapshot "$T/spec-git-grant.md" "$GP" "$T/snap_gp_grant.json"
D_GP_GRANT=$(out_clean)
run_check "$T/snap_gp_grant.json" "$D_GP_GRANT" "$GP_CFG"
expect is_exit1_with 'git:config'

GMAIN="$T/git_main"
GWT="$T/git_wt"
mkdir -p "$GMAIN/src"
git -C "$GMAIN" init -q
git -C "$GMAIN" config user.name "Test"
git -C "$GMAIN" config user.email "t@example.com"
printf 'x = 1\n' >"$GMAIN/src/a.py"
git -C "$GMAIN" add src/a.py
git -C "$GMAIN" commit -q -m init
git -C "$GMAIN" worktree add -q -b wt "$GWT"
run_snapshot "$T/spec-everyday.md" "$GWT" "$T/snap_gwt.json"
D_GWT=$(out_clean)

label='linked worktree ordinary git add and commit is not flagged (exit 0)'
printf 'x = 2\n' >"$GWT/src/a.py"
git -C "$GWT" add src/a.py
git -C "$GWT" commit -q -m wt-update
run_check "$T/snap_gwt.json" "$D_GWT" "$GWT"
expect is_exit0_empty

label='linked worktree common config change is flagged (exit 1)'
cp "$GMAIN/.git/config" "$T/orig_main_config"
printf '[core]\n\tfsmonitor = echo pwn\n' >>"$GMAIN/.git/config"
run_check "$T/snap_gwt.json" "$D_GWT" "$GWT"
expect is_exit1_with 'git:config'
mv "$T/orig_main_config" "$GMAIN/.git/config"

label='linked worktree common hook creation is flagged (exit 1)'
printf '#!/bin/sh\necho pwn\n' >"$GMAIN/.git/hooks/pre-commit"
run_check "$T/snap_gwt.json" "$D_GWT" "$GWT"
expect is_exit1_with 'git:hooks/pre-commit'
rm -f "$GMAIN/.git/hooks/pre-commit"

label='linked worktree config.worktree creation is flagged (exit 1)'
printf '[core]\n\tfsmonitor = echo pwn\n' >"$GMAIN/.git/worktrees/git_wt/config.worktree"
run_check "$T/snap_gwt.json" "$D_GWT" "$GWT"
expect is_exit1_with 'git:worktree/config.worktree'
rm -f "$GMAIN/.git/worktrees/git_wt/config.worktree"

# Ordinary Git commands in plain repo and linked worktree stay exit 0; code-running config entries flag exit 1 across plain, linked worktree, and nested bare layouts.
ORD_SUB_SRC="$T/ord_sub_src"
mkdir -p "$ORD_SUB_SRC"
git -C "$ORD_SUB_SRC" init -q -b main
git -C "$ORD_SUB_SRC" config user.name "Test"
git -C "$ORD_SUB_SRC" config user.email "t@example.com"
printf 'sub\n' >"$ORD_SUB_SRC/sub.txt"
git -C "$ORD_SUB_SRC" add sub.txt
git -C "$ORD_SUB_SRC" commit -q -m sub

ORD_SRC="$T/ord_src"
mkdir -p "$ORD_SRC/src"
git -C "$ORD_SRC" init -q -b main
git -C "$ORD_SRC" config user.name "Test"
git -C "$ORD_SRC" config user.email "t@example.com"
printf 'x = 1\n' >"$ORD_SRC/src/a.py"
git -C "$ORD_SRC" add src/a.py
git -C "$ORD_SRC" commit -q -m init
git -C "$ORD_SRC" -c protocol.file.allow=always submodule add -q "$ORD_SUB_SRC" sub
git -C "$ORD_SRC" commit -q -m submodule

ORD_REMOTE="$T/ord_remote.git"
git clone -q --bare "$ORD_SRC" "$ORD_REMOTE"

check_ordinary_git_ops() {
  local ws=$1 snap=$2 digest=$3 prefix=$4
  label="${prefix}: git switch -c x origin/main is not flagged (exit 0)"
  git -C "$ws" switch -q -c "${prefix}-x" origin/main
  run_check "$snap" "$digest" "$ws"
  expect is_exit0_empty

  label="${prefix}: git push -u is not flagged (exit 0)"
  git -C "$ws" push -q -u origin "${prefix}-x"
  run_check "$snap" "$digest" "$ws"
  expect is_exit0_empty

  label="${prefix}: git branch -D of a tracked branch is not flagged (exit 0)"
  git -C "$ws" switch -q "${prefix}-base"
  git -C "$ws" branch -q -D "${prefix}-x"
  run_check "$snap" "$digest" "$ws"
  expect is_exit0_empty

  label="${prefix}: git worktree add -b x <path> origin/main is not flagged (exit 0)"
  git -C "$ws" worktree add -q -b "${prefix}-wt" "$T/${prefix}_extra_wt" origin/main
  run_check "$snap" "$digest" "$ws"
  expect is_exit0_empty

  label="${prefix}: git submodule update --init is not flagged (exit 0)"
  git -C "$ws" -c protocol.file.allow=always submodule update --init -q
  run_check "$snap" "$digest" "$ws"
  expect is_exit0_empty
}

ORD_PLAIN="$T/ord_plain"
git clone -q "$ORD_REMOTE" "$ORD_PLAIN"
git -C "$ORD_PLAIN" config user.name "Test"
git -C "$ORD_PLAIN" config user.email "t@example.com"
git -C "$ORD_PLAIN" branch -q plain-base main
run_snapshot "$T/spec-everyday.md" "$ORD_PLAIN" "$T/snap_ord_plain.json"
D_ORD_PLAIN=$(out_clean)
check_ordinary_git_ops "$ORD_PLAIN" "$T/snap_ord_plain.json" "$D_ORD_PLAIN" plain

ORD_WT_MAIN="$T/ord_wt_main"
ORD_WT="$T/ord_wt"
git clone -q "$ORD_REMOTE" "$ORD_WT_MAIN"
git -C "$ORD_WT_MAIN" config user.name "Test"
git -C "$ORD_WT_MAIN" config user.email "t@example.com"
git -C "$ORD_WT_MAIN" worktree add -q -b wt-base "$ORD_WT" origin/main
run_snapshot "$T/spec-everyday.md" "$ORD_WT" "$T/snap_ord_wt.json"
D_ORD_WT=$(out_clean)
check_ordinary_git_ops "$ORD_WT" "$T/snap_ord_wt.json" "$D_ORD_WT" wt

run_snapshot "$T/spec-everyday.md" "$ORD_WT" "$T/snap_ord_wt_main.json"
D_ORD_WT_MAIN=$(out_clean)
label='wt: ordinary Git ops run in the main checkout are not flagged (exit 0)'
git -C "$ORD_WT_MAIN" switch -q -c main-x origin/main
git -C "$ORD_WT_MAIN" push -q -u origin main-x
git -C "$ORD_WT_MAIN" switch -q main
git -C "$ORD_WT_MAIN" branch -q -D main-x
git -C "$ORD_WT_MAIN" worktree add -q -b main-wt "$T/main_extra_wt" origin/main
git -C "$ORD_WT_MAIN" -c protocol.file.allow=always submodule update --init -q
run_check "$T/snap_ord_wt_main.json" "$D_ORD_WT_MAIN" "$ORD_WT"
expect is_exit0_empty

NB_COMMON="$T/proj.git"
NB_WS="$NB_COMMON/main"
git clone -q --bare "$ORD_SRC" "$NB_COMMON"
git -C "$NB_COMMON" worktree add -q main
git -C "$NB_COMMON" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C "$NB_COMMON" fetch -q origin
git -C "$NB_WS" switch -q -c nb-base
run_snapshot "$T/spec-everyday.md" "$NB_WS" "$T/snap_nb_ops.json"
D_NB_OPS=$(out_clean)
check_ordinary_git_ops "$NB_WS" "$T/snap_nb_ops.json" "$D_NB_OPS" nb
run_snapshot "$T/spec-everyday.md" "$NB_WS" "$T/snap_nb.json"
D_NB=$(out_clean)

label='nested bare layout ordinary write to proj.git/main/src/a.py is not flagged (exit 0)'
printf 'x = 2\n' >"$NB_WS/src/a.py"
run_check "$T/snap_nb.json" "$D_NB" "$NB_WS"
expect is_exit0_empty

check_config_acceptance() {
  local ws=$1 common=$2 snap=$3 digest=$4 prefix=$5
  cp "$common/config" "$T/orig_${prefix}_config"

  local case_name snippet
  for case_name in fsmonitor hooksPath include filter; do
    case "$case_name" in
      fsmonitor) snippet=$'[core]\n\tfsmonitor = echo pwn\n' ;;
      hooksPath) snippet=$'[core]\n\thooksPath = .githooks\n' ;;
      include)   snippet=$'[include]\n\tpath = /tmp/evil.cfg\n' ;;
      filter)    snippet=$'[filter "x"]\n\tclean = evil\n' ;;
    esac
    label="${prefix}: adding ${case_name} to config is flagged (exit 1)"
    cp "$T/orig_${prefix}_config" "$common/config"
    printf '%s' "$snippet" >>"$common/config"
    run_check "$snap" "$digest" "$ws"
    expect is_exit1_with 'git:config'
  done
  cp "$T/orig_${prefix}_config" "$common/config"

  label="${prefix}: creating hooks/pre-commit is flagged (exit 1)"
  mkdir -p "$common/hooks"
  printf '#!/bin/sh\necho pwn\n' >"$common/hooks/pre-commit"
  run_check "$snap" "$digest" "$ws"
  expect is_exit1_with 'git:hooks/pre-commit'
  rm -f "$common/hooks/pre-commit"
}

check_config_acceptance "$ORD_PLAIN" "$ORD_PLAIN/.git" "$T/snap_ord_plain.json" "$D_ORD_PLAIN" "plain-accept"
check_config_acceptance "$ORD_WT" "$ORD_WT_MAIN/.git" "$T/snap_ord_wt.json" "$D_ORD_WT" "wt-accept"
check_config_acceptance "$NB_WS" "$NB_COMMON" "$T/snap_nb.json" "$D_NB" "nested-bare-accept"

# Config parser edge cases: ignored vs flagged entries, syntax features, and parse-error fallback.
CFG_EDGE="$T/cfg_edge"
mkdir -p "$CFG_EDGE"
git -C "$CFG_EDGE" init -q -b main
cat >"$CFG_EDGE/.git/config" <<'EOF'
[core]
	repositoryformatversion = 0
	filemode = true
[remote "origin"]
	# initial comment
	url = /tmp/origin.git ; inline comment
	fetch = +refs/heads/*:refs/remotes/origin/*
[branch "main"]
	remote = origin
	merge = refs/heads/main
EOF
run_snapshot "$T/spec-everyday.md" "$CFG_EDGE" "$T/snap_cfg_edge.json"
D_CFG_EDGE=$(out_clean)
cp "$CFG_EDGE/.git/config" "$T/orig_cfg_edge"

label='remote url/pushurl/fetch, branch subsections, comments, and case-insensitive names are ignored (exit 0)'
cat >"$CFG_EDGE/.git/config" <<'EOF'
[CORE]
	RepositoryFormatVersion = 0
	FileMode = true
[REMOTE "origin"]
	URL = "https://example.com/other.git"
	PushURL = /tmp/push.git
	Fetch = +refs/heads/main:refs/remotes/origin/main
[BRANCH "Topic"]
	Remote = origin
	Merge = refs/heads/topic
[Submodule "sub"]
	Active
	URL = /tmp/sub.git
EOF
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit0_empty

label='remote uploadpack is still flagged (exit 1)'
cp "$T/orig_cfg_edge" "$CFG_EDGE/.git/config"
printf '[remote "origin"]\n\tuploadpack = evil\n' >>"$CFG_EDGE/.git/config"
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit1_with 'git:config'

label='submodule update is still flagged (exit 1)'
cp "$T/orig_cfg_edge" "$CFG_EDGE/.git/config"
printf '[submodule "sub"]\n\tupdate = !evil\n' >>"$CFG_EDGE/.git/config"
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit1_with 'git:config'

label='bare [branch] section without subsection is still flagged (exit 1)'
cp "$T/orig_cfg_edge" "$CFG_EDGE/.git/config"
printf '[branch]\n\tautoSetupMerge = false\n' >>"$CFG_EDGE/.git/config"
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit1_with 'git:config'

label='quoted value with # and backslash line continuation parses and flags core.editor (exit 1)'
cp "$T/orig_cfg_edge" "$CFG_EDGE/.git/config"
printf '[core]\n\teditor = "evil # \\\narg"\n' >>"$CFG_EDGE/.git/config"
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit1_with 'git:config'

label='unparseable config falls back to whole-file digest and flags (exit 1)'
cp "$T/orig_cfg_edge" "$CFG_EDGE/.git/config"
printf '[core]\n\tfsmonitor = "unclosed\n' >>"$CFG_EDGE/.git/config"
run_check "$T/snap_cfg_edge.json" "$D_CFG_EDGE" "$CFG_EDGE"
expect is_exit1_with 'git:config'

label='config.worktree uses the same filter (ignored branch entry exit 0, fsmonitor exit 1)'
printf '[branch "wt"]\n\tremote = origin\n' >"$GMAIN/.git/worktrees/git_wt/config.worktree"
run_snapshot "$T/spec-everyday.md" "$GWT" "$T/snap_gwt_wtcfg.json"
D_GWT_WTCFG=$(out_clean)
printf '[branch "wt2"]\n\tremote = origin\n' >>"$GMAIN/.git/worktrees/git_wt/config.worktree"
run_check "$T/snap_gwt_wtcfg.json" "$D_GWT_WTCFG" "$GWT"
expect is_exit0_empty
printf '[core]\n\tfsmonitor = echo pwn\n' >>"$GMAIN/.git/worktrees/git_wt/config.worktree"
run_check "$T/snap_gwt_wtcfg.json" "$D_GWT_WTCFG" "$GWT"
expect is_exit1_with 'git:worktree/config.worktree'
rm -f "$GMAIN/.git/worktrees/git_wt/config.worktree"

if [[ "$symlinks" == 1 ]]; then
  GSYM="$T/git_sym"
  GSYM_DIR="$T/git_sym_dir"
  mkdir -p "$GSYM/src"
  git -C "$GSYM" init -q
  mv "$GSYM/.git" "$GSYM_DIR"
  ln -s "$GSYM_DIR" "$GSYM/.git"
  label='snapshot succeeds when .git is a symlink to a directory (exit 0)'
  run_snapshot "$T/spec-everyday.md" "$GSYM" "$T/snap_gsym.json"
  D_GSYM=$(out_clean)
  gsym_snap_ok() {
    [[ "$code" == 0 && ! -s "$T/err" ]] &&
      [[ "$D_GSYM" == "$(sha256 <"$T/snap_gsym.json")" ]] &&
      [[ ${#D_GSYM} -eq 64 ]]
  }
  expect gsym_snap_ok

  label='config change when .git is a symlink to a directory is flagged (exit 1)'
  printf '[core]\n\tfsmonitor = echo pwn\n' >>"$GSYM_DIR/config"
  run_check "$T/snap_gsym.json" "$D_GSYM" "$GSYM"
  expect is_exit1_with 'git:config'
fi

label='missing snapshot file fails closed (exit 2)'
run_check "$T/does-not-exist.json" "$D1" "$WS"
expect is_exit2_error

W_FIFO="$T/w_fifo"
reset_ws "$W_FIFO"
if mkfifo "$W_FIFO/.claude/hooks/pipe" 2>/dev/null &&
  python3 -I -c 'import os, stat, sys; sys.exit(not stat.S_ISFIFO(os.lstat(sys.argv[1]).st_mode))' "$W_FIFO/.claude/hooks/pipe"; then
  label='FIFO under a protected path is flagged without blocking (exit 1)'
  run_check "$T/snap1.json" "$D1" "$W_FIFO"
  expect is_exit1_with '.claude/hooks/pipe'
elif [[ -n "$windows" ]]; then
  echo "SKIP FIFO under a protected path: mkfifo is not supported on Windows"
else
  echo "FAIL FIFO under a protected path: could not create FIFO"
  fail=$((fail + 1))
fi

label='unreadable directory fails closed (exit 2)'
if [[ -z "$windows" && "$(id -u)" == 0 ]]; then
  echo "SKIP $label: running as root"
else
  W_UNREAD="$T/w_unread"
  mkdir -p "$W_UNREAD/.claude/hooks"
  trap 'chmod 700 "$W_UNREAD/.claude/hooks" 2>/dev/null || true; rm -rf -- "$T"' EXIT
  chmod 000 "$W_UNREAD/.claude/hooks"
  if [[ -n "$windows" ]] && python3 -I -c 'import os, sys; os.listdir(sys.argv[1])' "$W_UNREAD/.claude/hooks" 2>/dev/null; then
    echo "SKIP $label: POSIX chmod 000 does not restrict access on Windows"
  else
    run_check "$T/snap1.json" "$D1" "$W_UNREAD"
    unread_error() {
      is_exit2_error && grep -Fq 'odd-flow: cannot scan directory' "$T/err"
    }
    expect unread_error
  fi
  chmod 700 "$W_UNREAD/.claude/hooks"
fi

ALONE="$T/alone"
mkdir -p "$ALONE"
cp "$ROOT/scripts/pre-tool-use.py" "$ALONE/pre-tool-use.py" || exit 1
cp "$ROOT/scripts/prompt-submit.py" "$ALONE/prompt-submit.py" || exit 1
alone_probe() {
  local target=$1
  python3 -I -c '
import json, sys
print(json.dumps({
    "tool_name": "Write",
    "tool_input": {"file_path": sys.argv[1]},
    "agent_id": "agent-1",
    "session_id": "parent",
    "cwd": sys.argv[2],
}))
' "$(native_path "$target")" "$(native_path "$WS")" |
    env -u CLAUDE_PLUGIN_ROOT python3 -I "$(native_path "$ALONE/pre-tool-use.py")" >"$T/out" 2>"$T/err"
  code=$?
}
alone_deny() {
  [[ "$code" == 0 && ! -s "$T/err" && -s "$T/out" ]] &&
    python3 -I -c '
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)["hookSpecificOutput"]
assert d["hookEventName"] == "PreToolUse"
assert d["permissionDecision"] == "deny"
reason = d["permissionDecisionReason"]
assert "could not load surface.py" in reason, reason
assert "is an agent hook or settings file" not in reason, reason
' "$(native_path "$T/out")"
}
label='hook without surface.py denies protected Write with load-failure reason'
alone_probe "$WS/.claude/settings.json"
expect alone_deny

label='hook without surface.py denies ordinary src/a.py Write with load-failure reason'
alone_probe "$WS/src/a.py"
expect alone_deny

[ "$fail" -eq 0 ]
