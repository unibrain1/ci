#!/usr/bin/env bash
#
# Tests the "Collect merged issue PR list" steps of claude-review.yml, in
# milestone-review and comment-deep-review. A review of a partial list could
# pass the Gate, so a failed "gh pr list" must fail the step. An empty list is
# not a failure, and the log must give the count as one line.
#
# The test runs the run: block of each step with "bash -e", as GitHub does,
# with the gh stub.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-merged-prs.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
STEP_NAME="Collect merged issue PR list"

TMPROOT="$(mktemp -d)"
gh_stub_install "$TMPROOT/bin"
# The shared stub has no "pr list". This one answers it with an empty list.
# STUB_GH_FAIL=1 stops the shared stub before it gets here.
# shellcheck disable=SC2016 # $1 and $2 are for the stub script
printf '#!/usr/bin/env bash\n[ "$1 $2" = "pr list" ] && exit 0\nexit 3\n' > "$TMPROOT/empty-list"
chmod +x "$TMPROOT/empty-list"

# step_script <job> <file>: writes the run: block of the step in the job.
step_script() {
    awk -v j="  $1:" -v name="      - name: $STEP_NAME" '
        $0 == j { job = 1; next }
        job && /^  [a-z]/ { exit }
        job && $0 == name { step = 1; next }
        step && /^      - / { exit }
        step && /^        run: \|$/ { on = 1; next }
        on { if ($0 ~ /^ *$/ || $0 ~ /^          /) { sub(/^          /, ""); print } else exit }
    ' "$REVIEW" > "$2"
}

# run_step <script> <branch var> [VAR=value ...]: sets OUT and RC.
run_step() {
    local script="$1" var="$2" wd
    shift 2
    wd="$(mktemp -d "$TMPROOT/wd.XXXXXX")"
    OUT="$(cd "$wd" && env PATH="$TMPROOT/bin:$PATH" GH_TOKEN=x \
        "$var=milestone/v1.0.0" "$@" bash -e "$script" 2>&1)"
    RC=$?
}

# counts_zero: the step passed and logged the count as one line.
counts_zero() {
    [ "$RC" = 0 ] && printf '%s\n' "$OUT" | grep -qxF 'Collected 0 merged PRs'
}

for entry in "milestone-review MILESTONE_BRANCH" "comment-deep-review HEAD_BRANCH"; do
    read -r job var <<< "$entry"
    script="$TMPROOT/$job.sh"
    step_script "$job" "$script"
    if ! grep -q 'gh pr list' "$script"; then
        fail "$job: the '$STEP_NAME' step runs gh pr list" "not found in $REVIEW"
        continue
    fi

    run_step "$script" "$var" STUB_GH_FAIL=1
    if [ "$RC" = 1 ]; then
        pass "$job: a failed gh pr list fails the step"
    else
        fail "$job: a failed gh pr list fails the step" "want exit 1, got $RC: $OUT"
    fi

    run_step "$script" "$var" STUB_EXTRA="$TMPROOT/empty-list"
    if counts_zero; then
        pass "$job: an empty list passes and counts 0"
    else
        fail "$job: an empty list passes and counts 0" "exit $RC: $OUT"
    fi

    # Controls: each broken copy must give the result that the case rejects.
    sed 's/^\( *\)exit 1$/\1:/' "$script" > "$TMPROOT/$job-no-exit.sh"
    run_step "$TMPROOT/$job-no-exit.sh" "$var" STUB_GH_FAIL=1
    if ! cmp -s "$script" "$TMPROOT/$job-no-exit.sh" && [ "$RC" = 0 ]; then
        pass "$job: a step with no exit 1 passes, so the failure check can fail"
    else
        fail "$job: a step with no exit 1 passes, so the failure check can fail" "exit $RC: $OUT"
    fi
    sed 's/|| true)$/|| echo 0)/' "$script" > "$TMPROOT/$job-echo.sh"
    run_step "$TMPROOT/$job-echo.sh" "$var" STUB_EXTRA="$TMPROOT/empty-list"
    if ! cmp -s "$script" "$TMPROOT/$job-echo.sh" && [ "$RC" = 0 ] && ! counts_zero; then
        pass "$job: a step with || echo 0 splits the count, so the count check can fail"
    else
        fail "$job: a step with || echo 0 splits the count, so the count check can fail" "exit $RC: $OUT"
    fi
done

harness_report
