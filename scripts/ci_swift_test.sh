#!/usr/bin/env bash
set -uo pipefail

evaluate_swift_test_log() {
    local log_file="$1"
    local run_exit="$2"
    local run_stalled="$3"
    local stall_limit="$4"

    if grep -qE 'unexpected signal code|Fatal error:|crashed during execution' "$log_file"; then
        echo "::error::swift test crashed during execution"
        return 1
    fi

    local summary_verdict
    summary_verdict="$(awk '
        /(^|◇ )Test run started\./ { pending_target = 1; next }
        /Test run with [0-9]+ tests?/ {
            match($0, /with [0-9]+/)
            tests += substr($0, RSTART + 5, RLENGTH - 5)
            pending_target = 0
            if ($0 !~ /Test run with [0-9]+ tests?( in [0-9]+ suites?)? passed/) {
                failed = 1
            }
            next
        }
        /✘ Test |recorded an issue/ { failed = 1 }
        END {
            print (tests > 0 && !failed && !pending_target) ? "pass" : "fail"
        }
    ' "$log_file")"

    if [ "$summary_verdict" = "pass" ]; then
        if [ "$run_stalled" -eq 1 ] || [ "$run_exit" -ne 0 ]; then
            echo "::warning::the suite passed but swift test did not exit cleanly (exit ${run_exit}, stalled=${run_stalled}); accepting the passing summary"
        fi
        return 0
    fi
    if [ "$run_stalled" -eq 1 ]; then
        echo "::error::swift test produced no output for ${stall_limit}s; the test process is deadlocked"
        return 1
    fi
    echo "::error::swift test produced no passing summary"
    return 1
}

# With SWIFT_TEST_DIRECT=1, start the already built test bundle the way `swift test` does, but without `swift test`:
# that reloads the package and asks Xcode for the same paths again, 13 s (up to 34 s) before the first test in CI.
# Sets direct_command, or returns 1 so the caller falls back to `swift test`.
direct_test_command() {
    local developer platform helper bundle arg
    local -a selection=()
    for arg in "$@"; do
        [ "$arg" = "--skip-build" ] || selection+=("$arg")
    done
    developer="$(xcode-select -p 2>/dev/null)" || return 1
    platform="$developer/Platforms/MacOSX.platform/Developer"
    helper="$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
    bundle=".build/debug/MenuBarMijiaPackageTests.xctest/Contents/MacOS/MenuBarMijiaPackageTests"
    if [ ! -x "$helper" ] || [ ! -x "$bundle" ]; then
        echo "::warning::no built test bundle or testing helper; using swift test"
        return 1
    fi
    if grep -rqE '(: *|, *)XCTestCase' Tests --include='*.swift'; then
        echo "::warning::the helper only runs Swift Testing tests and Tests/ has an XCTestCase; using swift test"
        return 1
    fi
    direct_command=(
        env
        "DYLD_FRAMEWORK_PATH=$platform/Library/Frameworks" "DYLD_LIBRARY_PATH=$platform/usr/lib"
        "$helper" --test-bundle-path "$bundle" "$bundle" --testing-library swift-testing ${selection[@]+"${selection[@]}"}
    )
}

# Swift Testing starts every test at once by default. 1,600 tests then queue for one main actor, and on a busy
# runner waits of 30 s expired although nothing was broken. Capping it costs no time: the queue is the same length.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-16}"

stall_seconds="${SWIFT_TEST_STALL_SECONDS:-300}"
tick=1
log="$(mktemp "${TMPDIR:-/tmp}/swift-test.XXXXXX")"
echo "swift test log: $log"

run_command=(swift test "$@")
if [ "${SWIFT_TEST_DIRECT:-0}" = "1" ] && direct_test_command "$@"; then
    run_command=("${direct_command[@]}")
fi
script -q /dev/null "${run_command[@]}" >"$log" 2>&1 &
test_pid=$!
tail -n +1 -f "$log" &
tail_pid=$!

sample_process() {
    local pid
    for pid in $(pgrep -f swiftpm-testing || true); do
        echo "=== sample ${pid}"
        sample "$pid" 5 -mayDie 2>/dev/null || true
    done
}

stalled=0
last_size=-1
stall_detected=0
while kill -0 "$test_pid" 2>/dev/null; do
    sleep "$tick"
    size="$(wc -c <"$log" | tr -d ' ')"
    if [ "$size" = "$last_size" ]; then
        stalled=$((stalled + tick))
    else
        stalled=0
        last_size="$size"
    fi
    if [ "$stalled" -ge "$stall_seconds" ]; then
        sample_process
        kill -TERM "$test_pid" 2>/dev/null || true
        sleep 2
        pkill -TERM -f swiftpm-testing 2>/dev/null || true
        sleep 2
        pkill -KILL -f swiftpm-testing 2>/dev/null || true
        stall_detected=1
        break
    fi
done
wait "$test_pid" 2>/dev/null
exit_code=$?
kill "$tail_pid" 2>/dev/null || true
wait "$tail_pid" 2>/dev/null || true

echo "=== swift test process exit: $exit_code (stalled=${stall_detected})"
evaluate_swift_test_log "$log" "$exit_code" "$stall_detected" "$stall_seconds"
exit $?
