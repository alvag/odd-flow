#!/usr/bin/env bash
# Cap what the main session loads: every added word costs context in each session and dilutes the other rules.
set -u -o pipefail
root=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)} || exit 1
skill="$root/skills/odd-flow"
failed=0

check() {
    local label=$1 cap=$2 words
    shift 2
    if ! words=$(wc -w "$@" | awk 'END { print $1 }'); then
        printf 'FAIL %s: cannot count every listed file\n' "$label"
        failed=1
    elif [ "$words" -gt "$cap" ]; then
        printf 'FAIL %s: %s words, cap %s\n' "$label" "$words" "$cap"
        failed=1
    else
        printf 'PASS %s: %s words, cap %s\n' "$label" "$words" "$cap"
    fi
}

always=(
    "$skill/assets/core-block-full-delegation.md"
    "$skill/SKILL.md"
    "$skill/references/mode-full-delegation.md"
    "$skill/references/odd-protocol.md"
)

check_always_sync() {
    local output
    if ! output=$(python3 -I - "$skill" "${always[@]}" 2>&1 <<'PY'
import os
import re
import sys
from pathlib import Path

skill = Path(sys.argv[1]).resolve()
actual_args = sys.argv[2:]
actual_rel = [os.path.relpath(Path(p).resolve(), skill).replace("\\", "/") for p in actual_args]
if len(actual_rel) != len(set(actual_rel)):
    print("FAIL always-read sync: duplicate entries in always list")
    sys.exit(1)

skill_md = (skill / "SKILL.md").read_text(encoding="utf-8")
rows = [line for line in skill_md.splitlines() if re.match(r"^\|\s*Any request in an active session\s*\|", line)]
if len(rows) != 1:
    print(f"FAIL always-read sync: expected 1 always-read row in SKILL.md, found {len(rows)}")
    sys.exit(1)

cols = rows[0].split("|")
if len(cols) < 4:
    print("FAIL always-read sync: malformed always-read row in SKILL.md")
    sys.exit(1)

ref_cell = cols[2]
row_paths = re.findall(r"`([^`]+)`", ref_cell)
remainder = re.sub(r"`[^`]+`", "", ref_cell)
for part in remainder.split(","):
    token = part.strip()
    if not token:
        continue
    if token == "the active mode file":
        row_paths.append("references/mode-full-delegation.md")
    else:
        print(f"FAIL always-read sync: unrecognized token in always-read row: {token!r}")
        sys.exit(1)

expected = {"SKILL.md", "assets/core-block-full-delegation.md", *row_paths}
actual = set(actual_rel)
if actual != expected:
    missing = sorted(expected - actual)
    extra = sorted(actual - expected)
    print(f"FAIL always-read sync: mismatch with SKILL.md (missing={missing}, extra={extra})")
    sys.exit(1)
PY
    ); then
        printf '%s\n' "$output"
        failed=1
    fi
}

check_always_sync
check 'always-read set' 2560 "${always[@]}"
check 'low-risk path' 5060 "${always[@]}" \
    "$skill/references/delegation.md" \
    "$skill/references/orca-dispatch.md"

exit "$failed"
