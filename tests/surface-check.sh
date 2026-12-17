#!/usr/bin/env bash
# Exercise only the public CLI and Claude Code hook payload.
set -u
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CLI="$ROOT/skills/odd-flow/scripts/surface.py"
HOOK="$ROOT/scripts/pre-tool-use.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
fail=0
windows=; [[ "$(python3 -I -c 'import sys; print(sys.platform)')" == win32 ]] && windows=1
native_t=$T
if [[ -n "$windows" ]]; then
  native_t=$(cygpath -w "$T") || exit 1
  native_t=${native_t//\\//}
fi

expect() {
  if "$@"; then
    echo "PASS $label"
  else
    echo "FAIL $label (exit $code)"
    cat "$T/out" "$T/err"
    fail=$((fail + 1))
  fi
}

invoke() {
  env -u CLAUDE_PLUGIN_ROOT python3 -I -c '
import json, sys
tool, field, value = sys.argv[1:]
print(json.dumps({"tool_name": tool, "tool_input": {field: value}}))
' "$1" "$2" "$3" |
    env -u CLAUDE_PLUGIN_ROOT python3 -I "$HOOK" >"$T/out" 2>"$T/err"
  code=$?
}

silent() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
deny() {
  if [[ -n "$windows" ]]; then
    # Expected diagnostic fragments such as /etc are not paths to convert.
    local -x MSYS_NO_PATHCONV=1
  fi
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        decision = json.load(f)["hookSpecificOutput"]
    assert decision["hookEventName"] == "PreToolUse"
    assert decision["permissionDecision"] == "deny"
    assert all(text in decision["permissionDecisionReason"] for text in sys.argv[2:])
except (ValueError, KeyError, AssertionError):
    sys.exit(1)
' "$native_t/out" "$@"
}

writer='# Role: write'
heading='## Allowed edit surfaces'
good="$writer"$'\n\n'"$heading"$'\n- `src/main.py`\n* docs/**/*.md\n\n## Task\nignored'
invalid="$writer"$'\n\n'"$heading"$'\n../escape'
printf '%s\n' "$good" >"$T/valid spec.md"
printf '%s\n' "$invalid" >"$T/invalid.md"
printf '# Role: explore\n' >"$T/explore.md"

label='S4 Agent uses the first non-empty line'
invoke Agent prompt $'\n\n'"$writer"
expect deny "$heading" missing
label='S4 Task validates writer prompts too'
invoke Task prompt "$writer"
expect deny "$heading" missing
label='S4 parallel multi-command task-create with invalid spec denies'
invoke Bash command "( orca orchestration task-create --environment local --spec-file '$native_t/valid spec.md' --task-title 'T1 write: first' --json >'$T/first.out' 2>&1 ) &
{ orca orchestration task-create --environment local --spec-file='$native_t/invalid.md' --task-title 'T2 write: second' --json >'$T/second.out' 2>'$T/second.err'; } &
wait"
expect deny 'invalid.md' '../escape'
label='S4 parallel multi-command task-create with valid specs allows'
invoke Bash command "( orca orchestration task-create --environment local --spec-file '$native_t/valid spec.md' --task-title 'T1 write: first' --json >'$T/first.out' 2>&1 ) &
{ orca orchestration task-create --environment local --spec-file='$native_t/valid spec.md' --task-title 'T2 write: second' --json >'$T/second.out' 2>'$T/second.err'; } &
wait"
expect silent
label='S4 documented worker-start with a valid spec file'
invoke Bash command "orca orchestration worker-start --environment local --spec-file '$native_t/valid spec.md' --task-title 'T1 write: first' --worktree current --agent claude"
expect silent
label='S4 documented worker-start with a bad spec file denies'
invoke Bash command "orca orchestration worker-start --environment local --spec-file '$native_t/invalid.md' --task-title 'T1 write: first' --worktree current --agent claude"
expect deny 'invalid.md' '../escape'
label='S4 documented worker-start by task ID does not recheck'
invoke Bash command 'orca orchestration worker-start --environment local --task t1 --terminal term_test --json'
expect silent
for flag in '--spec ' '--spec='; do
  label="S4 worker-start skips inline form ${flag% }"
  invoke Bash command "orca orchestration worker-start ${flag}'$invalid' --worktree current --agent claude"
  expect silent
done

label='S5 exact heading required'
invoke Agent prompt "$writer"$'\n## allowed edit surfaces\nsrc/main.py'
expect deny "$heading" missing
label='S5 section ends at the next Markdown heading'
invoke Agent prompt "$writer"$'\n'"$heading"$'\n\n### Next\nsrc/main.py'
expect deny "$heading" empty
for entry in . ./ / /tmp/file '~/file' 'src/../file' '*' '**/*' '*.py' '<repo-relative path>'; do
  label="S5 rejects $entry"
  invoke Agent prompt "$writer"$'\n'"$heading"$'\n- `'"$entry"'`'
  case "$entry" in
    .|./|/) rule='repository root' ;;
    /tmp/file) rule='absolute path' ;;
    '~/'*) rule='home-relative' ;;
    *../*) rule='parent segment' ;;
    '<'*) rule='placeholder' ;;
    *) rule='first path segment' ;;
  esac
  expect deny "$entry" "$rule"
done

for path in '$SPEC' '`read_path`' '*.md'; do
  label="S6 allows unresolved spec path $path"
  invoke Bash command "orca orchestration task-create --spec-file '$path'"
  expect silent
done
label='S6 allows a missing spec file'
invoke Bash command "orca orchestration task-create --spec-file '$native_t/missing.md'"
expect silent
label='S6 allows an unreadable spec file'
mkdir "$T/directory"
invoke Bash command "orca orchestration task-create --spec-file '$native_t/directory'"
expect silent
label='S6 allows unparseable launch arguments'
invoke Bash command "orca orchestration worker-start --spec-file 'unclosed"
expect silent

label='S7 preserves a plain Bash command'
invoke Bash command 'ls -la'
expect silent
label='S7 preserves an Agent prompt without the heading'
invoke Agent prompt $'Explore the repo.\n# Role: write'
expect silent
label='S7 preserves a non-writer spec'
invoke Bash command "orca orchestration task-create --spec-file '$native_t/explore.md'"
expect silent

label='S8 CLI prints only the normalized entries'
python3 -I "$CLI" check "$native_t/valid spec.md" >"$T/out" 2>"$T/err"
code=$?
entries() {
  [[ "$code" == 0 && ! -s "$T/err" ]] || return 1
  if [[ -n "$windows" ]]; then
    sed 's/\r$//' "$T/out" | cmp -s - <(printf 'src/main.py\ndocs/**/*.md\n')
  else
    printf 'src/main.py\ndocs/**/*.md\n' | cmp -s - "$T/out"
  fi
}
expect entries
label='S8 CLI prints a reason on stderr and exits 2'
python3 -I "$CLI" check "$native_t/invalid.md" >"$T/out" 2>"$T/err"
code=$?
cli_error() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -F '../escape' "$T/err" | grep -Fq 'parent segment'
}
expect cli_error
label='S8 CLI usage error keeps argparse usage line and exits 2'
python3 -I "$CLI" check >"$T/out" 2>"$T/err"
code=$?
cli_usage_error() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'usage: surface.py check' "$T/err"
}
expect cli_usage_error

launch_forms() {
  local command
  for command in \
    "\"\${ORCA_CLI_COMMAND:-orca}\" orchestration task-create --spec-file '$native_t/invalid.md'" \
    "\"\$ORCA\" orchestration worker-start --spec-file '$native_t/invalid.md' --agent claude" \
    "id=\`orca orchestration task-create --spec-file '$native_t/invalid.md' --json\`" \
    "bash -c 'orca orchestration task-create --spec-file invalid.md'"; do
    invoke Bash command "$command"
    silent || return 1
  done
}
label='B1 wrappers, variable executables and opaque launches allow'
expect launch_forms

label='B2 every surface heading is checked'
invoke Agent prompt "$writer"$'\n\n'"$heading"$'\nsrc/a.py\n\n## Task\nx\n\n'"$heading"$'\n/etc'
expect deny /etc

label='B3 malformed surface entries are rejected after stripping'
malformed_entries() {
  local entry
  for entry in '- `/etc` (config)' '$HOME/src' '{src,/etc}' 'src/a, /etc' '+ /etc' '> /etc' '1. /etc'; do
    invoke Agent prompt "$writer"$'\n\n'"$heading"$'\n'"$entry"
    deny "${entry#- }" || return 1
  done
}
expect malformed_entries

label='A1 a UTF-8 BOM and role capitalization do not skip validation'
invoke Agent prompt $'\xef\xbb\xbf# Role: WRITE\n## Allowed edit surfaces\n/etc'
expect deny /etc

label='A2 a fenced heading does not declare a surface'
invoke Agent prompt "$writer"$'\n```markdown\n'"$heading"$'\nsrc/a.py\n```'
expect deny "$heading" missing

label='A4 both help flags bypass launch validation'
launch_help() {
  invoke Bash command 'orca orchestration task-create --help'
  silent || return 1
  invoke Bash command 'orca orchestration worker-start -h'
  silent
}
expect launch_help

label='A6 a detected writer launch allows on an internal parser error'
printf '%s\n' '{"tool_name":"Agent","tool_input":{"prompt":"# Role: write"}}' |
  CLAUDE_PLUGIN_ROOT="$T/missing-plugin" python3 -I "$HOOK" >"$T/out" 2>"$T/err"
code=$?
expect silent

label='A7 docs describe the prompt-only fallback, manual check and rejected entries'
surface_docs() {
  local docs="$ROOT/skills/odd-flow/references/delegation.md" rule
  grep -Fqi 'prompt-only' "$ROOT/NOTES.md" &&
    grep -Fqi 'prompt-only' "$docs" &&
    grep -Fq 'surface.py check' "$docs" || return 1
  for rule in 'repo root' 'absolute path' '`~`' '`..`' 'wildcard' 'placeholder' 'backtick' 'dollar' 'brace' 'comma' 'list marker' 'quote marker'; do
    grep -Fq "$rule" "$docs" || return 1
  done
}
expect surface_docs

opaque_launches() {
  local prefix="orca orchestration task-create --spec-file '$native_t/valid spec.md'; "
  invoke Bash command "$prefix"'bash -c '"'"'orca orchestration task-create --spec-file invalid.md'"'"
  silent || return 1
  invoke Bash command "$prefix""T=\"\`orca orchestration task-create --spec-file '$native_t/invalid.md'\`\""
  silent
}
label='S4 multi-command and backtick launches allow'
expect opaque_launches

quoted_launches() {
  local prefix="orca orchestration task-create --spec-file '$native_t/valid spec.md'; "
  invoke Bash command "T=\"\$(orca orchestration task-create --spec-file \"$native_t/valid spec.md\" --json)\""
  silent || return 1
  invoke Bash command "$prefix""T=\"\$(orca orchestration task-create --spec-file '$native_t/invalid.md' --json)\""
  silent
}
label='S4 quoted $() launches allow'
expect quoted_launches

label='S6 an opaque nested launch allows'
invoke Bash command "bash -c 'orca orchestration task-create --spec-file invalid.md'"
expect silent

parent_task_create() {
  local prefix='T=$($ORCA orchestration task-create --environment local --spec-file '
  local suffix=' --task-title "T1 write: x" --json | python3 -I -c '"'"'import json,sys;print(json.load(sys.stdin)["result"]["taskId"])'"'"')'
  local invalid_path="$native_t/invalid.md"
  [[ -z "$windows" ]] || printf -v invalid_path '%q' "$invalid_path"
  invoke Bash command "$prefix'$native_t/valid spec.md'$suffix"
  silent || return 1
  invoke Bash command "$prefix$invalid_path$suffix"
  silent
}
label='S4 $ORCA pipeline substitution allows'
expect parent_task_create

label='S4 parent worker-start by task ID still needs no spec'
invoke Bash command '$ORCA orchestration worker-start --environment local --task task_x --terminal term_x --json'
expect silent

label='F1 a missing heading behind an unclosed fence names the opening line'
printf '%s\n' "$writer" '' '```ts' 'const a = 1;' '    ```' '' "$heading" 'src/main.py' >"$T/unclosed fence.md"
python3 -I "$CLI" check "$native_t/unclosed fence.md" >"$T/out" 2>"$T/err"
code=$?
unclosed_fence() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -F "missing $heading; add one repo-relative path or narrow glob per line" "$T/err" |
      grep -F 'fence opened on line 3 is still open' |
      grep -Fq 'at most three spaces'
}
expect unclosed_fence

label='F2 a fence closed with three spaces of indent keeps the following surface'
printf '%s\n' "$writer" '' '```ts' 'const a = 1;' '   ```' '' "$heading" 'src/main.py' >"$T/closed fence.md"
python3 -I "$CLI" check "$native_t/closed fence.md" >"$T/out" 2>"$T/err"
code=$?
closed_fence() { [[ "$code" == 0 && ! -s "$T/err" && "$(tr -d '\r' <"$T/out")" == src/main.py ]]; }
expect closed_fence

# --- baseline / changed / pin subcommands ---
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL

run_git_id() {
  git -C "$1" -c user.name=Test -c user.email=test@example.com "${@:2}"
}

snapshot_git_state() {
  local repo="$1" out="$2" idx
  idx=$(git -C "$repo" rev-parse --git-path index)
  [[ "$idx" == /* ]] || idx="$repo/$idx"
  {
    printf 'HEAD='; git -C "$repo" rev-parse --verify HEAD 2>/dev/null || printf 'UNBORN'
    printf '\nREFS:\n'
    git -C "$repo" show-ref || true
    printf 'STATUS:\n'
    git -C "$repo" status --porcelain=v1 --untracked-files=all
    printf 'INDEX:'
    if [[ -f "$idx" ]]; then
      python3 -I -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$idx"
    else
      printf 'ABSENT\n'
    fi
  } >"$out"
}

R1="$T/repo1"
mkdir -p "$R1/src" "$R1/docs/sub" "$R1/notes"
git -C "$R1" init -q
printf 'tracked\n' >"$R1/src/keep.py"
printf 'dirty\n' >"$R1/src/pre_dirty.py"
printf 'old\n' >"$R1/src/rename_me.py"
printf 'gone\n' >"$R1/src/delete_me.py"
printf 'doc\n' >"$R1/docs/sub/guide.md"
run_git_id "$R1" add -A
run_git_id "$R1" commit -m initial -q
BASE_HEAD=$(git -C "$R1" rev-parse HEAD)

# Pre-existing dirty tracked file and pre-existing untracked file before baseline.
printf 'pre-dirty-edit\n' >>"$R1/src/pre_dirty.py"
printf 'pre-untracked\n' >"$R1/pre_untracked.txt"

cat >"$T/spec1.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/new.py`
- `src/staged.py`
- `src/pre_dirty.py`
- `src/delete_me.py`
- `src/rename_me.py`
- `src/renamed.py`
- `docs/**/*.md`
EOF

cat >"$T/spec2.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `notes\.\extra`
EOF

snapshot_git_state "$R1" "$T/state_before"

# Baseline with no Git identity configured anywhere, invoked from a subdirectory.
BASELINE=$(cd "$R1/src" && python3 -I "$CLI" baseline 2>"$T/err")
code=$?
label='baseline succeeds without configured identity from a subdir'
baseline_ok() {
  [[ "$code" == 0 && ! -s "$T/err" && -n "$BASELINE" ]] &&
    [[ "$(git -C "$R1" rev-parse "$BASELINE^1")" == "$BASE_HEAD" ]] &&
    git -C "$R1" rev-parse --verify --quiet "$BASELINE^2" >/dev/null
}
expect baseline_ok

# Untracked new file outside the surface -> exit 1, named on stderr and stdout.
printf 'outside\n' >"$R1/leak.txt"
(cd "$R1/docs" && python3 -I "$CLI" changed "$BASELINE" "$native_t/spec1.md") >"$T/out" 2>"$T/err"
code=$?
label='changed exits 1 and names untracked out-of-surface file'
out_of_surface_ok() {
  [[ "$code" == 1 ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "leak.txt" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'leak.txt' "$T/err"
}
expect out_of_surface_ok
rm -f "$R1/leak.txt"

# Writer edits: untracked inside surface, staged-only, pre-existing dirty edited again,
# deletion, rename, ** glob (0 and multi segments), and spec2 directory/backslash/. normalization.
# Pre-existing pre_untracked.txt is left untouched.
printf 'new\n' >"$R1/src/new.py"
printf 'staged\n' >"$R1/src/staged.py"
git -C "$R1" add "$R1/src/staged.py"
printf 'writer-also-edited\n' >>"$R1/src/pre_dirty.py"
rm -f "$R1/src/delete_me.py"
mv "$R1/src/rename_me.py" "$R1/src/renamed.py"
printf 'rootdoc\n' >"$R1/docs/root.md"
printf 'deepdoc\n' >"$R1/docs/sub/extra.md"
mkdir -p "$R1/notes/extra/sub"
printf 'note\n' >"$R1/notes/extra/sub/a.txt"

(cd "$R1" && python3 -I "$CLI" changed "$BASELINE" "$native_t/spec1.md" "$native_t/spec2.md") >"$T/out" 2>"$T/err"
code=$?
label='changed lists all writer edits across two specs and omits untouched pre-existing dirty/untracked'
changed_union_ok() {
  local expected
  expected=$'docs/root.md\ndocs/sub/extra.md\nnotes/extra/sub/a.txt\nsrc/delete_me.py\nsrc/new.py\nsrc/pre_dirty.py\nsrc/rename_me.py\nsrc/renamed.py\nsrc/staged.py'
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "$expected" ]]
}
expect changed_union_ok

# Directory entry must not match a sibling prefix (notes/extra must not match notes/extra2/x).
printf 'sibling\n' >"$R1/notes/extra2.txt"
(cd "$R1" && python3 -I "$CLI" changed "$BASELINE" "$native_t/spec2.md") >"$T/out" 2>"$T/err"
code=$?
label='changed rejects sibling prefix outside directory entry'
sibling_reject() { [[ "$code" == 1 ]] && grep -Fq 'notes/extra2.txt' "$T/err"; }
expect sibling_reject
rm -f "$R1/notes/extra2.txt"

# Pin candidate commit without identity configured; warns on pre_dirty.py, excludes pre_untracked.txt.
CAND=$(cd "$R1/src" && python3 -I "$CLI" pin "$BASELINE" "$native_t/spec1.md" "$native_t/spec2.md" -m "cand msg" 2>"$T/err")
code=$?
label='pin creates single-parent candidate with only writer paths and warns on pre-existing dirty edit'
pin_ok() {
  local expected
  expected=$'docs/root.md\ndocs/sub/extra.md\nnotes/extra/sub/a.txt\nsrc/delete_me.py\nsrc/new.py\nsrc/pre_dirty.py\nsrc/rename_me.py\nsrc/renamed.py\nsrc/staged.py'
  [[ "$code" == 0 && -n "$CAND" ]] &&
    grep -Fq 'src/pre_dirty.py' "$T/err" &&
    [[ "$(git -C "$R1" rev-list --parents -n1 "$CAND")" == "$CAND $BASE_HEAD" ]] &&
    [[ "$(git -C "$R1" diff --name-only --no-renames "$BASE_HEAD" "$CAND" | LC_ALL=C sort)" == "$expected" ]] &&
    [[ "$(git -C "$R1" log -1 --format=%s "$CAND")" == "cand msg" ]] &&
    ! git -C "$R1" ls-tree -r --name-only "$CAND" | grep -Fqx 'pre_untracked.txt'
}
expect pin_ok

# --base overrides the candidate parent.
run_git_id "$R1" commit --allow-empty -m "parent advance" -q
NEW_BASE=$(git -C "$R1" rev-parse HEAD)
# Reset state snapshot check baseline after our explicit commit? No, check before/after pin specifically!
snapshot_git_state "$R1" "$T/state_before_pin2"
CAND2=$(cd "$R1" && python3 -I "$CLI" pin "$BASELINE" "$native_t/spec1.md" "$native_t/spec2.md" --base "$NEW_BASE" 2>"$T/err")
code=$?
snapshot_git_state "$R1" "$T/state_after_pin2"
label='pin --base uses explicit base commit and leaves real index, HEAD, refs, status untouched'
pin_base_ok() {
  [[ "$code" == 0 && -n "$CAND2" ]] &&
    [[ "$(git -C "$R1" rev-list --parents -n1 "$CAND2")" == "$CAND2 $NEW_BASE" ]] &&
    cmp -s "$T/state_before_pin2" "$T/state_after_pin2"
}
expect pin_base_ok

# Also verify baseline + changed + pin together never changed real index, HEAD, refs, status in a clean repo.
R2="$T/repo2"
mkdir -p "$R2"
git -C "$R2" init -q
printf 'a\n' >"$R2/a.txt"
run_git_id "$R2" add -A
run_git_id "$R2" commit -m init -q
printf 'staged-only\n' >"$R2/s.txt"
git -C "$R2" add "$R2/s.txt"
snapshot_git_state "$R2" "$T/r2_before_base"
B2=$(cd "$R2" && python3 -I "$CLI" baseline 2>"$T/err")
code_b=$?
snapshot_git_state "$R2" "$T/r2_after_base"
printf 'w\n' >"$R2/a.txt"
cat >"$T/r2_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `a.txt`
EOF
snapshot_git_state "$R2" "$T/r2_before_pin"
(cd "$R2" && python3 -I "$CLI" changed "$B2" "$native_t/r2_spec.md") >"$T/out" 2>"$T/err"
code_c=$?
P2=$(cd "$R2" && python3 -I "$CLI" pin "$B2" "$native_t/r2_spec.md" 2>"$T/err")
code_p=$?
snapshot_git_state "$R2" "$T/r2_after_pin"
label='baseline, changed, and pin leave real index, HEAD, refs, and status byte-identical'
preserve_ok() {
  [[ "$code_b" == 0 && "$code_c" == 0 && "$code_p" == 0 && -n "$P2" ]] &&
    cmp -s "$T/r2_before_base" "$T/r2_after_base" &&
    cmp -s "$T/r2_before_pin" "$T/r2_after_pin" &&
    [[ "$(git -C "$R2" diff --name-only --no-renames "$B2^" "$P2")" == "a.txt" ]]
}
expect preserve_ok

# Shadow Git dir via GIT_DIR/GIT_WORK_TREE with --ignored (new ignored file + deletion in ignored dir).
G_DIR="$T/shadow"
F_DIR="$T/folder"
mkdir -p "$G_DIR" "$F_DIR/ignored_dir"
printf 'ignored_dir/\n*.log\n' >"$F_DIR/.gitignore"
printf 'old\n' >"$F_DIR/ignored_dir/old.txt"
printf 'keep\n' >"$F_DIR/ignored_dir/keep.txt"
git --git-dir="$G_DIR/.git" --work-tree="$F_DIR" init -q

SB=$(GIT_DIR="$G_DIR/.git" GIT_WORK_TREE="$F_DIR" python3 -I "$CLI" baseline --ignored 2>"$T/err")
code=$?
label='shadow baseline --ignored creates parentless commit when HEAD is unborn'
shadow_base_ok() {
  [[ "$code" == 0 && ! -s "$T/err" && -n "$SB" ]] &&
    [[ "$(git --git-dir="$G_DIR/.git" rev-list --parents -n1 "$SB")" == "$SB" ]]
}
expect shadow_base_ok

rm -f "$F_DIR/ignored_dir/old.txt"
printf 'newlog\n' >"$F_DIR/app.log"
cat >"$T/shadow_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `ignored_dir/old.txt`
- `app.log`
EOF
GIT_DIR="$G_DIR/.git" GIT_WORK_TREE="$F_DIR" python3 -I "$CLI" changed "$SB" "$native_t/shadow_spec.md" --ignored >"$T/out" 2>"$T/err"
code=$?
label='shadow changed --ignored detects new ignored file and deletion inside ignored dir'
shadow_changed_ok() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == $'app.log\nignored_dir/old.txt' ]]
}
expect shadow_changed_ok

SP=$(GIT_DIR="$G_DIR/.git" GIT_WORK_TREE="$F_DIR" python3 -I "$CLI" pin "$SB" "$native_t/shadow_spec.md" --ignored 2>"$T/err")
code=$?
label='shadow pin --ignored uses baseline as parent and pins ignored add and deletion'
shadow_pin_ok() {
  local diff_out
  [[ "$code" == 0 && ! -s "$T/err" && -n "$SP" ]] &&
    [[ "$(git --git-dir="$G_DIR/.git" rev-list --parents -n1 "$SP")" == "$SP $SB" ]] &&
    [[ "$(git --git-dir="$G_DIR/.git" diff --name-only --no-renames "$SB" "$SP")" == $'app.log\nignored_dir/old.txt' ]] &&
    diff_out=$(git --git-dir="$G_DIR/.git" diff "$SB" "$SP") &&
    grep -Fq '+newlog' <<<"$diff_out" &&
    grep -Fq -- '-old' <<<"$diff_out"
}
expect shadow_pin_ok

# Bad baseline revision exits 2 with odd-flow: on stderr.
(cd "$R2" && python3 -I "$CLI" changed "not-a-commit" "$native_t/r2_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed with bad baseline exits 2 with odd-flow error'
bad_changed() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect bad_changed

(cd "$R2" && python3 -I "$CLI" pin "not-a-commit" "$native_t/r2_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='pin with bad baseline exits 2 with odd-flow error'
bad_pin() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect bad_pin

# Staged out-of-surface edit with worktree restored from HEAD must be caught by changed and pin.
R3="$T/repo3"
mkdir -p "$R3"
git -C "$R3" init -q
printf 'a0\n' >"$R3/allowed.py"
printf 'l0\n' >"$R3/locked.py"
run_git_id "$R3" add -A
run_git_id "$R3" commit -m init -q
cat >"$T/r3_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `allowed.py`
EOF
B3=$(cd "$R3" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'staged-out\n' >"$R3/locked.py"
git -C "$R3" add "$R3/locked.py"
printf 'l0\n' >"$R3/locked.py"
(cd "$R3" && python3 -I "$CLI" changed "$B3" "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed catches staged out-of-surface edit after worktree restore'
staged_restored_changed() {
  [[ "$code" == 1 ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "locked.py" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'locked.py' "$T/err"
}
expect staged_restored_changed

(cd "$R3" && python3 -I "$CLI" pin "$B3" "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='pin refuses staged out-of-surface edit with no commit'
staged_restored_pin() {
  [[ "$code" == 1 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'locked.py' "$T/err"
}
expect staged_restored_pin

# pin refuses an out-of-surface edit made after a passing changed check.
git -C "$R3" reset -q HEAD -- "$R3/locked.py"
printf 'a1\n' >"$R3/allowed.py"
(cd "$R3" && python3 -I "$CLI" changed "$B3" "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code_pass=$?
printf 'late\n' >"$R3/locked.py"
(cd "$R3" && python3 -I "$CLI" pin "$B3" "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='pin refuses out-of-surface edit added after passing changed'
pin_recheck_refuse() {
  [[ "$code_pass" == 0 && "$code" == 1 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'locked.py' "$T/err"
}
expect pin_recheck_refuse
rm -f "$R3/locked.py"
git -C "$R3" checkout -- "$R3/locked.py" "$R3/allowed.py"

# A baseline commit with a first parent but no second parent (such as HEAD after a second commit) exits 2.
run_git_id "$R3" commit --allow-empty -m second -q
(cd "$R3" && python3 -I "$CLI" changed HEAD "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed rejects HEAD without a second parent'
missing_p2_changed() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect missing_p2_changed

(cd "$R3" && python3 -I "$CLI" pin HEAD "$native_t/r3_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='pin rejects HEAD without a second parent'
missing_p2_pin() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect missing_p2_pin

# Unmerged index entries exit 2 with odd-flow: message.
BLOB=$(git -C "$R3" rev-parse HEAD:allowed.py)
printf '100644 %s 1\tallowed.py\n100644 %s 2\tallowed.py\n' "$BLOB" "$BLOB" | git -C "$R3" update-index --index-info
(cd "$R3" && python3 -I "$CLI" baseline) >"$T/out" 2>"$T/err"
code=$?
label='baseline fails closed on unmerged index entries'
unmerged_fail() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err" && grep -Fqi 'unmerged' "$T/err"; }
expect unmerged_fail

# Repo with no commits at baseline whose first commit lands during the writer run.
R4="$T/repo4"
mkdir -p "$R4/odd/tasks"
git -C "$R4" init -q
cat >"$T/r4_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `w.py`
- `odd/tasks/x.md`
EOF
B4=$(cd "$R4" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'writer\n' >"$R4/w.py"
printf 'task\n' >"$R4/odd/tasks/x.md"
run_git_id "$R4" add "$R4/odd/tasks/x.md"
run_git_id "$R4" commit -m "first commit" -q
FIRST_HEAD=$(git -C "$R4" rev-parse HEAD)
(cd "$R4" && python3 -I "$CLI" changed "$B4" "$native_t/r4_spec.md") >"$T/out" 2>"$T/err"
code_c=$?
P4=$(cd "$R4" && python3 -I "$CLI" pin "$B4" "$native_t/r4_spec.md" --base HEAD 2>"$T/err_pin")
code_p=$?
label='unborn-baseline changed and pin --base HEAD succeed after first commit lands'
unborn_then_head() {
  [[ "$code_c" == 0 && "$code_p" == 0 && ! -s "$T/err" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == $'odd/tasks/x.md\nw.py' ]] &&
    [[ "$(git -C "$R4" rev-list --parents -n1 "$P4")" == "$P4 $FIRST_HEAD" ]] &&
    [[ "$(git -C "$R4" diff --name-only --no-renames "$FIRST_HEAD" "$P4")" == "w.py" ]]
}
expect unborn_then_head

# Unrelated untracked blobs never enter real .git/objects during baseline, changed, or pin.
R5="$T/repo5"
mkdir -p "$R5/src"
git -C "$R5" init -q
printf 'v1\n' >"$R5/src/allowed.py"
run_git_id "$R5" add -A
run_git_id "$R5" commit -m init -q
BASE5=$(git -C "$R5" rev-parse HEAD)
printf 'top-secret-token\n' >"$R5/secret.txt"
SECRET_BLOB=$(git -C "$R5" hash-object "$R5/secret.txt")
cat >"$T/r5_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/allowed.py`
EOF
B5=$(cd "$R5" && python3 -I "$CLI" baseline 2>"$T/err")
code_b5=$?
printf 'leaked-after-baseline\n' >"$R5/out.txt"
OUT_BLOB=$(git -C "$R5" hash-object "$R5/out.txt")
(cd "$R5" && python3 -I "$CLI" changed "$B5" "$native_t/r5_spec.md") >"$T/out" 2>"$T/err"
code_c5_fail=$?
rm -f "$R5/out.txt"
printf 'v2\n' >"$R5/src/allowed.py"
(cd "$R5" && python3 -I "$CLI" changed "$B5" "$native_t/r5_spec.md") >"$T/out" 2>"$T/err_c5"
code_c5=$?
P5=$(cd "$R5" && python3 -I "$CLI" pin "$B5" "$native_t/r5_spec.md" 2>"$T/err_p5")
code=$?
rm -f "$R5/secret.txt"
label='baseline, changed, and pin keep unrelated untracked blobs out of .git/objects while diff and fsck succeed'
blobless_ok() {
  local diff_out
  [[ "$code_b5" == 0 && "$code_c5_fail" == 1 && "$code_c5" == 0 && "$code" == 0 && -n "$P5" && ! -s "$T/err_p5" ]] &&
    ! git -C "$R5" cat-file -e "$SECRET_BLOB" 2>/dev/null &&
    ! git -C "$R5" cat-file -e "$OUT_BLOB" 2>/dev/null &&
    diff_out=$(git -C "$R5" diff "$BASE5" "$P5") &&
    grep -Fq '+v2' <<<"$diff_out" &&
    git -C "$R5" fsck --full >/dev/null 2>&1
}
expect blobless_ok

# --ignored mismatch between baseline and changed/pin exits 2 with a clear error.
(cd "$R5" && python3 -I "$CLI" changed "$B5" "$native_t/r5_spec.md" --ignored) >"$T/out" 2>"$T/err"
code=$?
label='changed --ignored after baseline without --ignored exits 2'
mismatch_add_ignored_changed() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq -- '--ignored' "$T/err"
}
expect mismatch_add_ignored_changed

(cd "$R5" && python3 -I "$CLI" pin "$B5" "$native_t/r5_spec.md" --ignored) >"$T/out" 2>"$T/err"
code=$?
label='pin --ignored after baseline without --ignored exits 2'
mismatch_add_ignored_pin() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq -- '--ignored' "$T/err"
}
expect mismatch_add_ignored_pin

GIT_DIR="$G_DIR/.git" GIT_WORK_TREE="$F_DIR" python3 -I "$CLI" changed "$SB" "$native_t/shadow_spec.md" >"$T/out" 2>"$T/err"
code=$?
label='changed without --ignored after baseline --ignored exits 2'
mismatch_drop_ignored_changed() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq -- '--ignored' "$T/err"
}
expect mismatch_drop_ignored_changed

GIT_DIR="$G_DIR/.git" GIT_WORK_TREE="$F_DIR" python3 -I "$CLI" pin "$SB" "$native_t/shadow_spec.md" >"$T/out" 2>"$T/err"
code=$?
label='pin without --ignored after baseline --ignored exits 2'
mismatch_drop_ignored_pin() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq -- '--ignored' "$T/err"
}
expect mismatch_drop_ignored_pin

# Submodule dirty state detection: out-of-surface, in-surface changed, pin exit 2, pre-existing dirty, and clean gitlink update.
SUB_SRC="$T/sub_src"
mkdir -p "$SUB_SRC"
git -C "$SUB_SRC" init -q
printf 'sub-v1\n' >"$SUB_SRC/a.txt"
printf 'sub-pre\n' >"$SUB_SRC/pre.txt"
run_git_id "$SUB_SRC" add -A
run_git_id "$SUB_SRC" commit -m "sub init" -q

R6="$T/repo6"
mkdir -p "$R6"
git -C "$R6" init -q
printf 'root\n' >"$R6/main.py"
run_git_id "$R6" -c protocol.file.allow=always submodule add -q "$SUB_SRC" libs/sub
run_git_id "$R6" commit -m "add submodule" -q
printf 'pre-dirty-sub\n' >>"$R6/libs/sub/pre.txt"
printf 'sub-secret\n' >"$R6/libs/sub/secret.txt"
SUB_SECRET_BLOB=$(git -C "$R6/libs/sub" hash-object "$R6/libs/sub/secret.txt")

cat >"$T/r6_outside_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `main.py`
EOF
cat >"$T/r6_inside_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `libs/sub/a.txt`
EOF
cat >"$T/r6_gitlink_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `libs/sub`
EOF

B6=$(cd "$R6" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'sub-v2\n' >"$R6/libs/sub/a.txt"

(cd "$R6" && python3 -I "$CLI" changed "$B6" "$native_t/r6_outside_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed detects tracked edit inside submodule outside surface and omits pre-existing submodule dirty file'
sub_outside_ok() {
  [[ "$code" == 1 ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "libs/sub/a.txt" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'libs/sub/a.txt' "$T/err"
}
expect sub_outside_ok

(cd "$R6" && python3 -I "$CLI" changed "$B6" "$native_t/r6_inside_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed exits 0 and prints <submodule>/<inner path> when submodule edit is in surface'
sub_inside_ok() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "libs/sub/a.txt" ]]
}
expect sub_inside_ok

(cd "$R6" && python3 -I "$CLI" pin "$B6" "$native_t/r6_inside_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='pin exits 2 when in-surface edits sit inside a submodule'
sub_pin_refuse_ok() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq 'libs/sub/a.txt' "$T/err" &&
    ! git -C "$R6/libs/sub" cat-file -e "$SUB_SECRET_BLOB" 2>/dev/null
}
expect sub_pin_refuse_ok

# Clean gitlink commit update inside submodule (without inner dirty changes) pins cleanly.
R7="$T/repo7"
mkdir -p "$R7"
git -C "$R7" init -q
run_git_id "$R7" -c protocol.file.allow=always submodule add -q "$SUB_SRC" libs/sub
run_git_id "$R7" commit -m "add clean sub" -q
BASE7=$(git -C "$R7" rev-parse HEAD)
B7=$(cd "$R7" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'sub-v3\n' >"$R7/libs/sub/a.txt"
run_git_id "$R7/libs/sub" add a.txt
run_git_id "$R7/libs/sub" commit -m "advance sub" -q
(cd "$R7" && python3 -I "$CLI" changed "$B7" "$native_t/r6_gitlink_spec.md") >"$T/out" 2>"$T/err"
code_c7=$?
P7=$(cd "$R7" && python3 -I "$CLI" pin "$B7" "$native_t/r6_gitlink_spec.md" 2>"$T/err_p7")
code_p7=$?
label='clean submodule gitlink update succeeds in changed and pin'
sub_gitlink_ok() {
  [[ "$code_c7" == 0 && "$code_p7" == 0 && -n "$P7" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "libs/sub" ]] &&
    [[ "$(git -C "$R7" diff --name-only "$BASE7" "$P7")" == "libs/sub" ]]
}
expect sub_gitlink_ok

# A repository path containing the alternates separator still snapshots.
if [[ -z "$windows" ]]; then
  R8="$T/repo8:colon"
  mkdir -p "$R8/src"
  git -C "$R8" init -q
  printf 'v1\n' >"$R8/src/allowed.py"
  run_git_id "$R8" add -A
  run_git_id "$R8" commit -m init -q
  cat >"$T/r8_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/allowed.py`
EOF
  B8=$(cd "$R8" && python3 -I "$CLI" baseline 2>"$T/err")
  code_b8=$?
  printf 'v2\n' >"$R8/src/allowed.py"
  (cd "$R8" && python3 -I "$CLI" changed "$B8" "$native_t/r8_spec.md") >"$T/out" 2>"$T/err_c8"
  code_c8=$?
  P8=$(cd "$R8" && python3 -I "$CLI" pin "$B8" "$native_t/r8_spec.md" 2>"$T/err_p8")
  code=$?
  label='baseline, changed, and pin work when the repository path contains a colon'
  colon_ok() {
    [[ "$code_b8" == 0 && "$code_c8" == 0 && "$code" == 0 && -n "$P8" ]] &&
      [[ "$(tr -d '\r' <"$T/out")" == "src/allowed.py" ]] &&
      [[ "$(git -C "$R8" diff --name-only "$P8^" "$P8")" == "src/allowed.py" ]]
  }
  expect colon_ok
fi

# A racily clean out-of-surface entry is rehashed, so a same-size edit is caught.
R9="$T/repo9"
mkdir -p "$R9/src"
git -C "$R9" init -q
git -C "$R9" config core.trustctime false
git -C "$R9" config core.checkStat minimal
printf 'v1\n' >"$R9/src/allowed.py"
printf 'k\n' >"$R9/keep.txt"
run_git_id "$R9" add -A
run_git_id "$R9" commit -m init -q
cat >"$T/r9_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/allowed.py`
EOF
B9=$(cd "$R9" && python3 -I "$CLI" baseline 2>"$T/err")
touch -t 202601010000.00 "$R9/keep.txt"
git -C "$R9" add keep.txt
printf 'z\n' >"$R9/keep.txt"
touch -t 202601010000.00 "$R9/keep.txt" "$R9/.git/index"
(cd "$R9" && python3 -I "$CLI" changed "$B9" "$native_t/r9_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed catches a same-size out-of-surface edit to a racily clean index entry'
racy_ok() { [[ -n "$B9" && "$code" == 1 ]] && grep -Fxq keep.txt "$T/err"; }
expect racy_ok

# Newly embedded repository added after baseline is not entered by changed or pin.
R10="$T/repo10"
mkdir -p "$R10/allowed"
git -C "$R10" init -q
printf 'a\n' >"$R10/allowed/f"
run_git_id "$R10" add -A
run_git_id "$R10" commit -m init -q
cat >"$T/r10_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `allowed`
EOF
B10=$(cd "$R10" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'b\n' >>"$R10/allowed/f"
mkdir -p "$R10/nested"
git -C "$R10/nested" init -q
printf 'seed\n' >"$R10/nested/seed"
run_git_id "$R10/nested" add seed
run_git_id "$R10/nested" commit -m seed -q
git -C "$R10/nested" config filter.x.clean "touch '$T/r10_filter_ran'; cat"
git -C "$R10/nested" config filter.x.smudge cat
printf 'dirty.txt filter=x\n' >"$R10/nested/.gitattributes"
printf 'dirty\n' >"$R10/nested/dirty.txt"
rm -f "$T/r10_filter_ran"
(cd "$R10" && python3 -I "$CLI" changed "$B10" "$native_t/r10_spec.md") >"$T/out" 2>"$T/err"
code_c10=$?
(cd "$R10" && python3 -I "$CLI" pin "$B10" "$native_t/r10_spec.md") >"$T/out_p10" 2>"$T/err_p10"
code=$?
label='changed and pin do not enter post-baseline embedded repository or run its filters'
embedded_no_enter_ok() {
  [[ "$code_c10" == 1 && "$code" == 1 && ! -e "$T/r10_filter_ran" && ! -s "$T/out_p10" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == $'allowed/f\nnested' ]] &&
    grep -Fxq 'nested' "$T/err" &&
    grep -Fxq 'nested' "$T/err_p10"
}
expect embedded_no_enter_ok

# Symlink-swapped submodule is not entered by changed or pin.
if [[ -z "$windows" ]]; then
  R11="$T/repo11"
  mkdir -p "$R11"
  git -C "$R11" init -q
  printf 'root\n' >"$R11/main.py"
  run_git_id "$R11" -c protocol.file.allow=always submodule add -q "$SUB_SRC" libs/sub
  run_git_id "$R11" commit -m "add sub" -q
  B11=$(cd "$R11" && python3 -I "$CLI" baseline 2>"$T/err")

  EXT11="$T/ext11"
  git clone -q "$SUB_SRC" "$EXT11"
  git -C "$EXT11" config filter.x.clean "touch '$T/r11_filter_ran'; cat"
  git -C "$EXT11" config filter.x.smudge cat
  printf 'a.txt filter=x\n' >"$EXT11/.gitattributes"
  printf 'swapped\n' >"$EXT11/a.txt"
  rm -rf "$R11/libs/sub"
  ln -s "$EXT11" "$R11/libs/sub"
  rm -f "$T/r11_filter_ran"

  (cd "$R11" && python3 -I "$CLI" changed "$B11" "$native_t/r6_outside_spec.md") >"$T/out" 2>"$T/err"
  code_c11=$?
  (cd "$R11" && python3 -I "$CLI" pin "$B11" "$native_t/r6_outside_spec.md") >"$T/out_p11" 2>"$T/err_p11"
  code=$?
  label='changed and pin do not follow a symlink-swapped submodule'
  symlink_swap_ok() {
    [[ "$code_c11" == 1 && "$code" == 1 && ! -e "$T/r11_filter_ran" && ! -s "$T/out_p11" ]] &&
      [[ "$(tr -d '\r' <"$T/out")" == "libs/sub" ]] &&
      grep -Fxq 'libs/sub' "$T/err"
  }
  expect symlink_swap_ok
fi

# --- Literal-segment rule (changed / pin) and overlap subcommand ---
R12="$T/repo12"
mkdir -p "$R12/app/users/[id]" "$R12/app/users/list" "$R12/app/users/i" "$R12/src/v[1]" "$R12/src/v1"
git -C "$R12" init -q
printf 'orig\n' >"$R12/app/users/[id]/page.tsx"
printf 'list\n' >"$R12/app/users/list/page.tsx"
printf 'short\n' >"$R12/app/users/i/page.tsx"
printf 'vbracket\n' >"$R12/src/v[1]/a.py"
printf 'vplain\n' >"$R12/src/v1/a.py"
printf 'glob\n' >"$R12/src/b.py"
run_git_id "$R12" add -A
run_git_id "$R12" commit -m init -q

cat >"$T/r12_dyn_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `app/users/[id]/page.tsx`
EOF
cat >"$T/r12_dyn_glob_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `app/users/[id]/*.tsx`
EOF
cat >"$T/r12_list_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `app/users/list/page.tsx`
EOF
cat >"$T/r12_exist_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/v[1]/a.py`
EOF
cat >"$T/r12_glob_range_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/[a-z].py`
EOF

B12=$(cd "$R12" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'updated\n' >"$R12/app/users/[id]/page.tsx"
(cd "$R12" && python3 -I "$CLI" changed "$B12" "$native_t/r12_dyn_spec.md") >"$T/out" 2>"$T/err"
code_c12=$?
P12=$(cd "$R12" && python3 -I "$CLI" pin "$B12" "$native_t/r12_dyn_spec.md" 2>"$T/err_p12")
code_p12=$?
label='changed and pin accept an edit to a dynamic-route literal path app/users/[id]/page.tsx'
dyn_accept_ok() {
  [[ "$code_c12" == 0 && "$code_p12" == 0 && -n "$P12" && ! -s "$T/err" && ! -s "$T/err_p12" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "app/users/[id]/page.tsx" ]] &&
    [[ "$(git -C "$R12" diff --name-only "$P12^" "$P12")" == "app/users/[id]/page.tsx" ]]
}
expect dyn_accept_ok

printf 'updated-i\n' >"$R12/app/users/i/page.tsx"
(cd "$R12" && python3 -I "$CLI" changed "$B12" "$native_t/r12_dyn_spec.md") >"$T/out" 2>"$T/err"
code_c12_i=$?
(cd "$R12" && python3 -I "$CLI" pin "$B12" "$native_t/r12_dyn_spec.md") >"$T/out_p12_i" 2>"$T/err_p12_i"
code_p12_i=$?
label='changed and pin reject app/users/i/page.tsx under app/users/[id]/page.tsx'
dyn_reject_ok() {
  [[ "$code_c12_i" == 1 && "$code_p12_i" == 1 && ! -s "$T/out_p12_i" ]] &&
    grep -Fxq 'app/users/i/page.tsx' "$T/err" &&
    grep -Fxq 'app/users/i/page.tsx' "$T/err_p12_i"
}
expect dyn_reject_ok

(cd "$R12" && python3 -I "$CLI" changed "$B12" "$native_t/r12_dyn_glob_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='mixed dynamic-route and glob entry rejects app/users/i/page.tsx'
dyn_mixed_reject() { [[ "$code" == 1 ]] && grep -Fxq 'app/users/i/page.tsx' "$T/err"; }
expect dyn_mixed_reject
git -C "$R12" checkout -- app/users/i/page.tsx
printf 'layout\n' >"$R12/app/users/[id]/layout.tsx"
(cd "$R12" && python3 -I "$CLI" changed "$B12" "$native_t/r12_dyn_glob_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='mixed dynamic-route and glob entry accepts app/users/[id]/layout.tsx'
dyn_mixed_accept() { [[ "$code" == 0 && ! -s "$T/err" ]] && grep -Fxq 'app/users/[id]/layout.tsx' "$T/out"; }
expect dyn_mixed_accept
rm -f "$R12/app/users/[id]/layout.tsx"
git -C "$R12" checkout -- app/users/[id]/page.tsx

# Existing literal path with brackets (v[1]) is literal; non-existent non-route [a-z] stays a glob.
B12_E=$(cd "$R12" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'vb2\n' >"$R12/src/v[1]/a.py"
(cd "$R12" && python3 -I "$CLI" changed "$B12_E" "$native_t/r12_exist_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed treats existing literal path src/v[1]/a.py as literal'
exist_lit_ok() { [[ "$code" == 0 && "$(tr -d '\r' <"$T/out")" == "src/v[1]/a.py" ]]; }
expect exist_lit_ok
printf 'vp2\n' >"$R12/src/v1/a.py"
(cd "$R12" && python3 -I "$CLI" changed "$B12_E" "$native_t/r12_exist_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed rejects src/v1/a.py when src/v[1]/a.py exists on disk'
exist_lit_reject() { [[ "$code" == 1 ]] && grep -Fxq 'src/v1/a.py' "$T/err"; }
expect exist_lit_reject
git -C "$R12" checkout -- 'src/v[1]/a.py' src/v1/a.py

B12_G=$(cd "$R12" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'glob2\n' >"$R12/src/b.py"
(cd "$R12" && python3 -I "$CLI" changed "$B12_G" "$native_t/r12_glob_range_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed keeps non-existent non-route [a-z] as a glob'
glob_range_ok() { [[ "$code" == 0 && "$(tr -d '\r' <"$T/out")" == "src/b.py" ]]; }
expect glob_range_ok
git -C "$R12" checkout -- src/b.py

# surface.py overlap CLI tests
cat >"$T/ov_src_dir.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src`
EOF
cat >"$T/ov_src_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/a.py`
EOF
cat >"$T/ov_src_glob_py.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/*.py`
EOF
cat >"$T/ov_src_glob_md.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/*.md`
EOF
cat >"$T/ov_linked_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `linked-src/a.py`
EOF

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/r12_dyn_spec.md" "$native_t/r12_list_spec.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 0 for app/users/[id]/page.tsx vs app/users/list/page.tsx'
ov_dyn_disjoint() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
expect ov_dyn_disjoint

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_src_dir.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 1 for src vs src/a.py naming both specs and entries'
ov_dir_conflict() {
  [[ "$code" == 1 && ! -s "$T/out" ]] &&
    grep -F 'ov_src_dir.md' "$T/err" | grep -F 'ov_src_file.md' | grep -F "'src'" | grep -Fq "'src/a.py'"
}
expect ov_dir_conflict

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_src_glob_py.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 1 for src/*.py vs src/a.py'
ov_glob_file_conflict() {
  [[ "$code" == 1 && ! -s "$T/out" ]] &&
    grep -F 'ov_src_glob_py.md' "$T/err" | grep -F 'ov_src_file.md' | grep -F "'src/*.py'" | grep -Fq "'src/a.py'"
}
expect ov_glob_file_conflict

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_src_glob_py.md" "$native_t/ov_src_glob_md.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 1 for src/*.py vs src/*.md (glob vs glob)'
ov_glob_glob_conflict() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -Fq "'src/*.md'" "$T/err"; }
expect ov_glob_glob_conflict

cat >"$T/ov_neg_class.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/[!a].py`
EOF
cat >"$T/ov_upper_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/A.py`
EOF
cat >"$T/ov_lower_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/a.py`
EOF

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_neg_class.md" "$native_t/ov_upper_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 1 for src/[!a].py vs src/A.py'
ov_neg_class_upper_conflict() {
  [[ "$code" == 1 && ! -s "$T/out" ]] &&
    grep -F 'ov_neg_class.md' "$T/err" | grep -F 'ov_upper_file.md' | grep -F "'src/[!a].py'" | grep -Fq "'src/A.py'"
}
expect ov_neg_class_upper_conflict

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_neg_class.md" "$native_t/ov_lower_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 0 for src/[!a].py vs src/a.py'
ov_neg_class_lower_disjoint() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
expect ov_neg_class_lower_disjoint

if [[ -z "$windows" ]]; then
  ln -s src "$R12/linked-src"
  (cd "$R12/app" && python3 -I "$CLI" overlap "$native_t/ov_linked_file.md" "$native_t/ov_src_file.md") >"$T/out" 2>"$T/err"
  code=$?
  label='overlap resolves symlinks from git root even when invoked from a subdir'
  ov_symlink_conflict() {
    [[ "$code" == 1 && ! -s "$T/out" ]] &&
      grep -F 'ov_linked_file.md' "$T/err" | grep -F 'ov_src_file.md' | grep -F "'linked-src/a.py'" | grep -Fq "'src/a.py'"
  }
  expect ov_symlink_conflict

  EXT_OV="$T/ext_ov"
  mkdir -p "$EXT_OV"
  ln -s "$EXT_OV" "$R12/ext-a"
  ln -s "$EXT_OV" "$R12/ext-b"
  cat >"$T/ov_ext_a.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `ext-a/shared.py`
EOF
  cat >"$T/ov_ext_b.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `ext-b/shared.py`
EOF
  python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_ext_a.md" "$native_t/ov_ext_b.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap detects two symlinks resolving to the same target outside the root'
  ov_ext_conflict() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F 'ov_ext_a.md' "$T/err" | grep -Fq 'ov_ext_b.md'; }
  expect ov_ext_conflict
fi

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/explore.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap rejects non-writer spec with exit 2'
ov_nonwriter() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect ov_nonwriter

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/invalid.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap rejects invalid writer spec with exit 2'
ov_invalid() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect ov_invalid

python3 -I "$CLI" overlap --cwd "$R12" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap rejects a single spec with exit 2'
ov_single() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect ov_single

NON_GIT_OV="$T/non_git_ov"
mkdir -p "$NON_GIT_OV/src"
if [[ -z "$windows" ]]; then
  ln -s src "$NON_GIT_OV/linked-src"
  python3 -I "$CLI" overlap --cwd "$NON_GIT_OV" "$native_t/ov_linked_file.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap resolves symlinks relative to --cwd when not in a Git repo'
  ov_nongit_symlink() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F 'ov_linked_file.md' "$T/err" | grep -Fq 'ov_src_file.md'; }
  expect ov_nongit_symlink
fi
python3 -I "$CLI" overlap --cwd "$T/no-such-dir" "$native_t/ov_src_dir.md" "$native_t/ov_src_file.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap rejects missing --cwd directory with exit 2'
ov_missing_cwd() { [[ "$code" == 2 && ! -s "$T/out" ]] && grep -Fq 'odd-flow: ' "$T/err"; }
expect ov_missing_cwd

# Dynamic-route segments stay literal even when no matching path exists on disk (create or delete).
R13="$T/repo13"
mkdir -p "$R13/app/users/i"
git -C "$R13" init -q
printf 'orig-i\n' >"$R13/app/users/i/page.tsx"
run_git_id "$R13" add -A
run_git_id "$R13" commit -m init -q

python3 -I "$CLI" overlap --cwd "$R13" "$native_t/r12_dyn_spec.md" "$native_t/r12_list_spec.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 0 for app/users/[id]/page.tsx vs app/users/list/page.tsx when neither exists on disk'
ov_missing_dyn_list() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
expect ov_missing_dyn_list

cat >"$T/r13_i_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `app/users/i/page.tsx`
EOF
python3 -I "$CLI" overlap --cwd "$R13" "$native_t/r12_dyn_spec.md" "$native_t/r13_i_spec.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 0 for non-existent app/users/[id]/page.tsx vs app/users/i/page.tsx'
ov_missing_dyn_i() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
expect ov_missing_dyn_i

B13=$(cd "$R13" && python3 -I "$CLI" baseline 2>"$T/err")
mkdir -p "$R13/app/users/[id]"
printf 'created-dyn\n' >"$R13/app/users/[id]/page.tsx"
(cd "$R13" && python3 -I "$CLI" changed "$B13" "$native_t/r12_dyn_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed accepts newly created app/users/[id]/page.tsx when directory was absent at baseline'
changed_new_dyn_ok() { [[ "$code" == 0 && ! -s "$T/err" ]] && [[ "$(tr -d '\r' <"$T/out")" == "app/users/[id]/page.tsx" ]]; }
expect changed_new_dyn_ok

printf 'edited-i\n' >"$R13/app/users/i/page.tsx"
(cd "$R13" && python3 -I "$CLI" changed "$B13" "$native_t/r12_dyn_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed rejects app/users/i/page.tsx beside newly created app/users/[id]/page.tsx'
changed_new_dyn_reject_i() { [[ "$code" == 1 ]] && grep -Fxq 'app/users/i/page.tsx' "$T/err"; }
expect changed_new_dyn_reject_i

git -C "$R13" checkout -- app/users/i/page.tsx
run_git_id "$R13" add app/users/[id]/page.tsx
run_git_id "$R13" commit -m "add dyn route" -q
B13_DEL=$(cd "$R13" && python3 -I "$CLI" baseline 2>"$T/err")
rm -rf "$R13/app/users/[id]"
(cd "$R13" && python3 -I "$CLI" changed "$B13_DEL" "$native_t/r12_dyn_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='changed accepts deleting app/users/[id]/page.tsx when directory is removed'
changed_del_dyn_ok() { [[ "$code" == 0 && ! -s "$T/err" ]] && [[ "$(tr -d '\r' <"$T/out")" == "app/users/[id]/page.tsx" ]]; }
expect changed_del_dyn_ok

# Segments with * or ? stay globs even when a file literally named * or ? exists on disk.
if [[ -z "$windows" ]]; then
  R14="$T/repo14"
  mkdir -p "$R14/star" "$R14/qdir"
  git -C "$R14" init -q
  printf 'lit-star\n' >"$R14/star/*"
  printf 'other\n' >"$R14/star/other.py"
  printf 'lit-q\n' >"$R14/qdir/?"
  printf 'qa\n' >"$R14/qdir/a"
  run_git_id "$R14" add -A
  run_git_id "$R14" commit -m init -q

  cat >"$T/r14_star_glob.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `star/*`
EOF
  cat >"$T/r14_star_other.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `star/other.py`
EOF
  cat >"$T/r14_q_glob.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `qdir/?`
EOF
  cat >"$T/r14_q_other.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `qdir/a`
EOF

  python3 -I "$CLI" overlap --cwd "$R14" "$native_t/r14_star_glob.md" "$native_t/r14_star_other.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap keeps star/* as a glob even when star/* exists on disk'
  ov_star_glob() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'star/*'" "$T/err" | grep -Fq "'star/other.py'"; }
  expect ov_star_glob

  python3 -I "$CLI" overlap --cwd "$R14" "$native_t/r14_q_glob.md" "$native_t/r14_q_other.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap keeps qdir/? as a glob even when qdir/? exists on disk'
  ov_q_glob() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'qdir/?'" "$T/err" | grep -Fq "'qdir/a'"; }
  expect ov_q_glob

  B14=$(cd "$R14" && python3 -I "$CLI" baseline 2>"$T/err")
  printf 'edited-other\n' >"$R14/star/other.py"
  (cd "$R14" && python3 -I "$CLI" changed "$B14" "$native_t/r14_star_glob.md") >"$T/out" 2>"$T/err"
  code=$?
  label='changed keeps star/* as a glob matching star/other.py when star/* exists on disk'
  changed_star_glob() { [[ "$code" == 0 && ! -s "$T/err" ]] && [[ "$(tr -d '\r' <"$T/out")" == "star/other.py" ]]; }
  expect changed_star_glob

  git -C "$R14" checkout -- star/other.py
  printf 'edited-qa\n' >"$R14/qdir/a"
  (cd "$R14" && python3 -I "$CLI" changed "$B14" "$native_t/r14_q_glob.md") >"$T/out" 2>"$T/err"
  code=$?
  label='changed keeps qdir/? as a glob matching qdir/a when qdir/? exists on disk'
  changed_q_glob() { [[ "$code" == 0 && ! -s "$T/err" ]] && [[ "$(tr -d '\r' <"$T/out")" == "qdir/a" ]]; }
  expect changed_q_glob
fi

# Parent-owned odd/tasks/ changes outside the surface are ignored by changed and pin;
# explicitly listed odd/tasks/ paths and sibling prefixes like odd/tasks_other/ keep normal rules.
R15="$T/repo15"
mkdir -p "$R15/src" "$R15/odd/tasks" "$R15/odd/tasks_other"
git -C "$R15" init -q
printf 'v1\n' >"$R15/src/allowed.py"
printf 'task-a-v1\n' >"$R15/odd/tasks/a.md"
printf 'task-x-v1\n' >"$R15/odd/tasks/x.md"
printf 'other-v1\n' >"$R15/odd/tasks_other/x.md"
run_git_id "$R15" add -A
run_git_id "$R15" commit -m init -q
BASE15=$(git -C "$R15" rev-parse HEAD)

cat >"$T/r15_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/allowed.py`
EOF
cat >"$T/r15_listed_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `src/allowed.py`
- `odd/tasks/x.md`
EOF

B15=$(cd "$R15" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'v2\n' >"$R15/src/allowed.py"
printf 'task-a-v2\n' >"$R15/odd/tasks/a.md"
printf 'task-b-new\n' >"$R15/odd/tasks/b.md"

(cd "$R15" && python3 -I "$CLI" changed "$B15" "$native_t/r15_spec.md") >"$T/out" 2>"$T/err"
code_c15=$?
P15=$(cd "$R15" && python3 -I "$CLI" pin "$B15" "$native_t/r15_spec.md" 2>"$T/err_p15")
code_p15=$?
label='unlisted odd/tasks/ parent edits are ignored by changed and excluded from pin candidate'
odd_tasks_exempt_ok() {
  [[ "$code_c15" == 0 && "$code_p15" == 0 && -n "$P15" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == "src/allowed.py" ]] &&
    grep -Fq 'odd-flow: note: ignored parent-owned odd/tasks/ changes outside the allowed edit surfaces:' "$T/err" &&
    grep -Fxq 'odd/tasks/a.md' "$T/err" &&
    grep -Fxq 'odd/tasks/b.md' "$T/err" &&
    ! grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fq 'odd-flow: note: ignored parent-owned odd/tasks/ changes outside the allowed edit surfaces:' "$T/err_p15" &&
    grep -Fxq 'odd/tasks/a.md' "$T/err_p15" &&
    grep -Fxq 'odd/tasks/b.md' "$T/err_p15" &&
    [[ "$(git -C "$R15" diff --name-only --no-renames "$BASE15" "$P15")" == "src/allowed.py" ]] &&
    [[ "$(git -C "$R15" show "$P15:odd/tasks/a.md" | tr -d '\r')" == "task-a-v1" ]] &&
    ! git -C "$R15" ls-tree -r --name-only "$P15" | grep -Fqx 'odd/tasks/b.md'
}
expect odd_tasks_exempt_ok

git -C "$R15" checkout -- odd/tasks/a.md
rm -f "$R15/odd/tasks/b.md"
printf 'task-x-v2\n' >"$R15/odd/tasks/x.md"
(cd "$R15" && python3 -I "$CLI" changed "$B15" "$native_t/r15_listed_spec.md") >"$T/out" 2>"$T/err"
code_c15_l=$?
P15_L=$(cd "$R15" && python3 -I "$CLI" pin "$B15" "$native_t/r15_listed_spec.md" 2>"$T/err_p15_l")
code_p15_l=$?
label='listed odd/tasks/x.md edit is printed by changed and included in pin candidate'
odd_tasks_listed_ok() {
  [[ "$code_c15_l" == 0 && "$code_p15_l" == 0 && -n "$P15_L" && ! -s "$T/err" && ! -s "$T/err_p15_l" ]] &&
    [[ "$(tr -d '\r' <"$T/out")" == $'odd/tasks/x.md\nsrc/allowed.py' ]] &&
    [[ "$(git -C "$R15" diff --name-only --no-renames "$BASE15" "$P15_L" | LC_ALL=C sort)" == $'odd/tasks/x.md\nsrc/allowed.py' ]]
}
expect odd_tasks_listed_ok
git -C "$R15" checkout -- odd/tasks/x.md

printf 'other-v2\n' >"$R15/odd/tasks_other/x.md"
(cd "$R15" && python3 -I "$CLI" changed "$B15" "$native_t/r15_spec.md") >"$T/out" 2>"$T/err"
code=$?
label='unlisted odd/tasks_other/x.md still fails changed as out of surface'
odd_tasks_other_reject() {
  [[ "$code" == 1 ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" &&
    grep -Fxq 'odd/tasks_other/x.md' "$T/err"
}
expect odd_tasks_other_reject

# Parent git add -A inside _snapshot_tree must not trigger submodule core.fsmonitor hooks.
R16="$T/repo16"
mkdir -p "$R16"
git -C "$R16" init -q
printf 'root\n' >"$R16/main.py"
run_git_id "$R16" -c protocol.file.allow=always submodule add -q "$SUB_SRC" libs/sub
run_git_id "$R16" commit -m "add sub" -q
cat >"$T/r16_fsmon.sh" <<EOF
#!/bin/sh
printf 'ran\n' >>"$native_t/r16_fsmon.log"
exit 1
EOF
chmod +x "$T/r16_fsmon.sh"
git -C "$R16/libs/sub" config core.fsmonitor "$native_t/r16_fsmon.sh"
printf 'sub-dirty\n' >>"$R16/libs/sub/a.txt"
cat >"$T/r16_spec.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `main.py`
EOF
rm -f "$T/r16_fsmon.log"
B16=$(cd "$R16" && python3 -I "$CLI" baseline 2>"$T/err_b16")
code_b16=$?
printf 'root-v2\n' >"$R16/main.py"
(cd "$R16" && python3 -I "$CLI" changed "$B16" "$native_t/r16_spec.md") >"$T/out" 2>"$T/err_c16"
code_c16=$?
P16=$(cd "$R16" && python3 -I "$CLI" pin "$B16" "$native_t/r16_spec.md" 2>"$T/err_p16")
code_p16=$?
label='baseline, changed, and pin do not trigger submodule core.fsmonitor'
sub_fsmonitor_silent() {
  [[ "$code_b16" == 0 && "$code_c16" == 0 && "$code_p16" == 0 && -n "$P16" && ! -s "$T/r16_fsmon.log" ]]
}
expect sub_fsmonitor_silent

# Non-unmerged write-tree failure on the copied index reports Git stderr without claiming unmerged.
R17="$T/repo17"
mkdir -p "$R17"
git -C "$R17" init -q
printf 'a\n' >"$R17/a.txt"
run_git_id "$R17" add a.txt
run_git_id "$R17" commit -m init -q
FAKE_OID=$(git -C "$R17" rev-parse HEAD | sed 's/./0/g; s/0$/1/')
git -C "$R17" update-index --add --info-only --cacheinfo "100644,$FAKE_OID,ghost.txt"
(cd "$R17" && python3 -I "$CLI" baseline) >"$T/out" 2>"$T/err"
code=$?
label='baseline reports Git stderr on non-unmerged write-tree failure without claiming unmerged'
write_tree_fail_ok() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Eq '^odd-flow: ' "$T/err" &&
    grep -Fq 'ghost.txt' "$T/err" &&
    ! grep -Fqi 'unmerged' "$T/err"
}
expect write_tree_fail_ok

# Submodule under odd/tasks/ keeps normal out-of-surface and redirect guards.
R18="$T/repo18"
mkdir -p "$R18/src"
git -C "$R18" init -q
printf 'v1\n' >"$R18/src/allowed.py"
run_git_id "$R18" -c protocol.file.allow=always submodule add -q "$SUB_SRC" odd/tasks/lib
run_git_id "$R18" add -A && run_git_id "$R18" commit -m init -q
B18=$(cd "$R18" && python3 -I "$CLI" baseline 2>"$T/err")
printf 'sub-v2\n' >"$R18/odd/tasks/lib/a.txt"
(cd "$R18" && python3 -I "$CLI" changed "$B18" "$native_t/r15_spec.md") >"$T/out" 2>"$T/err"
code_c18=$?
(cd "$R18" && python3 -I "$CLI" pin "$B18" "$native_t/r15_spec.md") >"$T/out_p18" 2>"$T/err_p18"
code_p18=$?
label='unlisted odd/tasks/lib submodule inner edit fails changed and pin as out of surface'
odd_tasks_sub_inner_reject() {
  [[ "$code_c18" == 1 && "$code_p18" == 1 && ! -s "$T/out_p18" && "$(tr -d '\r' <"$T/out")" == "odd/tasks/lib/a.txt" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" && grep -Fxq 'odd/tasks/lib/a.txt' "$T/err" &&
    ! grep -Fq 'odd-flow: note: ignored parent-owned odd/tasks/' "$T/err" &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err_p18" && grep -Fxq 'odd/tasks/lib/a.txt' "$T/err_p18"
}
expect odd_tasks_sub_inner_reject

git -C "$R18/odd/tasks/lib" checkout -- a.txt
git clone -q "$SUB_SRC" "$T/ext18"
printf 'gitdir: %s\n' "$native_t/ext18/.git" >"$R18/odd/tasks/lib/.git"
(cd "$R18" && python3 -I "$CLI" changed "$B18" "$native_t/r15_spec.md") >"$T/out" 2>"$T/err"
code_c18_r=$?
(cd "$R18" && python3 -I "$CLI" pin "$B18" "$native_t/r15_spec.md") >"$T/out_p18_r" 2>"$T/err_p18_r"
code_p18_r=$?
label='redirected odd/tasks/lib submodule fails changed and pin as out of surface'
odd_tasks_sub_redirect_reject() {
  [[ "$code_c18_r" == 1 && "$code_p18_r" == 1 && ! -s "$T/out_p18_r" && "$(tr -d '\r' <"$T/out")" == "odd/tasks/lib" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" && grep -Fxq 'odd/tasks/lib' "$T/err" &&
    ! grep -Fq 'odd-flow: note: ignored parent-owned odd/tasks/' "$T/err" &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err_p18_r" && grep -Fxq 'odd/tasks/lib' "$T/err_p18_r"
}
expect odd_tasks_sub_redirect_reject

# Replacing an unlisted base file odd/tasks/a with a directory holding an allowed child fails.
R19="$T/repo19"
mkdir -p "$R19/odd/tasks"
git -C "$R19" init -q
printf 'file-v1\n' >"$R19/odd/tasks/a"
run_git_id "$R19" add -A && run_git_id "$R19" commit -m init -q
printf '# Role: write\n\n## Allowed edit surfaces\n- `odd/tasks/a/b`\n' >"$T/r19_spec.md"
B19=$(cd "$R19" && python3 -I "$CLI" baseline 2>"$T/err")
rm -f "$R19/odd/tasks/a" && mkdir -p "$R19/odd/tasks/a" && printf 'dir-b\n' >"$R19/odd/tasks/a/b"
(cd "$R19" && python3 -I "$CLI" changed "$B19" "$native_t/r19_spec.md") >"$T/out" 2>"$T/err"
code_c19=$?
(cd "$R19" && python3 -I "$CLI" pin "$B19" "$native_t/r19_spec.md") >"$T/out_p19" 2>"$T/err_p19"
code_p19=$?
label='replacing unlisted odd/tasks/a file with odd/tasks/a/b directory fails changed and pin'
odd_tasks_df_reject() {
  [[ "$code_c19" == 1 && "$code_p19" == 1 && ! -s "$T/out_p19" ]] &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err" && grep -Fxq 'odd/tasks/a' "$T/err" &&
    ! grep -Fq 'odd-flow: note: ignored parent-owned odd/tasks/' "$T/err" &&
    grep -Fq 'odd-flow: outside the allowed edit surfaces:' "$T/err_p19" && grep -Fxq 'odd/tasks/a' "$T/err_p19"
}
expect odd_tasks_df_reject

# Post-glob symlink resolution, loop safety, budget, and .git skip in overlap.
cat >"$T/ov_pg_star_link_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `a/*/link/file.py`
EOF
cat >"$T/ov_pg_globstar_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `a/**/file.py`
EOF
cat >"$T/ov_pg_star_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `a/*/file.py`
EOF
cat >"$T/ov_pg_star_py.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `a/*.py`
EOF
cat >"$T/ov_pg_b_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `b/file.py`
EOF
cat >"$T/ov_pg_b_deep_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `b/deep/file.py`
EOF
cat >"$T/ov_pg_b_real_py.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `b/real.py`
EOF
cat >"$T/ov_pg_c_file.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `c/file.py`
EOF

# Missing on disk: all post-glob pairs stay exit 0.
R_OV_EMPTY="$T/repo_ov_empty"
mkdir -p "$R_OV_EMPTY"
git -C "$R_OV_EMPTY" init -q

for pair in \
  "ov_pg_star_link_file|ov_pg_b_file|a/*/link/file.py vs b/file.py" \
  "ov_pg_globstar_file|ov_pg_b_file|a/**/file.py vs b/file.py" \
  "ov_pg_star_file|ov_pg_b_file|a/*/file.py vs b/file.py" \
  "ov_pg_globstar_file|ov_pg_b_deep_file|a/**/file.py vs b/deep/file.py" \
  "ov_pg_star_py|ov_pg_b_real_py|a/*.py vs b/real.py"; do
  IFS='|' read -r s1 s2 desc <<<"$pair"
  python3 -I "$CLI" overlap --cwd "$R_OV_EMPTY" "$native_t/$s1.md" "$native_t/$s2.md" >"$T/out" 2>"$T/err"
  code=$?
  label="overlap exits 0 when nothing exists on disk ($desc)"
  ov_empty_ok() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_empty_ok
done

if [[ -z "$windows" ]]; then
  # 1) a/*/link/file.py vs b/file.py with a/x/link -> ../../b (and disjoint a/x/link -> ../../c)
  R_OV1="$T/repo_ov1"
  mkdir -p "$R_OV1/a/x" "$R_OV1/b" "$R_OV1/c"
  git -C "$R_OV1" init -q
  ln -s ../../b "$R_OV1/a/x/link"
  python3 -I "$CLI" overlap --cwd "$R_OV1" "$native_t/ov_pg_star_link_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 1 for a/*/link/file.py vs b/file.py via a/x/link -> ../../b'
  ov_pg1_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/*/link/file.py'" "$T/err" | grep -Fq "'b/file.py'"; }
  expect ov_pg1_hit

  rm "$R_OV1/a/x/link"
  ln -s ../../c "$R_OV1/a/x/link"
  python3 -I "$CLI" overlap --cwd "$R_OV1" "$native_t/ov_pg_star_link_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 0 for a/*/link/file.py vs b/file.py when a/x/link -> ../../c'
  ov_pg1_miss() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_pg1_miss

  # 2) a/**/file.py vs b/file.py (depth >= 2 dir symlink) and a/**/file.py vs b/deep/file.py (** continues past link)
  R_OV2="$T/repo_ov2"
  mkdir -p "$R_OV2/a/x/y" "$R_OV2/b/deep" "$R_OV2/c/deep"
  git -C "$R_OV2" init -q
  ln -s ../../../b "$R_OV2/a/x/y/link"
  python3 -I "$CLI" overlap --cwd "$R_OV2" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 1 for a/**/file.py vs b/file.py via depth-2 dir symlink a/x/y/link -> ../../../b'
  ov_pg2_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/**/file.py'" "$T/err" | grep -Fq "'b/file.py'"; }
  expect ov_pg2_hit

  python3 -I "$CLI" overlap --cwd "$R_OV2" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_b_deep_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 1 for a/**/file.py vs b/deep/file.py (** continues past symlink)'
  ov_pg2_deep_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/**/file.py'" "$T/err" | grep -Fq "'b/deep/file.py'"; }
  expect ov_pg2_deep_hit

  rm "$R_OV2/a/x/y/link"
  ln -s ../../../c "$R_OV2/a/x/y/link"
  python3 -I "$CLI" overlap --cwd "$R_OV2" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 0 for a/**/file.py vs b/file.py when depth-2 link points to c'
  ov_pg2_miss() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_pg2_miss

  python3 -I "$CLI" overlap --cwd "$R_OV2" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_b_deep_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 0 for a/**/file.py vs b/deep/file.py when depth-2 link points to c'
  ov_pg2_deep_miss() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_pg2_deep_miss

  # 3) a/*/file.py vs b/file.py with a/link -> ../b (and disjoint a/link -> ../c)
  R_OV3="$T/repo_ov3"
  mkdir -p "$R_OV3/a" "$R_OV3/b" "$R_OV3/c"
  git -C "$R_OV3" init -q
  ln -s ../b "$R_OV3/a/link"
  python3 -I "$CLI" overlap --cwd "$R_OV3" "$native_t/ov_pg_star_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 1 for a/*/file.py vs b/file.py via glob-matched symlink a/link -> ../b'
  ov_pg3_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/*/file.py'" "$T/err" | grep -Fq "'b/file.py'"; }
  expect ov_pg3_hit

  rm "$R_OV3/a/link"
  ln -s ../c "$R_OV3/a/link"
  python3 -I "$CLI" overlap --cwd "$R_OV3" "$native_t/ov_pg_star_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 0 for a/*/file.py vs b/file.py when a/link -> ../c'
  ov_pg3_miss() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_pg3_miss

  # 4) File symlink: a/*.py vs b/real.py with a/l.py -> ../b/real.py (and disjoint a/l.py -> ../c/other.py)
  R_OV4="$T/repo_ov4"
  mkdir -p "$R_OV4/a" "$R_OV4/b" "$R_OV4/c"
  git -C "$R_OV4" init -q
  printf 'real\n' >"$R_OV4/b/real.py"
  printf 'other\n' >"$R_OV4/c/other.py"
  ln -s ../b/real.py "$R_OV4/a/l.py"
  python3 -I "$CLI" overlap --cwd "$R_OV4" "$native_t/ov_pg_star_py.md" "$native_t/ov_pg_b_real_py.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 1 for a/*.py vs b/real.py via file symlink a/l.py -> ../b/real.py'
  ov_pg4_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/*.py'" "$T/err" | grep -Fq "'b/real.py'"; }
  expect ov_pg4_hit

  rm "$R_OV4/a/l.py"
  ln -s ../c/other.py "$R_OV4/a/l.py"
  python3 -I "$CLI" overlap --cwd "$R_OV4" "$native_t/ov_pg_star_py.md" "$native_t/ov_pg_b_real_py.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap exits 0 for a/*.py vs b/real.py when file symlink points to c/other.py'
  ov_pg4_miss() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_pg4_miss

  # 5) Loop safety: symlink cycle a/x/loop -> .. finishes cleanly with correct overlap/non-overlap result
  R_OV_LOOP="$T/repo_ov_loop"
  mkdir -p "$R_OV_LOOP/a/x" "$R_OV_LOOP/b" "$R_OV_LOOP/c"
  git -C "$R_OV_LOOP" init -q
  ln -s .. "$R_OV_LOOP/a/x/loop"
  python3 -I "$CLI" overlap --cwd "$R_OV_LOOP" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_c_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap terminates cleanly with exit 0 on symlink cycle a/x/loop -> .. when disjoint'
  ov_loop_disjoint() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
  expect ov_loop_disjoint

  ln -s ../../b "$R_OV_LOOP/a/x/to_b"
  python3 -I "$CLI" overlap --cwd "$R_OV_LOOP" "$native_t/ov_pg_globstar_file.md" "$native_t/ov_pg_b_file.md" >"$T/out" 2>"$T/err"
  code=$?
  label='overlap terminates cleanly with exit 1 on symlink cycle alongside a/x/to_b -> ../../b'
  ov_loop_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'a/**/file.py'" "$T/err" | grep -Fq "'b/file.py'"; }
  expect ov_loop_hit
fi

# 6) Budget (>20000 directory entries) exits 2 naming the entry, and hc_worker.py batch exits 2 without traceback.
R_OV_BUDGET="$T/repo_ov_budget"
mkdir -p "$R_OV_BUDGET"
git -C "$R_OV_BUDGET" init -q
python3 -I - "$R_OV_BUDGET/big" <<'PY'
import os, sys
root = sys.argv[1]
os.makedirs(root, exist_ok=True)
for i in range(210):
    d = os.path.join(root, f"d{i:03d}")
    os.mkdir(d)
    for j in range(100):
        open(os.path.join(d, f"f{j:02d}"), "wb").close()
PY
cat >"$T/ov_pg_big.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `big/**/f.py`
EOF
cat >"$T/ov_pg_other.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `other/f.py`
EOF

python3 -I "$CLI" overlap --cwd "$R_OV_BUDGET" "$native_t/ov_pg_big.md" "$native_t/ov_pg_other.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap exits 2 naming the entry when traversal budget is exhausted'
ov_budget_ok() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq 'big/**/f.py' "$T/err"
}
expect ov_budget_ok

cat >"$T/ov_hc_budget_manifest.json" <<EOF
[
  {"spec_file": "$native_t/ov_pg_big.md", "name": "w-big"},
  {"spec_file": "$native_t/ov_pg_other.md", "name": "w-other"}
]
EOF
mkdir -p "$T/ov_hc_home" "$T/ov_hc_odd"
printf '{"default":"test","profiles":{"test":{"write":{"agent":"claude"}}}}\n' >"$T/ov_hc_odd/profiles.json"
env -u HC_TERMINAL_ID -u CLAUDE_PLUGIN_DATA -u PLUGIN_DATA HOME="$T/ov_hc_home" ODD_FLOW_HOME="$T/ov_hc_odd" \
  python3 -I "$ROOT/skills/odd-flow/scripts/hc_worker.py" batch \
  --manifest "$native_t/ov_hc_budget_manifest.json" --cwd "$R_OV_BUDGET" --json >"$T/out" 2>"$T/err"
code=$?
label='hc_worker.py batch exits 2 cleanly without traceback when overlap hits traversal budget'
ov_hc_budget_ok() {
  [[ "$code" == 2 && ! -s "$T/out" ]] &&
    grep -Fq 'odd-flow: ' "$T/err" &&
    grep -Fq 'big/**/f.py' "$T/err" &&
    ! grep -Fq 'Traceback' "$T/err"
}
expect ov_hc_budget_ok

# 7) .git skip: many directories inside .git do not exhaust the budget for **, while real content still overlaps.
R_OV_GIT="$T/repo_ov_git"
mkdir -p "$R_OV_GIT/sub/real"
git -C "$R_OV_GIT" init -q
python3 -I - "$R_OV_GIT/sub/.git/objects" <<'PY'
import os, sys
root = sys.argv[1]
os.makedirs(root, exist_ok=True)
for i in range(210):
    d = os.path.join(root, f"g{i:03d}")
    os.mkdir(d)
    for j in range(100):
        os.mkdir(os.path.join(d, f"s{j:02d}"))
PY
printf 'x\n' >"$R_OV_GIT/sub/real/f.py"
cat >"$T/ov_pg_sub_globstar.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `sub/**/f.py`
EOF
cat >"$T/ov_pg_sub_real.md" <<'EOF'
# Role: write

## Allowed edit surfaces
- `sub/real/f.py`
EOF

python3 -I "$CLI" overlap --cwd "$R_OV_GIT" "$native_t/ov_pg_sub_globstar.md" "$native_t/ov_pg_other.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap skips .git directories under ** so large .git trees do not hit the budget'
ov_git_skip_ok() { [[ "$code" == 0 && ! -s "$T/out" && ! -s "$T/err" ]]; }
expect ov_git_skip_ok

python3 -I "$CLI" overlap --cwd "$R_OV_GIT" "$native_t/ov_pg_sub_globstar.md" "$native_t/ov_pg_sub_real.md" >"$T/out" 2>"$T/err"
code=$?
label='overlap still detects real overlap alongside a large skipped .git directory'
ov_git_skip_real_hit() { [[ "$code" == 1 && ! -s "$T/out" ]] && grep -F "'sub/**/f.py'" "$T/err" | grep -Fq "'sub/real/f.py'"; }
expect ov_git_skip_real_hit

[ "$fail" -eq 0 ]
