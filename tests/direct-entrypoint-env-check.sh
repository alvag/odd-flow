#!/usr/bin/env bash
set -eu
dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec bash "$dir/direct-entrypoint-env.sh" surface-check.sh
