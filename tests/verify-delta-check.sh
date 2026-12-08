#!/usr/bin/env bash
# Exercise only the public CLI against a throwaway repository.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CLI="$ROOT/skills/odd-flow/scripts/verify_delta.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
fail=0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$T"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

g() { git -C "$T/repo" -c user.name=t -c user.email=t@example.invalid "$@"; }

change() {
  mkdir -p "$(dirname -- "$T/repo/$1")"
  printf '%s\n' "$2" >"$T/repo/$1"
}

commit() {
  g add -A && g commit -q -m "$1" || exit 1
}

# A verify candidate: an unreferenced commit of one path on top of HEAD.
candidate() {
  local tree
  GIT_INDEX_FILE="$T/index" g read-tree HEAD &&
    GIT_INDEX_FILE="$T/index" g add -- "$1" &&
    tree=$(GIT_INDEX_FILE="$T/index" g write-tree) &&
    g commit-tree "$tree" -p HEAD -m candidate
}

short() { g rev-parse --short "$1"; }

run() {
  local dir=$1
  shift
  (cd "$dir" && python3 -I "$CLI" "$@") >"$T/out" 2>"$T/err"
  code=$?
  tr -d '\r' <"$T/out" >"$T/stdout"
}

report() {
  if "$@"; then
    echo "PASS $label"
  else
    echo "FAIL $label (exit $code)"
    cat "$T/out" "$T/err"
    fail=$((fail + 1))
  fi
}

prints() { [[ "$code" == "$1" && ! -s "$T/err" && "$(cat "$T/stdout")" == "$2" ]]; }
rejects() { [[ "$code" == 2 && ! -s "$T/out" && "$(cat "$T/err")" == "odd-flow: "* ]]; }

verified='verified: HEAD matches the verified candidate'

git init -q "$T/repo" || exit 1
change app.py base
commit base

change app.py one
first=$(candidate app.py) || exit 1
commit 'unit one'
label='the committed candidate change is verified'
run "$T/repo" "$first"
report prints 0 "$verified"

change odd/tasks/x.md notes
commit 'record the task'
label='feature document edits never count'
run "$T/repo" "$first"
report prints 0 "$verified"

change lib/two.py two
second=$(candidate lib/two.py) || exit 1
commit 'unit two'
label='each unit is covered by its own candidate'
run "$T/repo" "$first" "$second"
report prints 0 "$verified"

change 'lib/late [1].py' late
commit 'late fix'
change 'lib/late [1].py' later
change odd/tasks/x.md more
commit 'later tweak'
expected="unverified commits:
  $(short HEAD) later tweak
  $(short HEAD~1) late fix
unverified paths:
  lib/late [1].py"
label='later commits and their paths are named once, newest first, from a subdirectory'
run "$T/repo/lib" "$first" "$second"
report prints 1 "$expected"

orphan=$(g commit-tree "$(g rev-parse 'HEAD~2^{tree}')" -m orphan) || exit 1
label='a candidate without a parent reads the history of HEAD'
run "$T/repo" "$orphan"
report prints 1 "$expected"

change app.py three
third=$(candidate app.py) || exit 1
commit 'unit three'
change app.py four
commit 'tweak unit three'
label='a later change to a verified path does not name the commit that landed it'
run "$T/repo" "$third"
report prints 1 "unverified commits:
  $(short HEAD) tweak unit three
unverified paths:
  app.py"

change a.py one
fourth=$(candidate a.py) || exit 1
commit 'unit four'
change b.py two
fifth=$(candidate b.py) || exit 1
commit 'unit five'
change b.py tweak
commit 'tweak unit five'
label='with several candidates no commit that landed one of them is named'
run "$T/repo" "$fourth" "$fifth"
report prints 1 "unverified commits:
  $(short HEAD) tweak unit five
unverified paths:
  b.py"

label='an unknown SHA is rejected'
run "$T/repo" "$first" 0123456789012345678901234567890123456789
report rejects
label='a non-commit object is rejected'
run "$T/repo" "$(g rev-parse 'HEAD^{tree}')"
report rejects
label='a directory outside a work tree is rejected'
mkdir "$T/plain"
run "$T/plain" "$first"
report rejects

[[ "$fail" == 0 ]]
