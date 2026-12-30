#!/usr/bin/env bash
set -u

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
raw_tmp=$(mktemp -d "${TMPDIR:-/tmp}/rpc.XXXXXX") || exit 1
if ! tmp=$(CDPATH= cd -- "$raw_tmp" && pwd) || [ -z "$tmp" ]; then
    rm -rf -- "$raw_tmp" 2>/dev/null || true
    exit 1
fi
pid_dir="$tmp/pids"
mkdir -p "$pid_dir" || exit 1
test_bash=${BASH:-bash}

cleanup() {
    local code=$?
    local f p
    # Reap fixture processes left behind if a signal test fails early.
    for f in "$pid_dir"/*; do
        [ -f "$f" ] || continue
        p=$(cat "$f" 2>/dev/null || true)
        case $p in
            '' | *[!0-9]*) continue ;;
        esac
        kill -KILL -- "-$p" 2>/dev/null || true
        kill -KILL "$p" 2>/dev/null || true
    done
    rm -rf -- "$tmp" 2>/dev/null || true
    return "$code"
}
trap cleanup EXIT

failures=0
fail() {
    printf 'FAIL %s\n' "$1" >&2
    failures=$((failures + 1))
}

wait_for_file() {
    local path=$1 ticks=${2:-100} i=0
    while [ ! -s "$path" ] && [ ! -e "$path" ]; do
        i=$((i + 1))
        if [ "$i" -ge "$ticks" ]; then
            return 1
        fi
        sleep 0.05
    done
    return 0
}

wait_dead() {
    local pid=$1 ticks=${2:-60} i=0
    while kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge "$ticks" ]; then
            return 1
        fi
        sleep 0.05
    done
    return 0
}

is_windows() {
    case $(uname -s 2>/dev/null || true) in
        MINGW* | MSYS* | CYGWIN*) return 0 ;;
        *) return 1 ;;
    esac
}

find_python() {
    if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import sys' >/dev/null 2>&1; then
        printf 'python3\n'
        return 0
    fi
    if command -v python >/dev/null 2>&1 && python -I -c 'import sys' >/dev/null 2>&1; then
        printf 'python\n'
        return 0
    fi
    return 1
}

new_case() {
    local dir="$tmp/$1"
    mkdir -p "$dir" || exit 1
    cp "$root/tests/run.sh" "$dir/run.sh" || exit 1
    printf '%s\n' "$dir"
}

check_empty_dir() {
    local dir=$1 label=$2 entries
    entries=$(ls -A "$dir" 2>/dev/null || true)
    if [ -n "$entries" ]; then
        fail "$label: leftover entries in $dir: $entries"
    fi
}

# 1. Zero suites summary.
test_empty_suites() {
    local d out code=0
    d=$(new_case empty)
    out=$("$test_bash" "$d/run.sh" 2>&1) || code=$?
    if [ "$code" -ne 0 ] || [ "$out" != "Summary: 0 passed, 0 failed, 0 skipped" ]; then
        fail "empty suites: expected exit 0 and zero summary, got exit $code: $out"
    fi
}

# 2. Accounting and byte-identical stdout at -j 1 and -j 4.
test_accounting_and_identical_stdout() {
    local d out1 out4 c1=0 c4=0
    d=$(new_case acct)
    printf 'printf "alpha\\n"; exit 0\n' >"$d/alpha-check.sh"
    printf 'printf "beta\\n"; exit 78\n' >"$d/beta-check.sh"
    printf 'printf "gamma\\n"; exit 77\n' >"$d/gamma-check.sh"
    local expected='alpha
PASS alpha-check.sh (exit 0)
beta
FAIL beta-check.sh (exit 78)
gamma
SKIP gamma-check.sh (exit 77)
Summary: 1 passed, 1 failed, 1 skipped'

    out1=$("$test_bash" "$d/run.sh" -j 1 2>&1) || c1=$?
    out4=$("$test_bash" "$d/run.sh" -j 4 2>&1) || c4=$?
    if [ "$c1" -ne 1 ] || [ "$out1" != "$expected" ]; then
        fail "accounting -j 1: got exit $c1 output: [$out1]"
    fi
    if [ "$c4" -ne 1 ] || [ "$out4" != "$expected" ]; then
        fail "accounting -j 4: got exit $c4 output: [$out4]"
    fi
    if [ "$out1" != "$out4" ]; then
        fail "stdout differs between -j 1 and -j 4"
    fi
}

# 3. Overlap at -j 2 and max concurrency bound.
test_parallel_overlap_and_limit() {
    local d sync active maxfile out code=0 max_seen
    d=$(new_case overlap)
    sync="$d/sync"
    active="$d/active"
    maxfile="$d/max"
    mkdir -p "$sync" "$active"
    printf '0\n' >"$maxfile"

    cat >"$d/a-check.sh" <<EOF
lock="$d/lock"
touch "$active/a"
while ! mkdir "\$lock" 2>/dev/null; do sleep 0.01; done
cur=\$(ls -1 "$active" | wc -l | tr -d ' ')
prev=\$(cat "$maxfile")
[ "\$cur" -gt "\$prev" ] && printf '%s\n' "\$cur" >"$maxfile"
rmdir "\$lock"
: >"$sync/a"
i=0
while [ ! -e "$sync/b" ]; do
    i=\$((i + 1))
    [ "\$i" -ge 80 ] && { rm -f "$active/a"; exit 2; }
    sleep 0.05
done
sleep 0.1
rm -f "$active/a"
exit 0
EOF
    cat >"$d/b-check.sh" <<EOF
lock="$d/lock"
touch "$active/b"
while ! mkdir "\$lock" 2>/dev/null; do sleep 0.01; done
cur=\$(ls -1 "$active" | wc -l | tr -d ' ')
prev=\$(cat "$maxfile")
[ "\$cur" -gt "\$prev" ] && printf '%s\n' "\$cur" >"$maxfile"
rmdir "\$lock"
: >"$sync/b"
i=0
while [ ! -e "$sync/a" ]; do
    i=\$((i + 1))
    [ "\$i" -ge 80 ] && { rm -f "$active/b"; exit 2; }
    sleep 0.05
done
sleep 0.1
rm -f "$active/b"
exit 0
EOF
    for name in c d; do
        cat >"$d/$name-check.sh" <<EOF
lock="$d/lock"
touch "$active/$name"
while ! mkdir "\$lock" 2>/dev/null; do sleep 0.01; done
cur=\$(ls -1 "$active" | wc -l | tr -d ' ')
prev=\$(cat "$maxfile")
[ "\$cur" -gt "\$prev" ] && printf '%s\n' "\$cur" >"$maxfile"
rmdir "\$lock"
sleep 0.15
rm -f "$active/$name"
exit 0
EOF
    done

    out=$("$test_bash" "$d/run.sh" -j 2 2>&1) || code=$?
    max_seen=$(cat "$maxfile" 2>/dev/null || echo 0)
    if [ "$code" -ne 0 ]; then
        fail "overlap -j 2: expected exit 0, got $code: $out"
    elif [ "$max_seen" -ne 2 ]; then
        fail "overlap -j 2: expected max concurrency 2, got $max_seen"
    fi
}

# 4. Non-interleaved stdout and stderr when suites finish out of name order.
test_non_interleaved_output() {
    local d sync out code=0
    d=$(new_case order)
    sync="$d/sync"
    mkdir -p "$sync"

    cat >"$d/a-check.sh" <<EOF
printf 'a-out-1\\n'
printf 'a-err-1\\n' >&2
i=0
while [ ! -e "$sync/b-done" ]; do
    i=\$((i + 1))
    [ "\$i" -ge 80 ] && exit 2
    sleep 0.05
done
printf 'a-out-2\\n'
printf 'a-err-2\\n' >&2
EOF
    cat >"$d/b-check.sh" <<EOF
printf 'b-out-1\\n'
printf 'b-err-1\\n' >&2
: >"$sync/b-done"
EOF

    local expected='a-out-1
a-err-1
a-out-2
a-err-2
PASS a-check.sh (exit 0)
b-out-1
b-err-1
PASS b-check.sh (exit 0)
Summary: 2 passed, 0 failed, 0 skipped'

    out=$("$test_bash" "$d/run.sh" -j 2 2>/dev/null) || code=$?
    if [ "$code" -ne 0 ] || [ "$out" != "$expected" ]; then
        fail "non-interleaved output: got exit $code stdout: [$out]"
    fi
}

# 5. Isolation, trailing slash TMPDIR without //, unset env vars, cleanup on pass and fail.
test_isolation_and_cleanup() {
    local d rtmp rec out code=0 t1 t2
    d=$(new_case iso)
    rtmp="$d/rtmp"
    rec="$d/rec"
    mkdir -p "$rtmp" "$rec"

    for name in one two; do
        cat >"$d/$name-check.sh" <<EOF
printf 'TMPDIR=%s\nTMP=%s\nTEMP=%s\n' "\${TMPDIR-<unset>}" "\${TMP-<unset>}" "\${TEMP-<unset>}" >"$rec/$name"
for v in CLAUDE_PLUGIN_DATA PLUGIN_DATA PI_CODING_AGENT ODD_FLOW_DISABLE ODD_FLOW_TEST_JOBS; do
    if env | grep -q "^\$v="; then
        printf 'LEAK=%s\n' "\$v" >>"$rec/$name"
    fi
done
[ -d "\$TMPDIR" ] || printf 'NOTDIR=%s\n' "\$TMPDIR" >>"$rec/$name"
: >"\$TMPDIR/probe"
exit 0
EOF
    done

    out=$(TMPDIR="$rtmp/" \
        CLAUDE_PLUGIN_DATA="$d/cp" PLUGIN_DATA="$d/pd" \
        PI_CODING_AGENT=true ODD_FLOW_DISABLE=1 ODD_FLOW_TEST_JOBS=4 \
        "$test_bash" "$d/run.sh" -j 2 2>&1) || code=$?
    if [ "$code" -ne 0 ]; then
        fail "isolation pass: exit $code: $out"
    else
        t1=$(sed -n 's/^TMPDIR=//p' "$rec/one")
        t2=$(sed -n 's/^TMPDIR=//p' "$rec/two")
        if [ -z "$t1" ] || [ -z "$t2" ] || [ "$t1" = "$t2" ]; then
            fail "isolation: expected distinct TMPDIR values, got [$t1] and [$t2]"
        fi
        for name in one two; do
            local td tm tp
            td=$(sed -n 's/^TMPDIR=//p' "$rec/$name")
            tm=$(sed -n 's/^TMP=//p' "$rec/$name")
            tp=$(sed -n 's/^TEMP=//p' "$rec/$name")
            if [ "$td" != "$tm" ] || [ "$td" != "$tp" ]; then
                fail "isolation $name: expected TMPDIR=TMP=TEMP, got $td / $tm / $tp"
            fi
            case $td in
                *//*) fail "isolation $name: TMPDIR contains //: $td" ;;
            esac
            case $td in
                "$rtmp"/*) ;;
                *) fail "isolation $name: TMPDIR not under caller TMPDIR ($rtmp): $td" ;;
            esac
            if grep -qE '^(LEAK|NOTDIR)=' "$rec/$name"; then
                fail "isolation $name: $(tr '\n' ' ' <"$rec/$name")"
            fi
        done
        check_empty_dir "$rtmp" "isolation pass"
    fi

    # Verify cleanup also runs when a suite fails.
    printf 'mkdir -p "$TMPDIR/sub"; : >"$TMPDIR/sub/f"; exit 3\n' >"$d/fail-check.sh"
    code=0
    TMPDIR="$rtmp/" "$test_bash" "$d/run.sh" -j 2 >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 1 ]; then
        fail "isolation fail: expected exit 1, got $code"
    fi
    check_empty_dir "$rtmp" "isolation fail"
}

# 6. Flag forms, flag over env, env alone, empty env, leading zeros, invalid values, unknown args.
test_jobs_options_and_errors() {
    local d marker code out err sync
    d=$(new_case opts)
    marker="$d/ran"
    printf ': >"%s"\nexit 0\n' "$marker" >"$d/ok-check.sh"

    # Empty ODD_FLOW_TEST_JOBS counts as unset.
    rm -f "$marker"
    code=0
    ODD_FLOW_TEST_JOBS="" "$test_bash" "$d/run.sh" >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ] || [ ! -e "$marker" ]; then
        fail "empty ODD_FLOW_TEST_JOBS should count as unset (exit $code)"
    fi

    # Leading-zero decimal values such as 08 must be accepted.
    for spec in "-j 08" "-j08" "--jobs 08" "--jobs=08"; do
        rm -f "$marker"
        code=0
        # shellcheck disable=SC2086
        "$test_bash" "$d/run.sh" $spec >/dev/null 2>&1 || code=$?
        if [ "$code" -ne 0 ] || [ ! -e "$marker" ]; then
            fail "option '$spec' should succeed (exit $code)"
        fi
    done

    rm -f "$marker"
    code=0
    ODD_FLOW_TEST_JOBS=08 "$test_bash" "$d/run.sh" >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ] || [ ! -e "$marker" ]; then
        fail "env ODD_FLOW_TEST_JOBS=08 should succeed (exit $code)"
    fi

    # -h / --help exits 0 without running suites.
    for flag in -h --help; do
        rm -f "$marker"
        code=0
        out=$("$test_bash" "$d/run.sh" "$flag" 2>&1) || code=$?
        if [ "$code" -ne 0 ] || [ -e "$marker" ] || [ -z "$out" ]; then
            fail "$flag: expected exit 0 with usage and no suite run (exit $code)"
        fi
    done

    # Invalid flag values and unknown arguments exit 2 before running any suite.
    # Run a bad-arg check with a short deadline so an overflow bug cannot hang.
    check_bad_call() {
        local label=$1
        shift
        local err_file="$d/err.out" pid ticks=0
        rm -f "$marker" "$err_file"
        "$@" >"$d/std.out" 2>"$err_file" &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            ticks=$((ticks + 1))
            if [ "$ticks" -ge 40 ]; then
                kill -KILL "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
                fail "$label: timed out (possible infinite loop)"
                return
            fi
            sleep 0.05
        done
        code=0
        wait "$pid" 2>/dev/null || code=$?
        err=$(cat "$err_file" 2>/dev/null || true)
        if [ "$code" -ne 2 ] || [ -z "$err" ] || [ -e "$marker" ]; then
            fail "$label: expected exit 2, stderr message, and no suite run (got exit $code, err=[$err], ran=$([ -e "$marker" ] && echo yes || echo no))"
        fi
    }

    check_bad_call "flag -j 0" "$test_bash" "$d/run.sh" -j 0
    check_bad_call "flag -j -1" "$test_bash" "$d/run.sh" -j -1
    check_bad_call "flag -j abc" "$test_bash" "$d/run.sh" -j abc
    check_bad_call "flag -j empty" "$test_bash" "$d/run.sh" -j ""
    check_bad_call "flag -j missing" "$test_bash" "$d/run.sh" -j
    check_bad_call "flag -j overflow" "$test_bash" "$d/run.sh" -j 99999999999999999999
    check_bad_call "flag --jobs missing" "$test_bash" "$d/run.sh" --jobs
    check_bad_call "flag --jobs=" "$test_bash" "$d/run.sh" --jobs=
    check_bad_call "flag --jobs=0" "$test_bash" "$d/run.sh" --jobs=0
    check_bad_call "flag --jobs=-1" "$test_bash" "$d/run.sh" --jobs=-1
    check_bad_call "flag --jobs=abc" "$test_bash" "$d/run.sh" --jobs=abc
    check_bad_call "flag --jobs=overflow" "$test_bash" "$d/run.sh" --jobs=99999999999999999999
    check_bad_call "unknown --bogus" "$test_bash" "$d/run.sh" --bogus
    check_bad_call "unknown positional" "$test_bash" "$d/run.sh" extra
    check_bad_call "env 0" env ODD_FLOW_TEST_JOBS=0 "$test_bash" "$d/run.sh"
    check_bad_call "env -1" env ODD_FLOW_TEST_JOBS=-1 "$test_bash" "$d/run.sh"
    check_bad_call "env abc" env ODD_FLOW_TEST_JOBS=abc "$test_bash" "$d/run.sh"
    check_bad_call "env overflow" env ODD_FLOW_TEST_JOBS=99999999999999999999 "$test_bash" "$d/run.sh"

    rm -f "$marker"
    code=0
    "$test_bash" "$d/run.sh" -j 00000000000000000001 >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ] || [ ! -e "$marker" ]; then
        fail "leading-zero value 00000000000000000001 should succeed (exit $code)"
    fi

    # Flag overrides env, and env works alone (verified with two rendezvous suites).
    rm -f "$d/ok-check.sh"
    sync="$d/sync"
    mkdir -p "$sync"
    for name in p q; do
        other=q; [ "$name" = q ] && other=p
        cat >"$d/$name-check.sh" <<EOF
: >"$sync/$name"
i=0
while [ ! -e "$sync/$other" ]; do
    i=\$((i + 1))
    [ "\$i" -ge 80 ] && exit 2
    sleep 0.05
done
exit 0
EOF
    done

    code=0
    ODD_FLOW_TEST_JOBS=2 "$test_bash" "$d/run.sh" >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ]; then
        fail "env ODD_FLOW_TEST_JOBS=2 alone did not overlap suites (exit $code)"
    fi
    rm -f "$sync/p" "$sync/q"

    code=0
    ODD_FLOW_TEST_JOBS=1 "$test_bash" "$d/run.sh" -j 2 >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ]; then
        fail "flag -j 2 did not override ODD_FLOW_TEST_JOBS=1 (exit $code)"
    fi
    rm -f "$sync/p" "$sync/q"

    code=0
    ODD_FLOW_TEST_JOBS=invalid "$test_bash" "$d/run.sh" -j 2 >/dev/null 2>&1 || code=$?
    if [ "$code" -ne 0 ]; then
        fail "flag -j 2 did not override invalid ODD_FLOW_TEST_JOBS (exit $code)"
    fi
}

# 7. Failing to create the run root is an error, never a pass.
test_uncreatable_run_root() {
    local d marker code=0 err
    d=$(new_case badtmp)
    marker="$d/ran"
    printf ': >"%s"\nexit 0\n' "$marker" >"$d/ok-check.sh"
    err=$(TMPDIR="$d/no-such-parent/sub" "$test_bash" "$d/run.sh" -j 2 2>&1 >/dev/null) || code=$?
    if [ "$code" -eq 0 ] || [ -e "$marker" ] || [ -z "$err" ]; then
        fail "uncreatable run root: expected non-zero exit, stderr message, and no suite run (exit $code)"
    fi
}

# 8. Suite killed by a signal counts as failed.
test_suite_killed_by_signal() {
    local d jobs out code
    d=$(new_case sigkill)
    printf 'kill -TERM $$\n' >"$d/die-check.sh"
    for jobs in 1 2; do
        code=0
        out=$("$test_bash" "$d/run.sh" -j "$jobs" 2>/dev/null) || code=$?
        if [ "$code" -ne 1 ]; then
            fail "signal-killed suite (-j $jobs): expected exit 1, got $code: $out"
        fi
        case $out in
            *'FAIL die-check.sh (exit 143)'*'Summary: 0 passed, 1 failed, 0 skipped') ;;
            *) fail "signal-killed suite (-j $jobs): unexpected stdout: [$out]" ;;
        esac
    done
}

# Write a fixture suite that spawns a child and grandchild and records their PIDs.
write_tree_suite() {
    local path=$1 prefix=$2 ignore_term=${3:-0}
    local sp="$pid_dir/${prefix}_suite"
    local cp="$pid_dir/${prefix}_child"
    local gp="$pid_dir/${prefix}_grand"
    local rd="$pid_dir/${prefix}_ready"
    if [ "$ignore_term" -eq 1 ]; then
        cat >"$path" <<EOF
trap '' TERM
printf '%s\n' "\$\$" >"$sp"
sh -c 'trap "" TERM; (trap "" TERM; while :; do sleep 0.2; done) & echo \$! >"$gp"; wait' &
printf '%s\n' "\$!" >"$cp"
while [ ! -s "$gp" ]; do sleep 0.02; done
: >"$rd"
while :; do sleep 0.2; done
EOF
    else
        cat >"$path" <<EOF
printf '%s\n' "\$\$" >"$sp"
sh -c 'sleep 30 & echo \$! >"$gp"; wait' &
printf '%s\n' "\$!" >"$cp"
while [ ! -s "$gp" ]; do sleep 0.02; done
: >"$rd"
wait
EOF
    fi
}

assert_tree_dead() {
    local prefix=$1 label=$2 kind pf p
    for kind in suite child grand; do
        pf="$pid_dir/${prefix}_${kind}"
        [ -s "$pf" ] || { fail "$label: missing $kind pid file"; continue; }
        p=$(cat "$pf")
        if ! wait_dead "$p" 60; then
            fail "$label: $kind process $p still alive"
            kill -KILL "$p" 2>/dev/null || true
        fi
    done
}

# 9. TERM to runner at -j 1 and -j 2.
test_term_runner() {
    local jobs d rtmp prefix rpid code
    for jobs in 1 2; do
        d=$(new_case "term_j$jobs")
        rtmp="$d/rtmp"
        mkdir -p "$rtmp"
        prefix="term_j${jobs}"
        write_tree_suite "$d/a-check.sh" "$prefix" 0
        if [ "$jobs" -eq 2 ]; then
            write_tree_suite "$d/b-check.sh" "${prefix}_b" 1
        fi

        TMPDIR="$rtmp/" "$test_bash" "$d/run.sh" -j "$jobs" >/dev/null 2>&1 &
        rpid=$!
        printf '%s\n' "$rpid" >"$pid_dir/${prefix}_runner"

        if ! wait_for_file "$pid_dir/${prefix}_ready" 100; then
            fail "TERM -j $jobs: suite did not become ready"
            kill -KILL "$rpid" 2>/dev/null || true
            wait "$rpid" 2>/dev/null || true
            continue
        fi
        if [ "$jobs" -eq 2 ] && ! wait_for_file "$pid_dir/${prefix}_b_ready" 100; then
            fail "TERM -j 2: second suite did not become ready"
            kill -KILL "$rpid" 2>/dev/null || true
            wait "$rpid" 2>/dev/null || true
            continue
        fi

        kill -TERM "$rpid" 2>/dev/null || true
        if [ "$jobs" -eq 2 ]; then
            first_pid=$(cat "$pid_dir/${prefix}_suite" 2>/dev/null || true)
            if [ -n "$first_pid" ] && wait_dead "$first_pid" 40; then
                # Runner is now inside its teardown grace while b ignores TERM.
                kill -TERM "$rpid" 2>/dev/null || true
            else
                fail "TERM -j 2: first suite $first_pid did not exit after first TERM"
            fi
        fi
        code=0
        wait "$rpid" 2>/dev/null || code=$?
        if [ "$code" -ne 143 ]; then
            fail "TERM -j $jobs: expected exit 143, got $code"
        fi
        assert_tree_dead "$prefix" "TERM -j $jobs (a)"
        if [ "$jobs" -eq 2 ]; then
            assert_tree_dead "${prefix}_b" "TERM -j 2 (b, ignores TERM)"
        fi
        check_empty_dir "$rtmp" "TERM -j $jobs"
    done
}

# 10. Ctrl-C (INT) and Ctrl-backslash (QUIT) through a PTY at -j 1 and -j 2.
test_pty_signals() {
    if is_windows; then
        printf 'SKIP pty signal checks (windows)\n'
        return 0
    fi
    local py
    if ! py=$(find_python); then
        printf 'SKIP pty signal checks (no working python)\n'
        return 0
    fi
    local entry label byte expected_code jobs d rtmp prefix code
    for entry in "Ctrl-C:03:130:int" "Ctrl-backslash:1c:131:quit"; do
        IFS=: read -r label byte expected_code prefix_base <<EOF
$entry
EOF
        for jobs in 1 2; do
            d=$(new_case "${prefix_base}_j$jobs")
            rtmp="$d/rtmp"
            mkdir -p "$rtmp"
            prefix="${prefix_base}_j${jobs}"
            write_tree_suite "$d/a-check.sh" "$prefix" 0

            code=0
            "$py" -I - "$test_bash" "$d/run.sh" "$jobs" "$rtmp/" "$pid_dir/${prefix}_ready" "$byte" <<'PY' || code=$?
import errno
import os
import pty
import select
import signal
import sys
import time

bash_bin, run_sh, jobs, rtmp, ready_file, hex_byte = sys.argv[1:7]
env = os.environ.copy()
env["TMPDIR"] = rtmp

pid, master_fd = pty.fork()
if pid == 0:
    # A non-interactive caller may ignore SIGINT/SIGQUIT; restore defaults before exec.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGQUIT, signal.SIG_DFL)
    os.execvpe(bash_bin, [bash_bin, run_sh, "-j", jobs], env)

deadline = time.monotonic() + 5.0
while not os.path.exists(ready_file):
    r, _, _ = select.select([master_fd], [], [], 0.05)
    if r:
        try:
            os.read(master_fd, 4096)
        except OSError:
            break
    if time.monotonic() >= deadline:
        os.close(master_fd)
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        sys.exit(99)

os.write(master_fd, bytes.fromhex(hex_byte))

end_deadline = time.monotonic() + 5.0
status = None
eof = False
while time.monotonic() < end_deadline:
    if not eof:
        r, _, _ = select.select([master_fd], [], [], 0.05)
        if r:
            try:
                data = os.read(master_fd, 4096)
                if not data:
                    eof = True
            except OSError as exc:
                if exc.errno == errno.EIO:
                    eof = True
                else:
                    raise
    else:
        time.sleep(0.05)
    wpid, st = os.waitpid(pid, os.WNOHANG)
    if wpid == pid:
        status = st
        break

os.close(master_fd)
if status is None:
    os.kill(pid, 9)
    _, status = os.waitpid(pid, 0)
if os.WIFEXITED(status):
    sys.exit(os.WEXITSTATUS(status))
if os.WIFSIGNALED(status):
    sys.exit(128 + os.WTERMSIG(status))
sys.exit(1)
PY
            if [ "$code" -ne "$expected_code" ]; then
                fail "$label PTY -j $jobs: expected exit $expected_code, got $code"
            fi
            assert_tree_dead "$prefix" "$label PTY -j $jobs"
            check_empty_dir "$rtmp" "$label PTY -j $jobs"
        done
    done
}

# HUP to runner tears down live suites and removes the run root.
test_hup_runner() {
    local jobs d rtmp prefix rpid code py
    for jobs in 1 2; do
        d=$(new_case "hup_j$jobs")
        rtmp="$d/rtmp"
        mkdir -p "$rtmp"
        prefix="hup_j$jobs"
        write_tree_suite "$d/a-check.sh" "$prefix" 0
        if py=$(find_python); then
            TMPDIR="$rtmp" "$py" -I -c 'import os, signal, sys
if hasattr(signal, sys.argv[1]): signal.signal(getattr(signal, sys.argv[1]), signal.SIG_DFL)
os.execvpe(sys.argv[2], sys.argv[2:], os.environ)' SIGHUP "$test_bash" "$d/run.sh" -j "$jobs" >/dev/null 2>&1 &
        else
            TMPDIR="$rtmp" "$test_bash" "$d/run.sh" -j "$jobs" >/dev/null 2>&1 &
        fi
        rpid=$!
        printf '%s\n' "$rpid" >"$pid_dir/${prefix}_runner"
        if ! wait_for_file "$pid_dir/${prefix}_ready" 100; then
            fail "HUP -j $jobs: suite did not become ready"
            kill -KILL "$rpid" 2>/dev/null || true
            wait "$rpid" 2>/dev/null || true
            continue
        fi
        kill -HUP "$rpid" 2>/dev/null || true
        code=0
        wait "$rpid" 2>/dev/null || code=$?
        [ "$code" -eq 129 ] || fail "HUP -j $jobs: expected exit 129, got $code"
        assert_tree_dead "$prefix" "HUP -j $jobs"
        check_empty_dir "$rtmp" "HUP -j $jobs"
    done
}

# TERM landing while mktemp creates the run root must not leave it behind.
test_term_during_root_creation() {
    local d rtmp code=0
    d=$(new_case startup)
    rtmp="$d/rtmp"
    mkdir -p "$rtmp" "$d/bin"
    printf 'exit 0\n' >"$d/a-check.sh"
    cat >"$d/bin/mktemp" <<EOF
#!/bin/sh
PATH=\${PATH#*:}
mktemp "\$@" || exit 1
kill -TERM "\$(cat "$d/runner.pid")"
EOF
    chmod +x "$d/bin/mktemp"
    PATH="$d/bin:$PATH" TMPDIR="$rtmp" sh -c 'echo $$ >"$1"; exec "$2" "$3" -j 2' \
        sh "$d/runner.pid" "$test_bash" "$d/run.sh" >/dev/null 2>&1 || code=$?
    [ "$code" -eq 143 ] || fail "TERM during root creation: expected exit 143, got $code"
    check_empty_dir "$rtmp" "TERM during root creation"
}

# 11. Relative TMPDIR and symlink TMPDIR with doubled slashes.
test_relative_and_symlink_tmpdir() {
    local d rec out code td base_abs
    d=$(new_case reltmp)
    mkdir -p "$d/rel" "$d/real"
    ln -s "$d/real" "$d/link"
    rec="$d/recorded"

    cat >"$d/a-check.sh" <<EOF
printf '%s\n' "\$TMPDIR" >"$rec"
exit 0
EOF

    base_abs=$(CDPATH= cd -- "$d" && pwd)
    code=0
    out=$(cd "$d" && TMPDIR="rel" "$test_bash" "$d/run.sh" -j 2 2>&1) || code=$?
    if [ "$code" -ne 0 ]; then
        fail "relative TMPDIR: expected exit 0, got $code: $out"
    else
        td=$(cat "$rec" 2>/dev/null || true)
        case $td in
            *//*) fail "relative TMPDIR: contains //: $td" ;;
        esac
        case $td in
            "$base_abs/rel/"*) ;;
            *) fail "relative TMPDIR: expected path under $base_abs/rel/, got [$td]" ;;
        esac
        check_empty_dir "$d/rel" "relative TMPDIR"
    fi

    rm -f "$rec"
    code=0
    out=$(TMPDIR="$d/link//" "$test_bash" "$d/run.sh" -j 2 2>&1) || code=$?
    if [ "$code" -ne 0 ]; then
        fail "symlink TMPDIR: expected exit 0, got $code: $out"
    else
        td=$(cat "$rec" 2>/dev/null || true)
        case $td in
            *//*) fail "symlink TMPDIR: contains //: $td" ;;
        esac
        case $td in
            "$d/link/"*) ;;
            *) fail "symlink TMPDIR: did not preserve symlink $d/link/, got [$td]" ;;
        esac
        check_empty_dir "$d/real" "symlink TMPDIR"
    fi
}

# 12. Broken stdout pipe (SIGPIPE) tears down live suites and removes run root.
test_sigpipe_runner() {
    local d rtmp prefix code py
    d=$(new_case sigpipe)
    rtmp="$d/rtmp"
    mkdir -p "$rtmp"
    prefix="pipe_j2"

    cat >"$d/a-check.sh" <<EOF
i=0
while [ ! -e "$pid_dir/${prefix}_ready" ]; do
    i=\$((i + 1))
    [ "\$i" -ge 100 ] && exit 2
    sleep 0.05
done
printf 'first line\nsecond line\n'
exit 0
EOF
    write_tree_suite "$d/b-check.sh" "$prefix" 0

    if py=$(find_python); then
        TMPDIR="$rtmp" "$py" -I -c 'import os, signal, sys
if hasattr(signal, sys.argv[1]): signal.signal(getattr(signal, sys.argv[1]), signal.SIG_DFL)
os.execvpe(sys.argv[2], sys.argv[2:], os.environ)' SIGPIPE "$test_bash" "$d/run.sh" -j 2 2>/dev/null | head -n 1 >/dev/null
        code=${PIPESTATUS[0]}
    else
        TMPDIR="$rtmp" "$test_bash" "$d/run.sh" -j 2 2>/dev/null | head -n 1 >/dev/null
        code=${PIPESTATUS[0]}
    fi
    if [ "$code" -ne 141 ]; then
        fail "SIGPIPE -j 2: expected exit 141, got $code"
    fi
    assert_tree_dead "$prefix" "SIGPIPE -j 2"
    check_empty_dir "$rtmp" "SIGPIPE -j 2"
}

test_empty_suites
test_accounting_and_identical_stdout
test_parallel_overlap_and_limit
test_non_interleaved_output
test_isolation_and_cleanup
test_jobs_options_and_errors
test_uncreatable_run_root
test_suite_killed_by_signal
test_term_runner
test_hup_runner
test_term_during_root_creation
test_pty_signals
test_relative_and_symlink_tmpdir
test_sigpipe_runner

if [ "$failures" -ne 0 ]; then
    printf '%s check(s) failed\n' "$failures" >&2
    exit 1
fi
exit 0
