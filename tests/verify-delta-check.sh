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

# A verify candidate: an unreferenced commit of the given paths on top of HEAD.
candidate() {
  local tree
  GIT_INDEX_FILE="$T/index" g read-tree HEAD &&
    GIT_INDEX_FILE="$T/index" g add -- "$@" &&
    tree=$(GIT_INDEX_FILE="$T/index" g write-tree) &&
    g commit-tree "$tree" -p HEAD -m candidate
}

short() { g rev-parse --short "$1"; }

run() {
  local dir=$1
  shift
  # -X utf8: Windows Python otherwise writes redirected output in the ANSI code page.
  (cd "$dir" && python3 -I -X utf8 "$CLI" "$@") >"$T/out" 2>"$T/err"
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
rejects() { [[ "$code" == 2 && ! -s "$T/out" && "$(cat "$T/err")" == "odd-flow: "?* ]]; }

verified='verified: no unverified paths outside odd/tasks/'

git init -q "$T/repo" || exit 1
change app.py base
commit base
empty_cand=$(g commit-tree "$(g mktree </dev/null)" -m empty) || exit 1
label='a root commit without a covering candidate is named'
run "$T/repo" "$empty_cand"
report prints 1 "unverified commits:
  $(short HEAD) base
unverified paths:
  app.py"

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
label='a candidate without a parent is rejected'
run "$T/repo" "$orphan"
rejects_orphan() { rejects && [[ "$(cat "$T/err")" == *"$orphan"* ]]; }
report rejects_orphan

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

change seq_a.py one
seq_first=$(candidate seq_a.py) || exit 1
commit 'seq unit one'
change seq_a.py two
change seq_b.py two
seq_second=$(candidate seq_a.py seq_b.py) || exit 1
commit 'seq unit two'
change seq_a.py one
commit 'revert seq_a'
label='a revert to the file version of an earlier candidate is unverified'
run "$T/repo" "$seq_first" "$seq_second"
report prints 1 "unverified commits:
  $(short HEAD) revert seq_a
unverified paths:
  seq_a.py"

change seq_c.py late
commit 'add seq_c'
label='a revert is still named beside another unverified path'
run "$T/repo" "$seq_first" "$seq_second"
report prints 1 "unverified commits:
  $(short HEAD) add seq_c
  $(short HEAD~1) revert seq_a
unverified paths:
  seq_a.py
  seq_c.py"

change tri_a.py one
tri_first=$(candidate tri_a.py) || exit 1
commit 'tri unit one'
change tri_b.py one
tri_second=$(candidate tri_b.py) || exit 1
commit 'tri unit two'
change tri_c.py one
tri_third=$(candidate tri_c.py) || exit 1
commit 'tri unit three'
g rm -q tri_b.py
commit 'roll back tri_b'
label='a rollback of a middle unit is unverified'
run "$T/repo" "$tri_first" "$tri_second" "$tri_third"
report prints 1 "unverified commits:
  $(short HEAD) roll back tri_b
unverified paths:
  tri_b.py"

change par_a.py one
change par_b.py two
par_first=$(candidate par_a.py) || exit 1
par_second=$(candidate par_b.py) || exit 1
g add -- par_a.py && g commit -q -m 'land parallel unit one' || exit 1
commit 'land parallel unit two'
change par_b.py three
commit 'tweak parallel unit two'
label='candidates from one base landed apart name neither landing commit'
run "$T/repo" "$par_first" "$par_second"
report prints 1 "unverified commits:
  $(short HEAD) tweak parallel unit two
unverified paths:
  par_b.py"

change both_a.py one
change both_b.py two
both_first=$(candidate both_a.py) || exit 1
both_second=$(candidate both_b.py) || exit 1
commit 'land both units'
change both_a.py three
commit 'tweak both_a'
label='candidates from one base landed together do not name the landing commit'
run "$T/repo" "$both_first" "$both_second"
report prints 1 "unverified commits:
  $(short HEAD) tweak both_a
unverified paths:
  both_a.py"

change old_name.py kept
commit 'add old_name'
g mv old_name.py new_name.py
renaming=$(candidate old_name.py new_name.py) || exit 1
commit 'rename unit'
label='a candidate that renames a file covers both names'
run "$T/repo" "$renaming"
report prints 0 "$verified"

g mv new_name.py moved.py
commit 'rename after verify'
label='a rename after verify lists both names'
run "$T/repo" "$renaming"
report prints 1 "unverified commits:
  $(short HEAD) rename after verify
unverified paths:
  moved.py
  new_name.py"

change 'glob/[v].py' one
change glob/v.py one
globbed=$(candidate glob) || exit 1
commit 'glob unit'
change glob/v.py two
commit 'edit v'
change 'glob/[v].py' two
commit 'edit the bracketed name'
change glob/v.py one
commit 'restore v'
label='a file name with glob characters matches only itself'
run "$T/repo" "$globbed"
report prints 1 "unverified commits:
  $(short HEAD~1) edit the bracketed name
unverified paths:
  glob/[v].py"

change near.py one
near=$(candidate near.py) || exit 1
commit 'near unit'
change odd/tasks_other/x.md notes
commit 'write beside the task directory'
label='only the task directory itself is ignored'
run "$T/repo" "$near"
report prints 1 "unverified commits:
  $(short HEAD) write beside the task directory
unverified paths:
  odd/tasks_other/x.md"

change clash.py base
clash=$(candidate clash.py) || exit 1
commit 'clash unit'
trunk=$(g symbolic-ref --short HEAD) || exit 1
g checkout -q -b side || exit 1
change clash.py side
commit 'side edit'
g checkout -q "$trunk" || exit 1
change clash.py trunk
commit 'trunk edit'
g merge -q side >/dev/null 2>&1
change clash.py resolved
commit 'resolve the merge'
label='a conflict resolution after verify is named with both sides'
run "$T/repo" "$clash"
resolution() {
  [[ "$code" == 1 && ! -s "$T/err" && "$(wc -l <"$T/stdout" | tr -d ' ')" == 6 ]] &&
    [[ "$(grep -cE ' (resolve the merge|side edit|trunk edit)$' "$T/stdout")" == 3 ]] &&
    [[ "$(tail -n 1 "$T/stdout")" == '  clash.py' ]]
}
report resolution

change never.py one
never=$(candidate never.py) || exit 1
label='a candidate that never landed leaves its path unverified'
run "$T/repo" "$never"
report prints 1 "unverified commits:
unverified paths:
  never.py"
rm "$T/repo/never.py"

change ord_a.py one
ord_first=$(candidate ord_a.py) || exit 1
change ord_u.py unrelated
g add -- ord_u.py && g commit -q -m 'unrelated between the bases' || exit 1
change ord_b.py two
ord_second=$(candidate ord_b.py) || exit 1
commit 'land both ordered units'
label='a candidate verified first on a newer base does not hide older commits'
run "$T/repo" "$ord_second" "$ord_first"
report prints 1 "unverified commits:
  $(short HEAD~1) unrelated between the bases
unverified paths:
  ord_u.py"

change soh_msg.py one
soh_subject=$(candidate soh_msg.py) || exit 1
commit 'land soh_msg'
change soh_msg.py two
commit $'tweak\001soh subject'
label='a commit subject containing SOH is printed whole'
run "$T/repo" "$soh_subject"
report prints 1 "unverified commits:
  $(short HEAD) "$'tweak\001soh subject'"
unverified paths:
  soh_msg.py"

g checkout -q -b ours_side || exit 1
change ours.py one
ours_cand=$(candidate ours.py) || exit 1
commit 'land ours candidate'
g checkout -q "$trunk" || exit 1
g merge -q -s ours ours_side -m 'discard ours_side' >/dev/null || exit 1
label='a merge that discards a verified branch names the merge commit'
run "$T/repo" "$ours_cand"
report prints 1 "unverified commits:
  $(short HEAD) discard ours_side
unverified paths:
  ours.py"

change clean_ok.py one
clean_cand=$(candidate clean_ok.py) || exit 1
commit 'land clean_ok'
g checkout -q -b clean_side || exit 1
change clean_unverified.py one
commit 'side unverified change'
clean_side_sha=$(short HEAD)
g checkout -q "$trunk" || exit 1
change clean_ok2.py two
clean_cand2=$(candidate clean_ok2.py) || exit 1
commit 'land clean_ok2'
g merge -q --no-edit clean_side -m 'merge clean_side' >/dev/null || exit 1
label='an ordinary clean merge of an unverified branch does not name the merge commit'
run "$T/repo" "$clean_cand" "$clean_cand2"
report prints 1 "unverified commits:
  $clean_side_sha side unverified change
unverified paths:
  clean_unverified.py"

root_a=$(g commit-tree "$(g mktree </dev/null)" -m 'root a') || exit 1
cand_a=$(g commit-tree "$(g mktree </dev/null)" -p "$root_a" -m 'cand a') || exit 1
root_b=$(g commit-tree "$(g mktree </dev/null)" -m 'root b') || exit 1
cand_b=$(g commit-tree "$(g mktree </dev/null)" -p "$root_b" -m 'cand b') || exit 1
label='candidates from unrelated histories fail with a reason'
run "$T/repo" "$cand_a" "$cand_b"
report rejects

git init -q "$T/rawrepo" || exit 1
gr() { git -C "$T/rawrepo" -c user.name=t -c user.email=t@example.invalid "$@"; }
raw_blob=$(printf 'same\n' | gr hash-object -w --stdin) || exit 1
raw_base=$(gr commit-tree "$(gr mktree </dev/null)" -m 'raw base') || exit 1
raw_tree1=$(printf '100644 blob %s\t\200\0' "$raw_blob" | gr mktree -z) || exit 1
raw_c1=$(gr commit-tree "$raw_tree1" -p "$raw_base" -m 'add x80') || exit 1
raw_tree2=$({ printf '100644 blob %s\t\200\0' "$raw_blob"; printf '100644 blob %s\t\201\0' "$raw_blob"; } | gr mktree -z) || exit 1
raw_c2=$(gr commit-tree "$raw_tree2" -p "$raw_c1" -m 'add x81') || exit 1
gr update-ref HEAD "$raw_c2" || exit 1
label='two distinct non-UTF-8 path names do not collapse into one key'
run "$T/rawrepo" "$raw_c1"
report prints 1 "unverified commits:
  $(gr rev-parse --short "$raw_c2") add x81
unverified paths:
  "$'\xef\xbf\xbd'

# Built with plumbing, no files: Windows Git Bash rewrites control characters in file names.
raw_commit() {
  local msg=$1 parent=$2 tree parent_args=()
  shift 2
  [[ -n "$parent" ]] && parent_args=(-p "$parent")
  tree=$(while (($#)); do printf '100644 blob %s\t%s\0' "$1" "$2"; shift 2; done | gr mktree -z) &&
    gr commit-tree "$tree" ${parent_args[@]+"${parent_args[@]}"} -m "$msg"
}
blob_one=$(printf 'one\n' | gr hash-object -w --stdin) || exit 1
blob_two=$(printf 'two\n' | gr hash-object -w --stdin) || exit 1
blob_bad=$(printf 'unverified\n' | gr hash-object -w --stdin) || exit 1
rawshort() { gr rev-parse --short "$1"; }

base=$(raw_commit base '') || exit 1
plain_x=$(raw_commit candidate "$base" "$blob_one" x) || exit 1
unit_x=$(raw_commit 'unit x' "$base" "$blob_one" x) || exit 1
nl_c=$(raw_commit 'add a name that starts with a newline' "$unit_x" "$blob_one" x "$blob_two" $'\nx') || exit 1
gr update-ref HEAD "$nl_c" || exit 1
label='a name that starts with a newline is a distinct path'
run "$T/rawrepo" "$plain_x"
report prints 1 "unverified commits:
  $(rawshort HEAD) add a name that starts with a newline
unverified paths:
  "$'\nx'

soh=$(raw_commit candidate "$base" "$blob_one" soh_ok.py) || exit 1
soh_land=$(raw_commit 'land soh_ok with an unverified file' "$base" "$blob_one" soh_ok.py "$blob_one" $'\001soh_ok.py' "$blob_bad" $'\001soh_sneak.py') || exit 1
gr update-ref HEAD "$soh_land" || exit 1
label='a name that starts with SOH is a distinct unverified path'
run "$T/rawrepo" "$soh"
report prints 1 "unverified commits:
  $(rawshort HEAD) land soh_ok with an unverified file
unverified paths:
  "$'\001soh_ok.py'"
  "$'\001soh_sneak.py'

# Bash on Windows drops a carriage return written as $'...' inside $( ).
cr_name=$'cr_a\rb.py'
crlf_name=$'cr_a\r\nb.py'
cr=$(raw_commit candidate "$base" "$blob_one" "$cr_name" "$blob_one" "$crlf_name") || exit 1
cr_land=$(raw_commit 'land names with carriage returns' "$base" "$blob_one" "$cr_name" "$blob_one" "$crlf_name") || exit 1
cr_lf=$(raw_commit 'add the line feed name' "$cr_land" "$blob_one" "$cr_name" "$blob_one" "$crlf_name" "$blob_one" $'cr_a\nb.py') || exit 1
gr update-ref HEAD "$cr_lf" || exit 1
label='a line feed name beside verified CR and CRLF names is unverified'
run "$T/rawrepo" "$cr"
report prints 1 "unverified commits:
  $(rawshort HEAD) add the line feed name
unverified paths:
  "$'cr_a\nb.py'

cr_tweak=$(raw_commit 'tweak the carriage return name' "$cr_lf" "$blob_two" "$cr_name" "$blob_one" "$crlf_name" "$blob_one" $'cr_a\nb.py') || exit 1
gr update-ref HEAD "$cr_tweak" || exit 1
label='a carriage return in a listed name is printed as is'
run "$T/rawrepo" "$cr"
# The raw output, since the normalized copy drops carriage returns; grep reads a lone carriage return as a line end on Windows.
keeps_cr() { [[ "$code" == 1 && ! -s "$T/err" && "$(<"$T/out")" == *"  $cr_name"* ]]; }
report keeps_cr

label='a missing candidate is a usage error'
run "$T/repo"
report rejects
label='an unknown flag is a usage error'
run "$T/repo" --nope "$first"
report rejects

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
