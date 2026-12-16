#!/usr/bin/env bash
# Exercise skills/odd-flow/scripts/status.py against throwaway repos and shared fixtures.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CLI="$ROOT/skills/odd-flow/scripts/status.py"
FIXTURES="$ROOT/tests/fixtures/feature-docs"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
echo "Scratch: $T"
fail=0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$T"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

g() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }

write_file() {
  mkdir -p "$(dirname -- "$1")"
  printf '%s\n' "$2" >"$1"
}

commit() {
  local repo=$1 msg=$2
  g "$repo" add -A && g "$repo" commit -q -m "$msg" || exit 1
}

candidate() {
  local repo=$1 tree
  shift
  GIT_INDEX_FILE="$T/index" g "$repo" read-tree HEAD &&
    GIT_INDEX_FILE="$T/index" g "$repo" add -- "$@" &&
    tree=$(GIT_INDEX_FILE="$T/index" g "$repo" write-tree) &&
    g "$repo" commit-tree "$tree" -p HEAD -m candidate
}

run() {
  local dir=$1
  shift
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

# 1. Usage errors
mkdir -p "$T/empty"
label='unknown flag exits 2 with odd-flow error on stderr'
run "$T/empty" --nope
rejects() { [[ "$code" == 2 && ! -s "$T/out" && "$(cat "$T/err")" == "odd-flow: "?* ]]; }
report rejects

label='unexpected positional argument exits 2'
run "$T/empty" extra
report rejects

# 2. Outside Git: no odd/tasks
label='outside Git without odd/tasks exits 0 and reports unavailable git'
run "$T/empty" --json
check_outside_empty() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$T/empty" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert Path(data["root"]).resolve() == Path(sys.argv[2]).resolve(), data["root"]
assert data["git"] == {"repository": False, "branch": None, "dirty": None}, data["git"]
assert data["features"] == [], data["features"]
assert data["unparsed"] == [], data["unparsed"]
PY
}
report check_outside_empty

label='outside Git text output without odd/tasks exits 0'
run "$T/empty"
check_outside_empty_text() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    grep -qxF 'Git: unavailable (not a Git repository)' "$T/stdout" &&
    grep -qxF 'No feature documents found in odd/tasks/.' "$T/stdout"
}
report check_outside_empty_text

# 3. Outside Git: with feature doc and candidates
mkdir -p "$T/nogit/odd/tasks"
cat >"$T/nogit/odd/tasks/a.md" <<'MD'
# Outside Git feature

Objective: test without git. Branch: `feat/nogit`.
Profile: `none`.
Candidates: `abc1234`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | Do thing | pending |
MD
label='outside Git parses feature docs and marks git facts unavailable and candidates skipped'
run "$T/nogit" --json
check_nogit_doc() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"] == {"repository": False, "branch": None, "dirty": None}, data["git"]
assert len(data["features"]) == 1, data["features"]
f = data["features"][0]
assert f["path"] == "odd/tasks/a.md", f
assert f["profile"] == "none", f
assert f["branch_exists"] is None and f["checked_out"] is None, f
assert f["tasks"] == [{"id": "T1", "work": "Do thing", "status": "pending", "route": None}], f["tasks"]
assert f["first_unfinished"] == f["tasks"][0], f
assert f["candidates"] == ["abc1234"], f
assert f["verify_delta"]["status"] == "skipped" and f["verify_delta"]["reason"], f["verify_delta"]
PY
}
report check_nogit_doc

# 4. Git repo without odd/tasks
git init -q "$T/no-docs" || exit 1
write_file "$T/no-docs/app.py" "base"
commit "$T/no-docs" "base"
label='Git repo without odd/tasks exits 0 with empty features'
run "$T/no-docs" --json
check_git_no_docs() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["repository"] is True and isinstance(data["git"]["branch"], str), data["git"]
assert data["git"]["dirty"] is False, data["git"]
assert data["features"] == [] and data["unparsed"] == [], data
PY
}
report check_git_no_docs

# 5. Shared parsing fixtures alignment
git init -q "$T/fixtures-repo" || exit 1
write_file "$T/fixtures-repo/README" "init"
commit "$T/fixtures-repo" "init"
mkdir -p "$T/fixtures-repo/odd/tasks"
cp "$FIXTURES"/*.md "$T/fixtures-repo/odd/tasks/"
label='shared feature-doc fixtures match expected.json'
run "$T/fixtures-repo" --json
check_fixtures() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$FIXTURES/expected.json" <<'PY'
import json, sys
from pathlib import Path

actual = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))

by_path = {f["path"]: f for f in actual["features"]}
unparsed = set(actual["unparsed"])

for name, exp in expected.items():
    rel = f"odd/tasks/{name}"
    if exp is None:
        assert rel in unparsed, f"{rel} missing from unparsed: {unparsed}"
        assert rel not in by_path, f"{rel} unexpectedly parsed"
    else:
        assert rel in by_path, f"{rel} missing from features: {list(by_path)}"
        assert rel not in unparsed, f"{rel} unexpectedly in unparsed"
        got = by_path[rel]
        projected = {
            "title": got["title"],
            "branch": got["branch"],
            "tasks": [{"id": t["id"], "work": t["work"], "status": t["status"]} for t in got["tasks"]],
        }
        assert projected == exp, f"{rel}: got {projected!r}, expected {exp!r}"
PY
}
report check_fixtures

# 6. Branch facts, profile, route, first_unfinished, clean/dirty, detached, candidates
git init -q "$T/repo" || exit 1
g "$T/repo" checkout -q -b main || exit 1
write_file "$T/repo/app.py" "v1"
commit "$T/repo" "base"

g "$T/repo" checkout -q -b feat/active || exit 1
write_file "$T/repo/app.py" "v2"
cand_ok=$(candidate "$T/repo" app.py) || exit 1
commit "$T/repo" "feat active change"

g "$T/repo" checkout -q -b feat/other || exit 1
write_file "$T/repo/other.py" "o1"
commit "$T/repo" "other branch work"

g "$T/repo" checkout -q feat/active || exit 1
mkdir -p "$T/repo/sub" "$T/repo/odd/tasks"

cat >"$T/repo/odd/tasks/01-active.md" <<MD
# Active feature

Objective: active work. Branch: \`feat/active\`.
Profile: \`antigravity-claude-gpt\`.
Candidates: \`$cand_ok\`.

## Tasks

| ID | Work | Route | Status |
|---|---|---|---|
| T1 | Already done | orca:write | done |
| T2 | Dropped step | | dropped |
| T3 | Next task here | orca:verify | in_progress |
| T4 | Later task | orca:review | pending |
MD

cat >"$T/repo/odd/tasks/02-other.md" <<MD
# Other branch feature

Objective: not checked out. Branch: \`feat/other\`.
Candidates: \`$cand_ok\`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | All done | done |
| T2 | Dropped too | dropped |
MD

cat >"$T/repo/odd/tasks/03-missing.md" <<'MD'
# Missing branch feature

Branch: `feat/does-not-exist`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | Needs branch | pending |
MD

cat >"$T/repo/odd/tasks/04-broken.md" <<'MD'
# Broken feature without branch
MD

label='JSON output from subdirectory reports branch facts, profile, route, first_unfinished, clean outside odd/tasks, and verified candidates'
run "$T/repo/sub" --json
check_main_json() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$T/repo" "$cand_ok" <<'PY'
import json, sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
repo = Path(sys.argv[2]).resolve()
cand = sys.argv[3]
assert Path(data["root"]).resolve() == repo, data["root"]
assert data["git"] == {"repository": True, "branch": "feat/active", "dirty": False}, data["git"]
assert data["unparsed"] == ["odd/tasks/04-broken.md"], data["unparsed"]

features = {f["path"]: f for f in data["features"]}
assert list(features) == ["odd/tasks/01-active.md", "odd/tasks/02-other.md", "odd/tasks/03-missing.md"]

f1 = features["odd/tasks/01-active.md"]
assert f1["title"] == "Active feature"
assert f1["branch"] == "feat/active"
assert f1["profile"] == "antigravity-claude-gpt"
assert f1["branch_exists"] is True and f1["checked_out"] is True
assert f1["tasks"] == [
    {"id": "T1", "work": "Already done", "status": "done", "route": "orca:write"},
    {"id": "T2", "work": "Dropped step", "status": "dropped", "route": None},
    {"id": "T3", "work": "Next task here", "status": "in_progress", "route": "orca:verify"},
    {"id": "T4", "work": "Later task", "status": "pending", "route": "orca:review"},
]
assert f1["first_unfinished"] == f1["tasks"][2]
assert f1["candidates"] == [cand]
assert f1["verify_delta"] == {"status": "verified", "commits": [], "paths": [], "reason": None}

f2 = features["odd/tasks/02-other.md"]
assert f2["profile"] is None
assert f2["branch_exists"] is True and f2["checked_out"] is False
assert f2["first_unfinished"] is None
assert f2["verify_delta"]["status"] == "skipped" and f2["verify_delta"]["reason"]

f3 = features["odd/tasks/03-missing.md"]
assert f3["branch_exists"] is False and f3["checked_out"] is False
assert f3["verify_delta"] == {"status": "none", "commits": [], "paths": [], "reason": None}
PY
}
report check_main_json

label='text output includes path, title, branch facts, profile, tasks with route, highlighted first unfinished task, verify_delta, and unparsed'
run "$T/repo/sub"
check_main_text() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    grep -qxF 'Git: branch feat/active (clean)' "$T/stdout" &&
    grep -qxF 'odd/tasks/01-active.md: Active feature' "$T/stdout" &&
    grep -qxF '  Branch: feat/active [exists, checked out]' "$T/stdout" &&
    grep -qxF '  Profile: antigravity-claude-gpt' "$T/stdout" &&
    grep -qxF '  > T3 [in_progress] (orca:verify) Next task here' "$T/stdout" &&
    grep -qxF '  Next: T3 [in_progress] (orca:verify) Next task here' "$T/stdout" &&
    grep -qxF "  Candidates: $cand_ok -> verified" "$T/stdout" &&
    grep -qxF '  Branch: feat/other [exists, not checked out]' "$T/stdout" &&
    grep -qxF "  Candidates: $cand_ok -> skipped (branch is not checked out)" "$T/stdout" &&
    grep -qxF '  Branch: feat/does-not-exist [missing]' "$T/stdout" &&
    grep -qxF '  odd/tasks/04-broken.md' "$T/stdout"
}
report check_main_text

# Commit the odd/tasks docs so tree becomes clean, then test clean vs modified vs unverified vs invalid candidate
commit "$T/repo" "track docs for clean tree test"

label='clean tree reports dirty: false'
run "$T/repo" --json
check_clean() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["dirty"] is False, data["git"]
PY
}
report check_clean

# Unverified commit on checked-out branch
write_file "$T/repo/extra.py" "unverified work"
commit "$T/repo" "unverified commit"
unv_sha=$(g "$T/repo" rev-parse --short HEAD)

label='unverified candidate still exits 0 and lists unverified commits and paths'
run "$T/repo" --json
check_unverified() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$unv_sha" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
vd = data["features"][0]["verify_delta"]
assert vd["status"] == "unverified", vd
assert any(c.startswith(sys.argv[2]) for c in vd["commits"]), vd
assert "extra.py" in vd["paths"], vd
PY
}
report check_unverified

# Invalid candidate reported as error while CLI exits 0
cat >"$T/repo/odd/tasks/01-active.md" <<'MD'
# Active feature

Objective: active work. Branch: `feat/active`.
Profile: `antigravity-claude-gpt`.
Candidates: `0123456789012345678901234567890123456789`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | Next | pending |
MD
label='invalid candidate reports verify_delta error with reason and exits 0; edit inside odd/tasks keeps dirty: false'
run "$T/repo" --json
check_invalid_cand() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["dirty"] is False, data["git"]
vd = data["features"][0]["verify_delta"]
assert vd["status"] == "error", vd
assert "odd-flow:" in (vd["reason"] or "") or "not a commit" in (vd["reason"] or ""), vd
PY
}
report check_invalid_cand

# Clean repo with untracked odd/tasks/*.md vs untracked file outside odd/tasks/
git init -q "$T/dirty-scope" || exit 1
write_file "$T/dirty-scope/app.py" "base"
commit "$T/dirty-scope" "base"
write_file "$T/dirty-scope/odd/tasks/new.md" "# Feature
Branch: \`main\`.
## Tasks
| ID | Work | Status |
|---|---|---|
| T1 | Work | pending |"
label='clean repo with only untracked odd/tasks/*.md reports dirty: false'
run "$T/dirty-scope" --json
check_untracked_tasks_clean() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["dirty"] is False, data["git"]
PY
}
report check_untracked_tasks_clean

write_file "$T/dirty-scope/outside.txt" "untracked outside odd/tasks"
label='same repo plus untracked file outside odd/tasks/ reports dirty: true'
run "$T/dirty-scope" --json
check_untracked_outside_dirty() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["dirty"] is True, data["git"]
PY
}
report check_untracked_outside_dirty

write_file "$T/repo/extra.py" "modified outside odd/tasks"
label='modified tracked file outside odd/tasks/ marks dirty: true'
run "$T/repo" --json
check_modified_dirty() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"]["dirty"] is True, data["git"]
PY
}
report check_modified_dirty

# Detached HEAD
g "$T/repo" checkout -q --detach HEAD || exit 1
label='detached HEAD sets git.branch to null and checked_out to false'
run "$T/repo" --json
check_detached() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"] == {"repository": True, "branch": None, "dirty": True}, data["git"]
for f in data["features"]:
    assert f["checked_out"] is False, f
assert data["features"][0]["verify_delta"]["status"] == "skipped", data["features"][0]["verify_delta"]
PY
}
report check_detached

# 7. Read-only proof: .git/index bytes + mtime, refs, HEAD, config, working tree untouched
g "$T/repo" checkout -q feat/active || exit 1
write_file "$T/repo/untracked.txt" "keep me"
# Touch index with known content and verify status (text & json) leaves everything identical
snapshot_state() {
  python3 -I - "$T/repo" "$1" <<'PY'
import hashlib, json, subprocess, sys
from pathlib import Path

repo = Path(sys.argv[1])
index_path = repo / ".git/index"
idx_stat = index_path.stat()
head_bytes = (repo / ".git/HEAD").read_bytes()
refs = subprocess.check_output(["git", "-C", str(repo), "for-each-ref", "--format=%(refname) %(objectname)"]).decode()
status = subprocess.check_output(["git", "-C", str(repo), "--no-optional-locks", "status", "--porcelain"]).decode()
config = subprocess.check_output(["git", "-C", str(repo), "config", "--list", "--local"]).decode()
wt = {}
for p in sorted(repo.rglob("*")):
    if ".git" in p.parts or not p.is_file():
        continue
    st = p.stat()
    wt[str(p.relative_to(repo))] = [hashlib.sha256(p.read_bytes()).hexdigest(), st.st_mtime_ns]

snap = {
    "index_sha256": hashlib.sha256(index_path.read_bytes()).hexdigest(),
    "index_mtime_ns": idx_stat.st_mtime_ns,
    "head_sha256": hashlib.sha256(head_bytes).hexdigest(),
    "refs": refs,
    "status": status,
    "config": config,
    "worktree": wt,
}
Path(sys.argv[2]).write_text(json.dumps(snap, sort_keys=True), encoding="utf-8")
PY
}

snapshot_state "$T/snap_before.json"
run "$T/repo"
ro_text_ok=0
[[ "$code" == 0 && ! -s "$T/err" ]] && ro_text_ok=1
run "$T/repo" --json
ro_json_ok=0
[[ "$code" == 0 && ! -s "$T/err" ]] && ro_json_ok=1
snapshot_state "$T/snap_after.json"

label='running status (text and json) in a dirty repo with candidates leaves index, refs, HEAD, config, and worktree untouched'
check_readonly() {
  [[ "$ro_text_ok" == 1 && "$ro_json_ok" == 1 ]] && cmp -s "$T/snap_before.json" "$T/snap_after.json"
}
report check_readonly

# Flag-like candidate token (`--help`) and Candidates: below header
cat >"$T/repo/odd/tasks/01-active.md" <<'MD'
# Active feature

Objective: flag candidate. Branch: `feat/active`.
Candidates: `--help`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | Next | pending |
MD
cat >"$T/repo/odd/tasks/05-below-header.md" <<'MD'
# Below header candidates

Branch: `feat/active`.

## Notes

Candidates: `0123456789012345678901234567890123456789`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | Work | pending |
MD
label='flag-like candidate token reports error and Candidates below header are ignored'
run "$T/repo" --json
check_cand_edge_cases() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
by_path = {f["path"]: f for f in data["features"]}
f1 = by_path["odd/tasks/01-active.md"]
assert f1["candidates"] == ["--help"], f1
assert f1["verify_delta"]["status"] == "error", f1["verify_delta"]
f5 = by_path["odd/tasks/05-below-header.md"]
assert f5["candidates"] == [], f5
assert f5["verify_delta"] == {"status": "none", "commits": [], "paths": [], "reason": None}, f5["verify_delta"]
PY
}
report check_cand_edge_cases

# 8. Read-only proof with a stale index: a plain `git status` would refresh and rewrite .git/index here.
stale_file=$(g "$T/repo" ls-files | head -n 1)
python3 -I -c 'import os, sys, time; t = time.time() + 120; os.utime(sys.argv[1], (t, t))' "$T/repo/$stale_file" || exit 1
snapshot_state "$T/snap_stale_before.json"
run "$T/repo"
stale_text_ok=0
[[ "$code" == 0 && ! -s "$T/err" ]] && stale_text_ok=1
run "$T/repo" --json
stale_json_ok=0
[[ "$code" == 0 && ! -s "$T/err" ]] && stale_json_ok=1
snapshot_state "$T/snap_stale_after.json"

label='running status with stale index stat data does not refresh or rewrite .git/index'
check_stale_readonly() {
  [[ "$stale_text_ok" == 1 && "$stale_json_ok" == 1 ]] && cmp -s "$T/snap_stale_before.json" "$T/snap_stale_after.json"
}
report check_stale_readonly

# 9. Corrupt .git/index: root discovery succeeds, git status fails -> dirty: null in JSON and "unknown" in text
git init -q "$T/corrupt-index" || exit 1
g "$T/corrupt-index" checkout -q -b feat/corrupt || exit 1
write_file "$T/corrupt-index/app.py" "base"
commit "$T/corrupt-index" "base"
printf 'not-an-index' >"$T/corrupt-index/.git/index"
label='corrupt index reports dirty: null in JSON'
run "$T/corrupt-index" --json
check_dirty_unknown_json() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert data["git"] == {"repository": True, "branch": "feat/corrupt", "dirty": None}, data["git"]
PY
}
report check_dirty_unknown_json

label='corrupt index prints unknown in text output'
run "$T/corrupt-index"
check_dirty_unknown_text() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    grep -qxF 'Git: branch feat/corrupt (unknown)' "$T/stdout"
}
report check_dirty_unknown_text

# 10. Candidate order: two candidates modifying the same file verify only oldest-first
git init -q "$T/cand-order" || exit 1
g "$T/cand-order" checkout -q -b feat/order || exit 1
write_file "$T/cand-order/same.py" "v0"
commit "$T/cand-order" "base"
write_file "$T/cand-order/same.py" "v1"
ord_c1=$(candidate "$T/cand-order" same.py) || exit 1
commit "$T/cand-order" "c1"
write_file "$T/cand-order/same.py" "v2"
ord_c2=$(candidate "$T/cand-order" same.py) || exit 1
commit "$T/cand-order" "c2"

write_file "$T/cand-order/odd/tasks/order.md" "# Candidate order

Branch: \`feat/order\`.
Candidates: \`$ord_c1\` \`$ord_c2\`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | First | done |
| T2 | Second | done |"
label='two same-file candidates in oldest-first order verify and keep JSON order'
run "$T/cand-order" --json
check_order_forward() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$ord_c1" "$ord_c2" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
f = data["features"][0]
assert f["candidates"] == [sys.argv[2], sys.argv[3]], f["candidates"]
assert f["verify_delta"]["status"] == "verified", f["verify_delta"]
PY
}
report check_order_forward

write_file "$T/cand-order/odd/tasks/order.md" "# Candidate order

Branch: \`feat/order\`.
Candidates: \`$ord_c2\` \`$ord_c1\`.

## Tasks

| ID | Work | Status |
|---|---|---|
| T1 | First | done |
| T2 | Second | done |"
label='two same-file candidates in reversed order report unverified'
run "$T/cand-order" --json
check_order_reversed() {
  [[ "$code" == 0 && ! -s "$T/err" ]] &&
    python3 -I - "$T/stdout" "$ord_c2" "$ord_c1" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
f = data["features"][0]
assert f["candidates"] == [sys.argv[2], sys.argv[3]], f["candidates"]
assert f["verify_delta"]["status"] == "unverified", f["verify_delta"]
assert "same.py" in f["verify_delta"]["paths"], f["verify_delta"]
PY
}
report check_order_reversed

[[ "$fail" == 0 ]]
