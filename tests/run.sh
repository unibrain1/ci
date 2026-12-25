#!/bin/bash
#
# Runs every tests/**/test-*.sh file and prints one PASS or FAIL line for each.
# It exits 1 when any file fails. Test output is hidden for a passing file and
# shown for a failing file.
#
# The files run in a pool. Each worker keeps its output, so the report has the
# same order on every run: the sorted file order.
#
# Usage: bash tests/run.sh
#
# Environment:
#   TESTS_JOBS        Number of files that run at the same time. It must be a
#                     positive integer. The default is the CPU count, with a
#                     maximum of 8. TESTS_JOBS=1 runs one file at a time.
#   TESTS_INNER_JOBS  Passed to each test file as a hint for its own parallel
#                     work. The default is max(2, CPU count / TESTS_JOBS), with
#                     a maximum of 8, so the pool and the test files do not
#                     overload the CPUs. A value that the caller sets is not
#                     changed.
#
# It runs on bash 5 (macOS with Homebrew bash, and Ubuntu). It uses no mapfile,
# no associative array, and no wait -n, so a run with the macOS system bash 3.2
# also works. No test checks that.

set -u

tests_dir="$(cd "$(dirname "$0")" && pwd)"

cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null)"
case "$cpus" in
    '' | *[!0-9]* | 0) cpus=4 ;;
esac

if [ -n "${TESTS_JOBS:-}" ]; then
    case "$TESTS_JOBS" in
        *[!0-9]* | 0)
            echo "run.sh: TESTS_JOBS must be a positive integer, not '${TESTS_JOBS}'." >&2
            exit 2
            ;;
    esac
    # 10# stops bash from reading 08 or 010 as octal.
    jobs=$((10#$TESTS_JOBS))
    if [ "$jobs" -lt 1 ]; then
        echo "run.sh: TESTS_JOBS must be a positive integer, not '${TESTS_JOBS}'." >&2
        exit 2
    fi
else
    jobs="$cpus"
    [ "$jobs" -gt 8 ] && jobs=8
fi

if [ -z "${TESTS_INNER_JOBS:-}" ]; then
    inner=$((cpus / jobs))
    [ "$inner" -lt 2 ] && inner=2
    [ "$inner" -gt 8 ] && inner=8
    TESTS_INNER_JOBS="$inner"
fi
export TESTS_INNER_JOBS

tmp="$(mktemp -d)" || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM
export TESTS_RUN_TMP="$tmp"

find "$tests_dir" -type f -name 'test-*.sh' | LC_ALL=C sort > "$tmp/list"
# An empty list must not pass. A run that tests nothing is not a green run.
if [ ! -s "$tmp/list" ]; then
    echo "run.sh: no test-*.sh files found under ${tests_dir}." >&2
    exit 2
fi
expected="$(wc -l < "$tmp/list" | tr -d ' ')"

# xargs reads index and path as NUL-separated pairs, so a path with a space is
# safe. The worker always exits 0. It writes the test exit code to a file, so
# xargs never stops the pool early. The code file comes last, so a code file
# means that the output file is complete.
index=0
while IFS= read -r test_file; do
    printf '%s\0%s\0' "$index" "$test_file"
    index=$((index + 1))
done < "$tmp/list" |
    xargs -0 -n 2 -P "$jobs" bash -c '
        bash "$2" > "${TESTS_RUN_TMP}/$1.out" 2>&1
        echo "$?" > "${TESTS_RUN_TMP}/$1.rc"
    ' _

failed=0
total=0
while IFS= read -r test_file; do
    rel="${test_file#"${tests_dir}"/}"
    rc="$(cat "$tmp/$total.rc" 2>/dev/null)"
    if [ "$rc" = "0" ]; then
        echo "PASS: ${rel}"
    else
        failed=$((failed + 1))
        echo "FAIL: ${rel}"
        sed 's/^/      /' "$tmp/$total.out" 2>/dev/null
    fi
    total=$((total + 1))
done < "$tmp/list"

echo ""
echo "${total} file(s) run, ${failed} failed."
# A test can remove the work folder, and a tmp reaper can too. Then the report
# has fewer files than the pool started, so the run must fail.
if [ "$total" -ne "$expected" ]; then
    echo "run.sh: the pool started ${expected} file(s), the report has ${total}." >&2
    exit 1
fi
[ "$failed" -eq 0 ]
