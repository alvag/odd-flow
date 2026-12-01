# Sourced by the suites that hash files: `sha256` prints the hex digest of stdin.
# Each tool is run, not only looked up: one found on PATH can still fail to start.
if shasum -a 256 </dev/null >/dev/null 2>&1; then sha256_cmd=(shasum -a 256)
elif sha256sum </dev/null >/dev/null 2>&1; then sha256_cmd=(sha256sum)
else
  suite=${0##*/}
  echo "FAIL ${suite%.sh}: neither shasum nor sha256sum found"
  exit 1
fi
sha256() { "${sha256_cmd[@]}" | cut -d' ' -f1; }
