# Sourced by the suites that check nested-runtime session detection.
# `fake_ps <dir>` writes a `ps` stub into <dir>. The stub reports the real parent of
# the calling Python process, then one process per `|`-separated command in
# FAKE_PS_CHAIN (pids 900001, 900002, ...), nearest first. It appends a line to
# FAKE_PS_LOG on every call. Windows has no ps-based detection: check
# `fake_ps_supported` first.
fake_ps_supported=true
[[ $(python3 -I -c 'import sys; print(sys.platform)') == win32 ]] && fake_ps_supported=false
fake_ps() {
  mkdir -p "$1"
  cat >"$1/ps" <<'SH'
#!/bin/sh
[ -n "${FAKE_PS_LOG:-}" ] && echo called >>"$FAKE_PS_LOG"
caller=$(/bin/ps -o ppid= -p "$PPID" | tr -d ' ')
pid=900001
echo "$caller $pid -sh"
IFS='|'
for command in ${FAKE_PS_CHAIN:-}; do
  echo "$pid $((pid + 1)) $command"
  pid=$((pid + 1))
done
echo "$pid 1 /sbin/launchd"
SH
  chmod +x "$1/ps"
}
