#!/usr/bin/env bash
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

cp "$root/tests/run.sh" "$tmp/run.sh"
printf 'exit 0\n' >"$tmp/pass-check.sh"
printf 'exit 77\n' >"$tmp/skip-check.sh"
printf 'exit 78\n' >"$tmp/fail-check.sh"

# expect <exit code> <output>
expect() {
    code=0
    out=$(bash "$tmp/run.sh") || code=$?
    if [ "$code" -ne "$1" ] || [ "$out" != "$2" ]; then
        printf 'expected exit %s:\n%s\ngot exit %s:\n%s\n' "$1" "$2" "$code" "$out"
        exit 1
    fi
}

expect 1 'FAIL fail-check.sh (exit 78)
PASS pass-check.sh (exit 0)
SKIP skip-check.sh (exit 77)
Summary: 1 passed, 1 failed, 1 skipped'

rm -- "$tmp/fail-check.sh"
expect 0 'PASS pass-check.sh (exit 0)
SKIP skip-check.sh (exit 77)
Summary: 1 passed, 0 failed, 1 skipped'
