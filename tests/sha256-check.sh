#!/usr/bin/env bash
# Behavioral checks for tests/sha256.sh with stubbed hash tools first on PATH.
set -u
helper="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/sha256.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT
mkdir "$T/bin"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
fail=0
expect() { # name, expected output, expected exit
  local out ec
  out=$(PATH="$T/bin:$PATH" bash -c '. "$1"; printf x | sha256' consumer "$helper" 2>&1); ec=$?
  if [[ "$out" == "$2" && "$ec" == "$3" ]]; then echo "PASS $1"
  else fail=1; echo "FAIL $1"; echo "  want exit $3: $2"; echo "  got  exit $ec: $out"; fi
}

stub shasum 'exit 127'
stub sha256sum 'echo "stubbed-digest  -"'
expect "falls back to sha256sum when shasum cannot run" "stubbed-digest" 0

stub sha256sum 'exit 127'
expect "fails with a diagnostic when neither tool runs" "FAIL consumer: neither shasum nor sha256sum found" 1

exit "$fail"
