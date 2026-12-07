#!/usr/bin/env bash
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
guide="$root/skills/odd-flow/references/orca-antigravity.md"
page="$root/docs/permission-prompts.md"
changelog="$root/CHANGELOG.md"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need() {
    grep -qF -- "$3" <<<"$2" || fail "$1: $3"
}

forbid() {
    grep -qF -- "$3" <<<"$2" && fail "$1: stale text: $3"
}

for file in "$guide" "$page"; do
    docs=$(cat "$file") || exit 1
    need "${file##*/}" "$docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update))"'

    if grep -qE 'command\(orca\)|command\((regex:)?orca[^"`]*\.\*' <<<"$docs"; then
        fail "${file##*/}: overbroad Orca permission rule"
    fi

    if grep -qF -- '"command(orca orchestration)"' <<<"$docs"; then
        fail "${file##*/}: bare orchestration rule allows dispatch and redirects"
    fi
done

docs=$(cat "$guide") || exit 1
need "${guide##*/}" "$docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"'
forbid "${guide##*/}" "$docs" 'is not verified'
forbid "${guide##*/}" "$docs" 'allowed a redirect'
forbid "${guide##*/}" "$docs" '--gemini_dir'
need "${guide##*/}" "$docs" 'personal account'
need "${guide##*/}" "$docs" '1.5.25'
need "${guide##*/}" "$docs" 'is verified'
need "${guide##*/}" "$docs" 'Windows'
need "${guide##*/}" "$docs" 'Replace any older Windows rule rather than keeping both'

page_docs=$(cat "$page") || exit 1
forbid "${page##*/}" "$page_docs" 'this pattern is not yet verified on one'
forbid "${page##*/}" "$page_docs" 'neither rule is probed with them yet'
forbid "${page##*/}" "$page_docs" 'was not probed with'
forbid "${page##*/}" "$page_docs" 'is not yet probed with'
forbid "${page##*/}" "$page_docs" 'allowed a redirect'
forbid "${page##*/}" "$page_docs" '--gemini_dir'
need "${page##*/}" "$page_docs" '"command(regex:orca orchestration (brief|send|check|ask|reply|task-update) [^;&|`$<>()\\r\\n]*)"'
need "${page##*/}" "$page_docs" '--mode plan'
need "${page##*/}" "$page_docs" '--mode accept-edits'
need "${page##*/}" "$page_docs" 'personal account'
need "${page##*/}" "$page_docs" '1.5.25'
need "${page##*/}" "$page_docs" 'Windows 11'

safety_section=$(awk '
    { sub(/\r$/, "") }
    $0 == "## Testing permission settings safely" { in_sec = 1; print; next }
    in_sec && /^## / { exit }
    in_sec { print }
' "$page") || exit 1
need "${page##*/} safety section" "$safety_section" '--settings'
need "${page##*/} safety section" "$safety_section" 'ODD_FLOW_DISABLE=1'

personal_bullet=$(grep -F -- 'For personal-account Antigravity' <<<"$safety_section" || true)
need "${page##*/} personal-account bullet" "$personal_bullet" '--settings'
need "${page##*/} personal-account bullet" "$personal_bullet" 'ODD_FLOW_DISABLE=1'
need "${page##*/} personal-account bullet" "$personal_bullet" 'replaces your `ask` and `deny` lists for that run'

python3 - "$page" "$changelog" <<'PY' || failed=1
from pathlib import Path
import re
import sys

bad = False
for path_str in sys.argv[1:]:
    path = Path(path_str)
    in_fence = False
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence or "[^;&|" not in line:
            continue
        i = 0
        n = len(line)
        spans = []
        unclosed = False
        while i < n:
            if line[i] == "`":
                j = i
                while j < n and line[j] == "`":
                    j += 1
                delim_len = j - i
                close = line.find("`" * delim_len, j)
                while close != -1:
                    after = close + delim_len
                    before_ok = close == 0 or line[close - 1] != "`"
                    after_ok = after == n or line[after] != "`"
                    if before_ok and after_ok:
                        break
                    close = line.find("`" * delim_len, after)
                if close == -1:
                    print(f"FAIL {path.name}:{lineno}: unclosed backtick span on [^;&| line")
                    bad = True
                    unclosed = True
                    break
                spans.append((j, close, delim_len, line[j:close]))
                i = close + delim_len
            else:
                i += 1
        if unclosed:
            continue
        for match in re.finditer(r"\[\^;&\|", line):
            pos = match.start()
            if not any(start <= pos < end and delim_len >= 2 and "]" in content for start, end, delim_len, content in spans):
                print(f"FAIL {path.name}:{lineno}: broken inline code span around [^;&|")
                bad = True
                break
if bad:
    sys.exit(1)
PY

exit "$failed"
