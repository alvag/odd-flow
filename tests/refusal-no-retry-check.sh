#!/usr/bin/env bash
# Pin the no-retry rule for worker refusals and content-filter stops.
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
delegation="$root/skills/odd-flow/references/delegation.md"
failed=0

fail() {
    printf 'FAIL %s\n' "$1"
    failed=1
}

need() {
    grep -qiE -- "$3" <<<"$2" || fail "$1: $3"
}

docs=$(tr -d '\r' < "$delegation") || exit 1
bounds=$(awk '/^## / { listed = ($0 == "## Correction bounds") } listed' <<<"$docs")

[ -n "$bounds" ] || fail "${delegation##*/}: missing ## Correction bounds"

rule=$(grep -iE 'refusal|content-filter' <<<"$bounds")
[ -n "$rule" ] || fail "${delegation##*/} Correction bounds: missing refusal or content-filter rule"

need "${delegation##*/} Correction bounds" "$rule" 'refusal.*content-filter'
need "${delegation##*/} Correction bounds" "$rule" 'do not retry.*same spec.*unchanged.*same agent'
need "${delegation##*/} Correction bounds" "$rule" 'change the spec'
need "${delegation##*/} Correction bounds" "$rule" 'another agent.*profile'
need "${delegation##*/} Correction bounds" "$rule" 'ask the person'

exit "$failed"
