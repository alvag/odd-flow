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

# --- working-copy mode tests ---
SURFACE="$ROOT/skills/odd-flow/scripts/surface.py"
wc_verified='verified: working copy matches the verified candidates outside odd/tasks/'

git init -q "$T/wcrepo" || exit 1
wcg() { git -C "$T/wcrepo" -c user.name=t -c user.email=t@example.invalid "$@"; }
wc_change() {
  mkdir -p "$(dirname -- "$T/wcrepo/$1")"
  printf '%s\n' "$2" >"$T/wcrepo/$1"
}
wc_cand() {
  local tree
  GIT_INDEX_FILE="$T/wcindex" wcg read-tree HEAD &&
    GIT_INDEX_FILE="$T/wcindex" wcg add -- "$@" &&
    tree=$(GIT_INDEX_FILE="$T/wcindex" wcg write-tree) &&
    wcg commit-tree "$tree" -p HEAD -m candidate
}
wc_surface() {
  (cd "$T/wcrepo" && python3 -I -X utf8 "$SURFACE" "$@")
}

wc_change app.py base
wc_change kept.py base
wc_change deleted.py gone
wc_change tracked_mode.sh 'echo hi'
wc_change odd/tasks/tracked.md base
printf '*.log\n' >"$T/wcrepo/.gitignore"
wcg add -A && wcg commit -q -m 'initial' || exit 1

cat >"$T/wc_spec.md" <<'EOF'
# Role: write
## Allowed edit surfaces
app.py
deleted.py
EOF
wc_base=$(wc_surface baseline) || exit 1
wc_change app.py unstaged_v1
wc_pinned=$(wc_surface pin "$wc_base" "$T/wc_spec.md") || exit 1

label='working-copy: unstaged surface.py pin edit exits 0'
run "$T/wcrepo" --working-copy "$wc_pinned"
report prints 0 "$wc_verified"

label='working-copy: HEAD mode still reports uncommitted surface.py pin edit'
run "$T/wcrepo" "$wc_pinned"
report prints 1 "unverified commits:
unverified paths:
  app.py"

label='working-copy: works from a subdirectory'
mkdir -p "$T/wcrepo/sub"
run "$T/wcrepo/sub" --working-copy "$wc_pinned"
report prints 0 "$wc_verified"
rmdir "$T/wcrepo/sub"

# Reset app.py to HEAD for the remaining repo cases.
wcg checkout -q -- app.py

wc_change app.py v1
wcg add app.py
staged_cand=$(wc_cand app.py) || exit 1
wc_change app.py v2
label='working-copy: staged-then-edited path is a working difference only'
run "$T/wcrepo" --working-copy "$staged_cand"
report prints 1 "working file differs from candidate:
  app.py"

wc_change app.py v2
wcg add app.py
wc_change app.py v1
label='working-copy: staged different version with matching working file is a staged difference only'
run "$T/wcrepo" --working-copy "$staged_cand"
report prints 1 "staged differs from candidate:
  app.py"

wcg reset -q HEAD -- app.py
wcg checkout -q -- app.py
wc_change app.py v1
cand_keep=$(wc_cand app.py) || exit 1
rm "$T/wcrepo/app.py"
label='working-copy: working deletion of an owned path is working difference only'
run "$T/wcrepo" --working-copy "$cand_keep"
report prints 1 "working file differs from candidate:
  app.py"

wcg rm -q app.py
label='working-copy: staged deletion of an owned path lists staged and working differences'
run "$T/wcrepo" --working-copy "$cand_keep"
report prints 1 "staged differs from candidate:
  app.py
working file differs from candidate:
  app.py"

wcg reset -q HEAD -- app.py
wcg checkout -q -- app.py

wc_del_base=$(wc_surface baseline) || exit 1
rm "$T/wcrepo/deleted.py"
cand_del=$(wc_surface pin "$wc_del_base" "$T/wc_spec.md") || exit 1
label='working-copy: candidate deletion matches unstaged working deletion'
run "$T/wcrepo" --working-copy "$cand_del"
report prints 0 "$wc_verified"

wcg rm -q deleted.py
label='working-copy: candidate deletion matches staged deletion'
run "$T/wcrepo" --working-copy "$cand_del"
report prints 0 "$wc_verified"

wc_change deleted.py restored
label='working-copy: restoring a candidate-deleted file fails as working difference'
run "$T/wcrepo" --working-copy "$cand_del"
report prints 1 "working file differs from candidate:
  deleted.py"
wcg reset -q HEAD -- deleted.py
wcg checkout -q -- deleted.py

# Mode changes (executable bit)
clean_c=$(wc_cand app.py) || exit 1
wcg update-index --chmod=+x app.py
label='working-copy: staged executable-bit change on non-owned path is uncovered'
run "$T/wcrepo" --working-copy "$clean_c"
report prints 1 "changed paths no candidate covers:
  app.py"
wcg update-index --chmod=-x app.py

if [[ "$(wcg config --bool core.filemode 2>/dev/null)" == true ]]; then
  chmod +x "$T/wcrepo/tracked_mode.sh"
  label='working-copy: working executable-bit change on non-owned path is uncovered'
  run "$T/wcrepo" --working-copy "$clean_c"
  report prints 1 "changed paths no candidate covers:
  tracked_mode.sh"

  mode_cand=$(wc_cand tracked_mode.sh) || exit 1
  label='working-copy: candidate covering executable-bit change exits 0'
  run "$T/wcrepo" --working-copy "$mode_cand"
  report prints 0 "$wc_verified"

  chmod -x "$T/wcrepo/tracked_mode.sh"
  label='working-copy: reverted working executable-bit differs from mode candidate'
  run "$T/wcrepo" --working-copy "$mode_cand"
  report prints 1 "working file differs from candidate:
  tracked_mode.sh"
fi

# odd/tasks/ excluded everywhere
wc_change odd/tasks/untracked.md u
wc_change odd/tasks/staged.md s
wcg add odd/tasks/staged.md
wc_change odd/tasks/tracked.md modified
label='working-copy: odd/tasks/ paths are excluded everywhere'
run "$T/wcrepo" --working-copy "$clean_c"
report prints 0 "$wc_verified"
wcg reset -q HEAD -- odd/tasks/staged.md
rm "$T/wcrepo/odd/tasks/untracked.md" "$T/wcrepo/odd/tasks/staged.md"
wcg checkout -q -- odd/tasks/tracked.md

# Non-owned paths: untracked, staged new, tracked edit, tracked delete, rm --cached, section order
wc_change app.py owned_v1
owned_c=$(wc_cand app.py) || exit 1
wc_change app.py staged_v2
wcg add app.py
wc_change app.py working_v3
wc_change untracked.py u
wc_change staged_new.py sn
wcg add staged_new.py
wc_change kept.py edited
label='working-copy: all four sections printed in order'
run "$T/wcrepo" --working-copy "$owned_c"
report prints 1 "staged differs from candidate:
  app.py
working file differs from candidate:
  app.py
untracked paths:
  untracked.py
changed paths no candidate covers:
  kept.py
  staged_new.py"

wcg reset -q HEAD -- app.py staged_new.py
rm "$T/wcrepo/untracked.py" "$T/wcrepo/staged_new.py"
wcg checkout -q -- app.py kept.py

wcg rm -q --cached kept.py
label='working-copy: git rm --cached on tracked non-owned file is uncovered not untracked'
run "$T/wcrepo" --working-copy "$clean_c"
report prints 1 "changed paths no candidate covers:
  kept.py"
wcg reset -q HEAD -- kept.py

# Ignored files and baseline trailer agreement
wc_change debug.log secret
label='working-copy: ignored file excluded without --ignored'
run "$T/wcrepo" --working-copy "$clean_c"
report prints 0 "$wc_verified"

label='working-copy: ignored file listed under untracked paths with --ignored'
run "$T/wcrepo" --working-copy --ignored "$clean_c"
report prints 1 "untracked paths:
  debug.log"
rm "$T/wcrepo/debug.log"

wc_ign_base=$(wc_surface baseline --ignored) || exit 1
wc_change app.py ign_edit
wc_ign_cand=$(wc_surface pin "$wc_ign_base" "$T/wc_spec.md" --ignored --base "$wc_ign_base") || exit 1
label='working-copy: matching --ignored with ignored baseline exits 0'
run "$T/wcrepo" --working-copy --ignored "$wc_ign_cand"
report prints 0 "$wc_verified"

label='working-copy: missing --ignored with ignored baseline exits 2'
run "$T/wcrepo" --working-copy "$wc_ign_cand"
rejects_ignored() { rejects && [[ "$(cat "$T/err")" == *"--ignored"* ]]; }
report rejects_ignored

wcg checkout -q -- app.py
wc_noign_base=$(wc_surface baseline) || exit 1
wc_change app.py noign_edit
wc_noign_cand=$(wc_surface pin "$wc_noign_base" "$T/wc_spec.md" --base "$wc_noign_base") || exit 1
label='working-copy: passing --ignored with non-ignored baseline exits 2'
run "$T/wcrepo" --working-copy --ignored "$wc_noign_cand"
report rejects_ignored
wcg checkout -q -- app.py

# assume-unchanged and skip-worktree exit 2
wcg update-index --assume-unchanged kept.py
label='working-copy: assume-unchanged index entry exits 2 naming condition'
run "$T/wcrepo" --working-copy "$owned_c"
rejects_assume() { rejects && [[ "$(cat "$T/err")" == *assume-unchanged* ]]; }
report rejects_assume
wcg update-index --no-assume-unchanged kept.py

wcg update-index --skip-worktree kept.py
label='working-copy: skip-worktree index entry exits 2 naming condition'
run "$T/wcrepo" --working-copy "$owned_c"
rejects_skip() { rejects && [[ "$(cat "$T/err")" == *skip-worktree* ]]; }
report rejects_skip
wcg update-index --no-skip-worktree kept.py

wcg update-index --skip-worktree kept.py
wcg update-index --assume-unchanged kept.py
label='working-copy: entry with both skip-worktree and assume-unchanged exits 2'
run "$T/wcrepo" --working-copy "$owned_c"
report rejects_skip
wcg update-index --no-assume-unchanged --no-skip-worktree kept.py

# Unmerged index exits 2
git init -q "$T/conflict_repo" || exit 1
cg() { git -C "$T/conflict_repo" -c user.name=t -c user.email=t@example.invalid "$@"; }
printf 'base\n' >"$T/conflict_repo/c.txt"
cg add c.txt && cg commit -q -m base || exit 1
c_base=$(cg rev-parse HEAD)
c_trunk=$(cg symbolic-ref --short HEAD)
cg checkout -q -b side
printf 'side\n' >"$T/conflict_repo/c.txt"
cg add c.txt && cg commit -q -m side || exit 1
cg checkout -q "$c_trunk"
printf 'main\n' >"$T/conflict_repo/c.txt"
cg add c.txt && cg commit -q -m main || exit 1
cg merge -q side >/dev/null 2>&1 || true
c_cand=$(cg commit-tree "$(cg rev-parse HEAD^{tree})" -p "$c_base" -m cand) || exit 1
label='working-copy: unmerged index exits 2'
run "$T/conflict_repo" --working-copy "$c_cand"
rejects_unmerged() { rejects && [[ "$(cat "$T/err")" == *unmerged* ]]; }
report rejects_unmerged

# Flag misuse exits 2
label='working-copy: --ignored without --working-copy exits 2'
run "$T/wcrepo" --ignored "$owned_c"
report rejects

label='working-copy: --git-dir/--work-tree without --working-copy exits 2'
run "$T/wcrepo" --git-dir "$T/wcrepo/.git" --work-tree "$T/wcrepo" "$owned_c"
report rejects

label='working-copy: --git-dir alone exits 2'
run "$T/wcrepo" --working-copy --git-dir "$T/wcrepo/.git" "$owned_c"
report rejects

label='working-copy: --work-tree alone exits 2'
run "$T/wcrepo" --working-copy --work-tree "$T/wcrepo" "$owned_c"
report rejects

label='working-copy: --work abbreviation exits 2'
run "$T/wcrepo" --work "$owned_c"
report rejects

label='working-copy: outside a Git work tree exits 2'
run "$T/plain" --working-copy "$owned_c"
report rejects

# Shadow repo with two baselines and --ignored
mkdir -p "$T/shadow_folder" "$T/shadow_git"
printf 'one_0\n' >"$T/shadow_folder/one.txt"
printf 'two_0\n' >"$T/shadow_folder/two.txt"
printf 'keep_0\n' >"$T/shadow_folder/keep.txt"
printf 'gone_0\n' >"$T/shadow_folder/gone.txt"
printf 'ignored_0\n' >"$T/shadow_folder/app.log"
printf '*.log\n' >"$T/shadow_folder/.gitignore"
git --git-dir="$T/shadow_git/.git" --work-tree="$T/shadow_folder" init -q || exit 1

cat >"$T/shadow_spec1.md" <<'EOF'
# Role: write
## Allowed edit surfaces
one.txt
app.log
EOF
cat >"$T/shadow_spec2.md" <<'EOF'
# Role: write
## Allowed edit surfaces
two.txt
EOF

sb1=$(GIT_DIR="$T/shadow_git/.git" GIT_WORK_TREE="$T/shadow_folder" python3 -I "$SURFACE" baseline --ignored) || exit 1
printf 'one_1\n' >"$T/shadow_folder/one.txt"
printf 'ignored_1\n' >"$T/shadow_folder/app.log"
sc1=$(GIT_DIR="$T/shadow_git/.git" GIT_WORK_TREE="$T/shadow_folder" python3 -I "$SURFACE" pin "$sb1" "$T/shadow_spec1.md" --ignored) || exit 1

sb2=$(GIT_DIR="$T/shadow_git/.git" GIT_WORK_TREE="$T/shadow_folder" python3 -I "$SURFACE" baseline --ignored) || exit 1
printf 'two_1\n' >"$T/shadow_folder/two.txt"
sc2=$(GIT_DIR="$T/shadow_git/.git" GIT_WORK_TREE="$T/shadow_folder" python3 -I "$SURFACE" pin "$sb2" "$T/shadow_spec2.md" --ignored) || exit 1

label='working-copy: shadow repo with two baselines and --ignored exits 0 when covered'
run "$T/plain" --working-copy --ignored --git-dir "$T/shadow_git/.git" --work-tree "$T/shadow_folder" "$sc1" "$sc2"
report prints 0 "$wc_verified"

label='working-copy: --git-dir/--work-tree drops inherited GIT_* index/object/common vars'
(
  cd "$T/plain" &&
    GIT_INDEX_FILE="$T/missing.index" \
    GIT_COMMON_DIR="$T/missing.common" \
    GIT_OBJECT_DIRECTORY="$T/missing.obj" \
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$T/missing.alt" \
    python3 -I -X utf8 "$CLI" --working-copy --ignored --git-dir "$T/shadow_git/.git" --work-tree "$T/shadow_folder" "$sc1" "$sc2"
) >"$T/out" 2>"$T/err"
code=$?
tr -d '\r' <"$T/out" >"$T/stdout"
report prints 0 "$wc_verified"

label='working-copy: without --git-dir/--work-tree inherited GIT_DIR and GIT_WORK_TREE are honored'
(
  cd "$T/plain" &&
    GIT_DIR="$T/shadow_git/.git" \
    GIT_WORK_TREE="$T/shadow_folder" \
    python3 -I -X utf8 "$CLI" --working-copy --ignored "$sc1" "$sc2"
) >"$T/out" 2>"$T/err"
code=$?
tr -d '\r' <"$T/out" >"$T/stdout"
report prints 0 "$wc_verified"

printf 'extra\n' >"$T/shadow_folder/extra.txt"
printf 'keep_1\n' >"$T/shadow_folder/keep.txt"
rm "$T/shadow_folder/gone.txt"
label='working-copy: shadow repo lists only changes no candidate covers'
run "$T/plain" --working-copy --ignored --git-dir "$T/shadow_git/.git" --work-tree "$T/shadow_folder" "$sc1" "$sc2"
report prints 1 "untracked paths:
  extra.txt
changed paths no candidate covers:
  gone.txt
  keep.txt"

# Non-UTF-8 and newline file names in working-copy mode
git init -q "$T/wcraw" || exit 1
wcr() { git -C "$T/wcraw" -c user.name=t -c user.email=t@example.invalid "$@"; }
raw_b1=$(printf 'one\n' | wcr hash-object -w --stdin) || exit 1
raw_b2=$(printf 'two\n' | wcr hash-object -w --stdin) || exit 1
wcr_base=$(wcr commit-tree "$(wcr mktree </dev/null)" -m 'base') || exit 1
wcr_t1=$({ printf '100644 blob %s\t\200\0' "$raw_b1"; printf '100644 blob %s\t\201\0' "$raw_b1"; } | wcr mktree -z) || exit 1
wcr_head=$(wcr commit-tree "$wcr_t1" -p "$wcr_base" -m 'head') || exit 1
wcr update-ref HEAD "$wcr_head" || exit 1
wcr_cand_t=$({ printf '100644 blob %s\t\200\0' "$raw_b2"; printf '100644 blob %s\t\201\0' "$raw_b2"; } | wcr mktree -z) || exit 1
wcr_cand=$(wcr commit-tree "$wcr_cand_t" -p "$wcr_head" -m 'cand') || exit 1
# Stage different bytes for \x80 and \x81 plus a newline-prefixed path in the index.
{
  printf '100644 %s\t\200\0' "$raw_b1"
  printf '100644 %s\t\201\0' "$raw_b2"
  printf '100644 %s\t\nx\0' "$raw_b1"
} | wcr update-index -z --index-info || exit 1
# Wait: make \200 staged differently from both HEAD (b1) and cand (b2): use b3!
raw_b3=$(printf 'three\n' | wcr hash-object -w --stdin) || exit 1
{
  printf '100644 %s\t\200\0' "$raw_b3"
  printf '100644 %s\t\201\0' "$raw_b3"
  printf '100644 %s\t\nx\0' "$raw_b1"
} | wcr update-index -z --index-info || exit 1
label='working-copy: non-UTF-8 and newline names stay distinct in raw bytes'
run "$T/wcraw" --working-copy "$wcr_cand"
report prints 1 "staged differs from candidate:
  "$'\xef\xbf\xbd'"
  "$'\xef\xbf\xbd'"
working file differs from candidate:
  "$'\xef\xbf\xbd'"
  "$'\xef\xbf\xbd'"
changed paths no candidate covers:
  "$'\nx'

if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* && "$(uname -s)" != CYGWIN* ]]; then
  printf 'disk\n' >"$T/wcraw/"$'\ny'
  label='working-copy: untracked newline name on disk is listed'
  run "$T/wcraw" --working-copy "$wcr_cand"
  report prints 1 "staged differs from candidate:
  "$'\xef\xbf\xbd'"
  "$'\xef\xbf\xbd'"
working file differs from candidate:
  "$'\xef\xbf\xbd'"
  "$'\xef\xbf\xbd'"
untracked paths:
  "$'\ny'"
changed paths no candidate covers:
  "$'\nx'
fi

# Read-only .git check with core.fsmonitor=true, core.splitIndex=true, and post-index-change hook
git init -q "$T/rorepo" || exit 1
rog() { git -C "$T/rorepo" -c user.name=t -c user.email=t@example.invalid "$@"; }
printf 'base\n' >"$T/rorepo/a.py"
rog add a.py && rog commit -q -m base || exit 1
rog config core.splitIndex true || exit 1
printf 'v1\n' >"$T/rorepo/a.py"
rog -c core.fsmonitor=false add a.py || exit 1
ro_cand=$(rog commit-tree "$(rog write-tree)" -p HEAD -m cand) || exit 1
rog config core.fsmonitor true || exit 1
cat >"$T/rorepo/.git/hooks/post-index-change" <<EOF
#!/bin/sh
echo fired >"$T/ro-hook-fired"
EOF
chmod +x "$T/rorepo/.git/hooks/post-index-change"
printf 'v2\n' >"$T/rorepo/a.py"
printf 'new\n' >"$T/rorepo/u.py"

hash_git_dir() {
  python3 -I - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    for name in sorted(filenames):
        p = os.path.join(dirpath, name)
        rel = os.path.relpath(p, root).replace("\\", "/")
        with open(p, "rb") as f:
            h = hashlib.sha256(f.read()).hexdigest()
        print(f"{rel}\t{h}")
PY
}

hash_git_dir "$T/rorepo/.git" >"$T/git_before" || exit 1
label='working-copy: read-only .git under fsmonitor, splitIndex, and post-index-change hook'
run "$T/rorepo" --working-copy "$ro_cand"
hash_git_dir "$T/rorepo/.git" >"$T/git_after" || exit 1
ro_ok() {
  [[ "$code" == 1 && ! -s "$T/err" && ! -e "$T/ro-hook-fired" ]] &&
    cmp -s "$T/git_before" "$T/git_after" &&
    grep -q 'sharedindex\.' "$T/git_before"
}
report ro_ok

if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* && "$(uname -s)" != CYGWIN* ]]; then
  git init -q "$T/nl_repo" || exit 1
  nlg() { git -C "$T/nl_repo" -c user.name=t -c user.email=t@example.invalid "$@"; }
  printf 'base\n' >"$T/nl_repo/a.py"
  nlg add a.py && nlg commit -q -m base || exit 1
  printf 'v1\n' >"$T/nl_repo/a.py"
  nl_cand=$(GIT_INDEX_FILE="$T/nl_index" nlg read-tree HEAD && GIT_INDEX_FILE="$T/nl_index" nlg add a.py && nlg commit-tree "$(GIT_INDEX_FILE="$T/nl_index" nlg write-tree)" -p HEAD -m cand) || exit 1
  nlg add a.py && nlg commit -q -m unit || exit 1
  nl_dirty_dir=$T/$'nl_repo\n'
  git clone -q "$T/nl_repo" "$nl_dirty_dir" || exit 1
  printf 'dirty\n' >"$nl_dirty_dir/a.py"
  label='working-copy: worktree directory ending in newline does not resolve to clean sibling'
  run "$nl_dirty_dir" --working-copy "$nl_cand"
  report prints 1 "working file differs from candidate:
  a.py"
fi

[[ "$fail" == 0 ]]
