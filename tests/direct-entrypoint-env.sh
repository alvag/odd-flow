#!/usr/bin/env bash
# Suites run directly keep the caller's plugin data variables away from python3.
set -eu
if [ "$#" -eq 0 ]; then
    printf 'usage: %s <suite-check.sh>...\n' "${0##*/}" >&2
    exit 2
fi
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp/bin" "$tmp/claude-data" "$tmp/codex-data"
# Resolved before PATH changes, so the shim never calls itself.
real_python3=$(command -v python3)
cat >"$tmp/bin/python3" <<'EOF'
#!/usr/bin/env bash
for name in CLAUDE_PLUGIN_DATA PLUGIN_DATA; do
    if [ -n "${!name+set}" ]; then
        printf '%s passed %s to python3\n' "$SHIM_SUITE" "$name" >>"$SHIM_LOG"
    fi
done
exec "$REAL_PYTHON3" "$@"
EOF
chmod +x "$tmp/bin/python3"

code=0
output=
for suite in "$@"; do
    status=0
    result=$(HOME="$tmp/home" ODD_FLOW_HOME="$tmp/odd-flow" ODD_FLOW_STATE_DIR="$tmp" \
        CLAUDE_PLUGIN_DATA="$tmp/claude-data" PLUGIN_DATA="$tmp/codex-data" \
        PATH="$tmp/bin:$PATH" REAL_PYTHON3="$real_python3" \
        SHIM_SUITE="$suite" SHIM_LOG="$tmp/log" \
        bash "$root/tests/$suite" 2>&1) || status=$?
    output+="$suite:"$'\n'"$result"$'\n'
    # Exit 77 is the suite's own skip.
    if [ "$status" -ne 0 ] && [ "$status" -ne 77 ]; then
        printf '%s failed (exit %s)\n' "$suite" "$status"
        code=1
    fi
done
if [ -s "$tmp/log" ]; then
    sort -u "$tmp/log"
    code=1
fi
for data in "$tmp/claude-data" "$tmp/codex-data"; do
    entries=$(ls -A "$data")
    if [ -n "$entries" ]; then
        printf 'a suite wrote to the caller %s:\n%s\n' "${data##*/}" "$entries"
        code=1
    fi
done
if [ "$code" -ne 0 ]; then
    # Indented so the outer runner's records stay the only ones at line start.
    printf '%s\n' "$output" | sed 's/^/    /'
fi
exit "$code"
