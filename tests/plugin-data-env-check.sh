#!/usr/bin/env bash
# run.sh keeps the caller's plugin data directories away from every suite.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp/claude-data" "$tmp/codex-data"
cp "$root/tests/run.sh" "$tmp/run.sh"
cat >"$tmp/hooks-check.sh" <<'EOF'
set -eu
for hook in session-start prompt-submit; do
    echo '{"session_id":"probe"}' | python3 -I "$CLAUDE_PLUGIN_ROOT/scripts/$hook.py" >/dev/null
    echo '{"session_id":"probe"}' | python3 -I "$PLUGIN_ROOT/scripts/$hook.py" --runtime codex >/dev/null
done
if [ -n "${CLAUDE_PLUGIN_DATA+set}${PLUGIN_DATA+set}" ]; then
    echo 'a suite inherited CLAUDE_PLUGIN_DATA or PLUGIN_DATA'
    exit 1
fi
EOF

code=0
HOME="$tmp/home" ODD_FLOW_HOME="$tmp/odd-flow" ODD_FLOW_STATE_DIR="$tmp" \
    CLAUDE_PLUGIN_ROOT="$root" PLUGIN_ROOT="$root" \
    CLAUDE_PLUGIN_DATA="$tmp/claude-data" PLUGIN_DATA="$tmp/codex-data" \
    bash "$tmp/run.sh" || code=1
for data in "$tmp/claude-data" "$tmp/codex-data"; do
    entries=$(ls -A "$data")
    if [ -n "$entries" ]; then
        printf 'the test run wrote to the caller %s:\n%s\n' "${data##*/}" "$entries"
        code=1
    fi
done
exit "$code"
