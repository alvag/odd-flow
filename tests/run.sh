#!/usr/bin/env bash

suite_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
shopt -s nullglob
# An inherited value can name another plugin's real data directory.
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA

passed=0
failed=0
skipped=0
for suite in "$suite_dir"/*-check.sh; do
    if bash "$suite"; then
        printf 'PASS %s (exit 0)\n' "${suite##*/}"
        passed=$((passed + 1))
    else
        code=$?
        if [ "$code" -eq 77 ]; then
            printf 'SKIP %s (exit 77)\n' "${suite##*/}"
            skipped=$((skipped + 1))
        else
            printf 'FAIL %s (exit %s)\n' "${suite##*/}" "$code"
            failed=$((failed + 1))
        fi
    fi
done

printf 'Summary: %s passed, %s failed, %s skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ]
