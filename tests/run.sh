#!/usr/bin/env bash

usage() {
    cat <<'EOF'
Usage: bash tests/run.sh [-j N | --jobs N] [-h | --help]

Options:
  -j, --jobs N   Maximum number of test suites to run in parallel (default:
                 half the detected CPUs, clamped to 1..8). Use -j 1 for serial
                 live-streaming output.
  -h, --help     Show this help and exit.

Environment:
  ODD_FLOW_TEST_JOBS  Default job count when -j/--jobs is not given. Empty
                      counts as unset.
EOF
}

is_digits() {
    case $1 in
        '' | *[!0-9]*) return 1 ;;
    esac
    return 0
}

parse_jobs() {
    local raw=$1
    if ! is_digits "$raw"; then
        return 1
    fi
    # Strip leading zeros so values like 08 parse as decimal instead of octal.
    local stripped=${raw#"${raw%%[!0]*}"}
    # Keep values within signed 32-bit range so shell arithmetic cannot overflow.
    if [ -z "$stripped" ] || [ "${#stripped}" -gt 9 ]; then
        return 1
    fi
    parsed_jobs=$stripped
    return 0
}

detect_default_jobs() {
    local cpus=""
    if command -v nproc >/dev/null 2>&1; then
        cpus=$(nproc 2>/dev/null || true)
    fi
    if ! parse_jobs "$cpus" && command -v sysctl >/dev/null 2>&1; then
        cpus=$(sysctl -n hw.ncpu 2>/dev/null || true)
    fi
    if ! parse_jobs "$cpus"; then
        cpus=${NUMBER_OF_PROCESSORS:-}
    fi
    if ! parse_jobs "$cpus"; then
        parsed_jobs=2
    fi
    local jobs=$((10#$parsed_jobs / 2))
    [ "$jobs" -lt 1 ] && jobs=1
    [ "$jobs" -gt 8 ] && jobs=8
    printf '%s\n' "$jobs"
}

set_jobs_flag() {
    if ! parse_jobs "$1"; then
        printf 'tests/run.sh: invalid job count: %s\n' "$1" >&2
        exit 2
    fi
    jobs=$parsed_jobs
    jobs_from_flag=1
}

jobs=""
jobs_from_flag=0
while [ "$#" -gt 0 ]; do
    case $1 in
        -h | --help)
            usage
            exit 0
            ;;
        -j | --jobs)
            if [ "$#" -lt 2 ]; then
                printf 'tests/run.sh: missing value for %s\n' "$1" >&2
                exit 2
            fi
            set_jobs_flag "$2"
            shift 2
            ;;
        -j*)
            set_jobs_flag "${1#-j}"
            shift
            ;;
        --jobs=*)
            set_jobs_flag "${1#--jobs=}"
            shift
            ;;
        *)
            printf 'tests/run.sh: unknown argument: %s\n' "$1" >&2
            exit 2
            ;;
    esac
done

if [ "$jobs_from_flag" -eq 0 ]; then
    if [ -n "${ODD_FLOW_TEST_JOBS:-}" ]; then
        if ! parse_jobs "$ODD_FLOW_TEST_JOBS"; then
            printf 'tests/run.sh: invalid ODD_FLOW_TEST_JOBS: %s\n' "$ODD_FLOW_TEST_JOBS" >&2
            exit 2
        fi
        jobs=$parsed_jobs
    else
        jobs=$(detect_default_jobs)
    fi
fi

# An inherited plugin data value can name another plugin's real data directory,
# and an inherited opt-out value would silence the hooks under test.
unset CLAUDE_PLUGIN_DATA PLUGIN_DATA PI_CODING_AGENT ODD_FLOW_DISABLE ODD_FLOW_TEST_JOBS

# Nested runners use a shorter teardown grace so an outer runner's grace outlives
# a nested runner's full TERM -> grace -> KILL -> cleanup sequence.
runner_depth=${ODD_FLOW_TEST_DEPTH:-0}
case $runner_depth in
    '' | *[!0-9]*) runner_depth=0 ;;
esac
if [ "$runner_depth" -gt 0 ]; then
    grace_ticks=10
else
    grace_ticks=40
fi
export ODD_FLOW_TEST_DEPTH=$((runner_depth + 1))

suite_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
shopt -s nullglob
suites=("$suite_dir"/*-check.sh)
total=${#suites[@]}

if [ "$total" -eq 0 ]; then
    printf 'Summary: 0 passed, 0 failed, 0 skipped\n'
    exit 0
fi

raw_root=""
run_root=""
active_pids=()
last_recorded_pid=""

cleanup() {
    local code=$?
    if [ -n "${run_root:-$raw_root}" ]; then
        rm -rf -- "${run_root:-$raw_root}" 2>/dev/null || true
        run_root="" raw_root=""
    fi
    return "$code"
}

stop_suite_groups() {
    local pid ticks=0 alive unrecorded_pid=${!:-} seen=0
    # Cover a suite launched right before a signal arrived, prior to active_pids recording.
    if [ -n "$unrecorded_pid" ] && [ "$unrecorded_pid" != "$last_recorded_pid" ]; then
        for pid in ${active_pids[@]+"${active_pids[@]}"}; do
            if [ "$pid" = "$unrecorded_pid" ]; then
                seen=1
                break
            fi
        done
        if [ "$seen" -eq 0 ]; then
            active_pids+=("$unrecorded_pid")
        fi
    fi
    for pid in ${active_pids[@]+"${active_pids[@]}"}; do
        [ -n "$pid" ] || continue
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    done
    while [ "$ticks" -lt "$grace_ticks" ]; do
        alive=0
        for pid in ${active_pids[@]+"${active_pids[@]}"}; do
            [ -n "$pid" ] || continue
            if kill -0 -- "-$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null; then
                alive=1
                break
            fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.05
        ticks=$((ticks + 1))
    done
    for pid in ${active_pids[@]+"${active_pids[@]}"}; do
        [ -n "$pid" ] || continue
        if kill -0 -- "-$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null; then
            kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    for pid in ${active_pids[@]+"${active_pids[@]}"}; do
        [ -n "$pid" ] || continue
        wait "$pid" 2>/dev/null || true
    done
}

on_signal() {
    local code=$1
    set +m
    trap '' INT TERM HUP QUIT PIPE
    stop_suite_groups
    if [ -n "${run_root:-$raw_root}" ]; then
        rm -rf -- "${run_root:-$raw_root}" 2>/dev/null || true
        run_root="" raw_root=""
    fi
    exit "$code"
}

trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP
trap 'on_signal 131' QUIT
trap 'on_signal 141' PIPE

# Logical pwd produces an absolute path without doubled slashes while keeping symlinks.
base_tmp=${TMPDIR:-/tmp}
template="${base_tmp%/}/r.XXXXXX"
raw_root=$(mktemp -d "$template") || {
    printf 'tests/run.sh: failed to create run root under %s\n' "$base_tmp" >&2
    exit 1
}
if ! run_root=$(CDPATH= cd -- "$raw_root" && pwd) || [ -z "$run_root" ]; then
    rm -rf -- "$raw_root" 2>/dev/null || true
    printf 'tests/run.sh: failed to resolve run root: %s\n' "$raw_root" >&2
    exit 1
fi

passed=0
failed=0
skipped=0

report_result() {
    local name=$1 code=$2
    if [ "$code" -eq 0 ]; then
        printf 'PASS %s (exit 0)\n' "$name"
        passed=$((passed + 1))
    elif [ "$code" -eq 77 ]; then
        printf 'SKIP %s (exit 77)\n' "$name"
        skipped=$((skipped + 1))
    else
        printf 'FAIL %s (exit %s)\n' "$name" "$code"
        failed=$((failed + 1))
    fi
}

if [ "$jobs" -eq 1 ]; then
    i=0
    while [ "$i" -lt "$total" ]; do
        suite=${suites[$i]}
        suite_tmp="$run_root/$i"
        if ! mkdir -- "$suite_tmp"; then
            printf 'tests/run.sh: failed to create suite temp dir: %s\n' "$suite_tmp" >&2
            report_result "${suite##*/}" 1
            i=$((i + 1))
            continue
        fi
        # Enable job control only around launch so Ctrl-C during wait still hits this runner.
        set -m
        TMPDIR="$suite_tmp" TMP="$suite_tmp" TEMP="$suite_tmp" bash "$suite" </dev/null &
        pid=$!
        set +m
        active_pids=("$pid")
        last_recorded_pid=$pid
        rc=0
        wait "$pid" 2>/dev/null || rc=$?
        active_pids=()
        rm -rf -- "$suite_tmp" 2>/dev/null || true
        report_result "${suite##*/}" "$rc"
        i=$((i + 1))
    done
else
    slow_first="direct-entrypoint-env surface antigravity-pretooluse hc-dispatch profile conflict-edit direct-entrypoint-env-guards compact-reinject pane launch-guard install verify-delta orca-catalog-paths"
    launch_order=()
    queued=()
    for name in $slow_first; do
        target="${name}-check.sh"
        i=0
        while [ "$i" -lt "$total" ]; do
            if [ "${suites[$i]##*/}" = "$target" ] && [ -z "${queued[$i]:-}" ]; then
                launch_order+=("$i")
                queued[$i]=1
                break
            fi
            i=$((i + 1))
        done
    done
    i=0
    while [ "$i" -lt "$total" ]; do
        if [ -z "${queued[$i]:-}" ]; then
            launch_order+=("$i")
            queued[$i]=1
        fi
        i=$((i + 1))
    done

    next_launch=0
    next_print=0
    running_count=0
    suite_done=()
    suite_rc=()

    while [ "$next_print" -lt "$total" ]; do
        while [ "$running_count" -lt "$jobs" ] && [ "$next_launch" -lt "$total" ]; do
            idx=${launch_order[$next_launch]}
            next_launch=$((next_launch + 1))
            suite=${suites[$idx]}
            suite_tmp="$run_root/$idx"
            log="$run_root/l.$idx"
            if ! mkdir -- "$suite_tmp"; then
                printf 'tests/run.sh: failed to create suite temp dir: %s\n' "$suite_tmp" >"$log" 2>/dev/null || \
                    printf 'tests/run.sh: failed to create suite temp dir: %s\n' "$suite_tmp" >&2
                suite_rc[$idx]=1
                suite_done[$idx]=1
                continue
            fi
            # Enable job control only around launch; leaving it on makes Ctrl-C kill only sleep.
            set -m
            TMPDIR="$suite_tmp" TMP="$suite_tmp" TEMP="$suite_tmp" bash "$suite" </dev/null >"$log" 2>&1 &
            pid=$!
            set +m
            active_pids[$idx]=$pid
            last_recorded_pid=$pid
            running_count=$((running_count + 1))
        done

        reaped=0
        i=0
        while [ "$i" -lt "$total" ]; do
            pid=${active_pids[$i]:-}
            if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
                rc=0
                wait "$pid" 2>/dev/null || rc=$?
                active_pids[$i]=""
                running_count=$((running_count - 1))
                suite_rc[$i]=$rc
                suite_done[$i]=1
                rm -rf -- "$run_root/$i" 2>/dev/null || true
                reaped=1
            fi
            i=$((i + 1))
        done

        while [ "$next_print" -lt "$total" ] && [ "${suite_done[$next_print]:-0}" -eq 1 ]; do
            log="$run_root/l.$next_print"
            if [ -f "$log" ]; then
                cat -- "$log"
                rm -f -- "$log" 2>/dev/null || true
            fi
            report_result "${suites[$next_print]##*/}" "${suite_rc[$next_print]}"
            next_print=$((next_print + 1))
            reaped=1
        done

        if [ "$next_print" -lt "$total" ] && [ "$reaped" -eq 0 ] && [ "$running_count" -gt 0 ]; then
            sleep 0.05
        fi
    done
fi

printf 'Summary: %s passed, %s failed, %s skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ]
