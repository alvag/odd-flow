#!/usr/bin/env bash
set -eu
dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec bash "$dir/direct-entrypoint-env.sh" launch-guard-check.sh antigravity-windows-guard-check.sh
