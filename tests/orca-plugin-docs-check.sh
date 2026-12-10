#!/usr/bin/env bash
set -eu
root=${1-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}
CDPATH= cd -- "$root"

readme=orca-plugin/README.md
worker=orca-plugin/src/worker.ts
manifest=orca-plugin/orca-plugin.json
failed=0

require_text() {
    if ! grep -qF -- "$2" "$1"; then
        printf 'FAIL %s: missing %s\n' "$1" "$2" >&2
        failed=1
    fi
}

for fragment in ' started' ' ended: ' ' (aborted)' 'switched to ' \
    'opened panel' 'could not open panel' 'could not read workspace state' \
    'could not read current mode' 'could not switch to ' 'keySource=' 'key=' \
    'Command signal was aborted.' 'Could not update odd-flow status:'; do
    require_text "$worker" "$fragment"
done

for fragment in 'odd-flow.openProfiles started' 'odd-flow.toggleMode started' \
    'ended: success' 'ended: error' '(aborted)' 'switched to ' 'opened panel (' \
    'could not open panel (' 'could not read workspace state' \
    'could not read current mode' 'could not switch to ' 'keySource=setting' \
    'keySource=detected' 'keySource=unresolved' 'key=<key>' 'key=unresolved' \
    'key=[redacted]' 'Command signal was aborted.' 'Could not update odd-flow status:' \
    'Mod+Alt+Shift+O' 'profileScript' 'pluginKey'; do
    require_text "$readme" "$fragment"
done

require_text "$readme" '| **Reset to defaults** |'
require_text "$readme" 'An agent launched with `ODD_PROFILE` or `ODD_ORCHESTRATOR_MODE` keeps using'
require_text "$readme" 'those values after a reset, even though the panel shows the file default.'
require_text "$readme" 'The ODD Flow Orca plugin requires odd-flow and does not work on its own.'
require_text "$readme" 'orca plugin install ./orca-plugin --json --approve <fingerprint>'
require_text "$readme" 'does not work in Orca 1.4.277.'
require_text "$readme" "Orca may ask for approval again when the plugin's code changes."
require_text "$readme" 'the default `onError`, `"pass"`'
require_text "$readme" 'The tokened marker requires odd-flow 0.4.0 or newer hooks.'
require_text "$readme" 'Update the ODD Flow Orca plugin and the odd-flow hooks together'
require_text "$readme" 'falls back to the Orca preamble or first-line `# Role:` rule.'
require_text "$readme" 'An older hook leaves the record to expire and be pruned.'
require_text "$readme" 'relative `ODD_FLOW_STATE_DIR`'
require_text "$readme" 'directory (not a symlink), mode `0700`, and owned by the running user.'
require_text README.md '(orca-plugin/README.md#install-from-the-github-catalog)'

require_text "$manifest" '"key": "Mod+Alt+Shift+O"'
if ! cmp -s skills/odd-flow/scripts/claude-worker-settings.json orca-plugin/claude-worker-settings.json; then
    printf 'FAIL orca-plugin/claude-worker-settings.json: differs from skills/odd-flow/scripts/claude-worker-settings.json\n' >&2
    failed=1
fi
for settings in skills/odd-flow/scripts/claude-worker-settings.json orca-plugin/claude-worker-settings.json; do
    if [ "$(tr -dc '\r' < "$settings" | wc -c)" -ne 0 ]; then
        printf 'FAIL %s: contains a carriage return\n' "$settings" >&2
        failed=1
    fi
done
# The product name "T3 Code" reads like a task id; "T3" on its own still is one.
task_ids() {
    sed -E 's/T3 Code([^[:alnum:]_]|$)/Code\1/g' | grep -nE '(^|[^[:alnum:]_])[TSL][0-9]+([^[:alnum:]_]|$)'
}
for line in 'Run T3 Code here.' "T3 Code's tool" '(T3 Code)'; do
    if task_ids <<<"$line" >/dev/null; then
        printf 'FAIL docs: product name rejected as a task identifier: %s\n' "$line" >&2
        failed=1
    fi
done
for line in 'See T3.' 'T3' 'T3 Codex' 'T3 code' 'T2 Code' 'S3 Code' 'T3 Code closes T4' 'T3 Code and T3'; do
    if ! task_ids <<<"$line" >/dev/null; then
        printf 'FAIL docs: task identifier accepted: %s\n' "$line" >&2
        failed=1
    fi
done
for doc in "$readme" README.md CHANGELOG.md; do
    if task_ids < "$doc"; then
        printf 'FAIL %s: internal task identifiers\n' "$doc" >&2
        failed=1
    fi
done

python=python3
if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
    python=python
    if ! "$python" -I -c 'import sys' >/dev/null 2>&1; then
        printf 'SKIP catalog heading and shipped-doc marker checks (no working Python on PATH)\n'
        exit "$failed"
    fi
fi

"$python" -I - "$readme" <<'PY' || failed=1
from pathlib import Path
import sys

readme = Path(sys.argv[1])
heading = "### Install from the GitHub catalog"
marker = "not-yet-verified-live"
paths = [Path("README.md"), readme, Path("CHANGELOG.md")]
paths += sorted(Path("docs").glob("*.md"))
paths += sorted(Path("skills").rglob("*.md"))
failed = False
for path in paths:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        print(f"FAIL {path}: cannot read shipped docs ({exc})", file=sys.stderr)
        failed = True
        continue
    if path == readme and heading not in lines:
        print(f"FAIL {path}: missing {heading}", file=sys.stderr)
        failed = True
    for number, line in enumerate(lines, 1):
        if marker in line:
            print(f"FAIL {path}:{number}: obsolete marker {marker}", file=sys.stderr)
            failed = True
sys.exit(failed)
PY

exit "$failed"
