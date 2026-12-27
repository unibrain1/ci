#!/bin/bash
#
# Tests the skip rules and the limits of the review jobs. GitHub
# counts a skipped job as a pass for a required check. So a case that must not
# pass must not skip in the job if:.
#   - pr-to-milestone-review: a [skip-review] or [WIP] title fails in the
#     first step, "Stop a skipped review". Dependabot stays skipped in the
#     job if:. test-review-label-lookup.sh tests a label event.
#     The if: also accepts a base branch that extra_base_branches lists. The
#     input is empty by default, so other callers do not change.
#   - milestone-review: a [skip-review] or [WIP] title, a draft, and a push
#     (synchronize) fail in "Stop a skipped review". The job if: has no
#     draft or title rule. test-review-label-lookup.sh tests a label event.
#   - Each review job and the claude job in claude.yml has timeout-minutes.
#     Each review job has a concurrency group for the job and the PR. Only a
#     push cancels a running review.
#
# The test runs the run: block of the stop step. It cannot check how GitHub
# Actions evaluates an if: or a concurrency group.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-skip-rules.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# shellcheck disable=SC2016 # the expressions are literal workflow text
set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
CLAUDE="$WORKFLOW_DIR/claude.yml"

TMPROOT="$(mktemp -d)"
mkdir -p "$TMPROOT/scripts"
STOP_NAME="Stop a skipped review"

if [ ! -f "$REVIEW" ] || [ ! -f "$CLAUDE" ]; then
    fail "the workflow files exist" "missing: $REVIEW or $CLAUDE"
    harness_report
fi

# job_head <file> <job>: prints the job keys above its steps: list.
job_head() {
    awk -v j="$2" '
        $0 == "  " j ":" { on = 1; next }
        on && (/^    steps:/ || /^  [a-z]/) { exit }
        on { print }
    ' "$1"
}

# job_if <job>: prints the if: expression of the job, without the key line.
job_if() {
    job_head "$REVIEW" "$1" | awk '/^    if: \|$/ { on = 1; next } on && /^    [a-z-]+:/ { exit } on { print }'
}

# step_names <job>: prints the step names of the job, in order.
step_names() {
    awk -v j="$1" '
        /^  [a-z][a-z0-9-]*:$/ { cur = $0; sub(/^ +/, "", cur); sub(/:$/, "", cur) }
        cur == j && /^      - name: / { sub(/^      - name: /, ""); print }
    ' "$REVIEW"
}

# stop_text <job>: prints the stop step of the job.
stop_text() {
    awk -v j="$1" -v name="      - name: $STOP_NAME" '
        /^  [a-z][a-z0-9-]*:$/ { cur = $0; sub(/^ +/, "", cur); sub(/:$/, "", cur) }
        cur == j && $0 == name { on = 1; print; next }
        on && (/^      - / || /^  [a-z]/) { exit }
        on { print }
    ' "$REVIEW"
}

# stop_script <job>: writes the run: block of the stop step, prints the path.
stop_script() {
    local f="$TMPROOT/scripts/stop-$1.sh"
    stop_text "$1" | awk '
        /^        run: \|$/ { on = 1; next }
        on { if ($0 ~ /^ *$/ || $0 ~ /^          /) { sub(/^          /, ""); print } else exit }
    ' > "$f"
    printf '%s' "$f"
}

# run_stop <script> [VAR=value ...]: sets SOUT and SRC.
run_stop() {
    local script="$1"
    shift
    # BASE_OK=true: test-review-base-branch.sh tests the base-branch rule.
    SOUT="$(env -i PATH="$PATH" PR_TITLE="feat: x" PR_DRAFT=false EVENT_ACTION=opened BASE_OK=true "$@" bash "$script" 2>&1)"
    SRC=$?
}

# expect_stop <label> <exit> <text> <script> [VAR=value ...]
expect_stop() {
    local label="$1" want="$2" text="$3" script="$4"
    shift 4
    run_stop "$script" "$@"
    case "$SOUT" in
        *"$text"*) ;;
        *) fail "$label" "output lacks [$text]: $SOUT"; return ;;
    esac
    if [ "$SRC" = "$want" ]; then pass "$label"; else fail "$label" "want exit $want, got $SRC: $SOUT"; fi
}

# check <label> <test command...>: passes when the command succeeds.
check() {
    local label="$1"
    shift
    if "$@"; then pass "$label"; else fail "$label"; fi
}

has_text() { # <label> <text> <string>
    case "$3" in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "lacks [$2] in: $3" ;;
    esac
}
lacks_text() {
    case "$3" in
        *"$2"*) fail "$1" "has [$2] in: $3" ;;
        *) pass "$1" ;;
    esac
}

# ------------------------------------------------------------------- if:
PRIF="$(job_if pr-to-milestone-review)"
MSIF="$(job_if milestone-review)"
check "pr-to-milestone-review: the if: is found" test -n "$PRIF"
check "milestone-review: the if: is found" test -n "$MSIF"

lacks_text "pr-to-milestone-review: the if: has no [skip-review] rule" "[skip-review]" "$PRIF"
lacks_text "pr-to-milestone-review: the if: has no [WIP] rule" "[WIP]" "$PRIF"
has_text "pr-to-milestone-review: the if: still skips Dependabot" "github.actor != 'dependabot[bot]'" "$PRIF"
has_text "pr-to-milestone-review: a label event runs the job for person-reviewed" "github.event.label.name == 'person-reviewed'" "$PRIF"
has_text "pr-to-milestone-review: the if: has a label clause" "github.event.action != 'labeled'" "$PRIF"

# The commas around both values make the match exact: staging does not match
# staging-2, and the empty default matches no branch.
has_text "pr-to-milestone-review: the if: accepts a listed base branch, by exact name" \
    "contains(format(',{0},', inputs.extra_base_branches), format(',{0},', github.event.pull_request.base.ref))" "$PRIF"
# The clause must stay inside the pull_request group. Outside it, an event with
# no pull request has an empty base.ref, and the empty default then matches.
has_text "pr-to-milestone-review: the listed-branch clause is in the pull_request group" \
    "!startsWith(github.event.pull_request.head.ref, 'milestone/') ) || contains(format(',{0},', inputs.extra_base_branches), format(',{0},', github.event.pull_request.base.ref)) ) && (" \
    "$(printf '%s' "$PRIF" | tr -s ' \n' ' ')"
check "extra_base_branches is empty by default" ruby -ryaml -e '
    on = YAML.load_file(ARGV[0])[true]
    exit on["workflow_call"]["inputs"]["extra_base_branches"]["default"] == ""
' "$REVIEW"

lacks_text "milestone-review: the if: has no draft rule" "draft" "$MSIF"
lacks_text "milestone-review: the if: has no [skip-review] rule" "[skip-review]" "$MSIF"
has_text "milestone-review: a push runs the job" "github.event.action == 'synchronize'" "$MSIF"
has_text "milestone-review: opened runs the job" "github.event.action == 'opened'" "$MSIF"
has_text "milestone-review: ready_for_review runs the job" "github.event.action == 'ready_for_review'" "$MSIF"

# ------------------------------------------------------------ stop step
for job in pr-to-milestone-review milestone-review; do
    text="$(stop_text "$job")"
    if [ -z "$text" ]; then
        fail "$job: has the '$STOP_NAME' step"
        continue
    fi
    pass "$job: has the '$STOP_NAME' step"
    lacks_text "$job: the stop step has no continue-on-error" "continue-on-error" "$text"
    names="$(step_names "$job")"
    first="$(printf '%s\n' "$names" | head -n 1)"
    second="$(printf '%s\n' "$names" | sed -n 2p)"
    third="$(printf '%s\n' "$names" | sed -n 3p)"
    if [ "$job" = pr-to-milestone-review ]; then
        check "$job: the stop step is the first step" test "$first" = "$STOP_NAME"
        has_text "$job: the stop step runs only for a pull_request event" "if: github.event_name == 'pull_request'" "$text"
    else
        check "$job: the stop step comes after the fork stop" test "$first.$second" = "Stop a fork PR.$STOP_NAME"
        lacks_text "$job: the stop step has no if:" "        if:" "$text"
    fi
    case "$second.$third" in
        "Check extra_allowed_tools."* | *".Check extra_allowed_tools") pass "$job: Check extra_allowed_tools follows the stop step" ;;
        *) fail "$job: Check extra_allowed_tools follows the stop step" "steps: $names" ;;
    esac
    has_text "$job: the stop step reads the title through env" 'PR_TITLE: ${{ github.event.pull_request.title }}' "$text"
    lacks_text "$job: the title is not in a run: expression" '${{ github.event.pull_request.title }}"' "$(stop_script "$job" | cat)"
done

PS="$(stop_script pr-to-milestone-review)"
expect_stop "pr-to-milestone-review: an ordinary title passes" 0 "" "$PS"
expect_stop "pr-to-milestone-review: [skip-review] fails" 1 "[skip-review]" "$PS" "PR_TITLE=fix: x [skip-review]"
expect_stop "pr-to-milestone-review: [WIP] fails" 1 "[WIP]" "$PS" "PR_TITLE=[WIP] fix: x"
expect_stop "pr-to-milestone-review: a title with a quote and a command passes the shell safely" 0 "" "$PS" 'PR_TITLE=a"; touch /tmp/x; "'

MS="$(stop_script milestone-review)"
expect_stop "milestone-review: an opened ready PR passes" 0 "" "$MS"
expect_stop "milestone-review: ready_for_review passes" 0 "" "$MS" EVENT_ACTION=ready_for_review
expect_stop "milestone-review: a label event passes" 0 "" "$MS" EVENT_ACTION=labeled
expect_stop "milestone-review: [skip-review] fails" 1 "[skip-review]" "$MS" "PR_TITLE=v1.0.0 [skip-review]"
expect_stop "milestone-review: [WIP] fails" 1 "[WIP]" "$MS" "PR_TITLE=[WIP] v1.0.0"
expect_stop "milestone-review: a draft fails" 1 "draft" "$MS" PR_DRAFT=true
expect_stop "milestone-review: a push fails and names the deep-review label" 1 "deep-review" "$MS" EVENT_ACTION=synchronize
expect_stop "milestone-review: a draft push fails" 1 "draft" "$MS" PR_DRAFT=true EVENT_ACTION=synchronize

# ---------------------------------------------------------------- limits
for job in pr-to-milestone-review milestone-review comment-deep-review; do
    head="$(job_head "$REVIEW" "$job")"
    case "$head" in
        *"    timeout-minutes: "[0-9]*) pass "$job: has timeout-minutes" ;;
        *) fail "$job: has timeout-minutes" "$head" ;;
    esac
    has_text "$job: has a concurrency group for the job and the PR" "group: claude-review-$job-" "$head"
    has_text "$job: the group uses the PR number" "github.event.pull_request.number || inputs.pr_number || github.event.issue.number" "$head"
    if [ "$job" = comment-deep-review ]; then
        has_text "$job: a comment run is never cancelled" "cancel-in-progress: false" "$head"
    else
        has_text "$job: only a push cancels a running review" "cancel-in-progress: \${{ github.event.action == 'synchronize' }}" "$head"
    fi
done

# The two label names are a contract: a caller repo creates these labels.
has_text "the person-reviewed label runs a review job" "github.event.label.name == 'person-reviewed'" \
    "$(job_head "$REVIEW" pr-to-milestone-review)"
has_text "the deep-review label runs a milestone review" "github.event.label.name != 'deep-review'" \
    "$(job_head "$REVIEW" milestone-review)"

CHEAD="$(job_head "$CLAUDE" claude)"
case "$CHEAD" in
    *"    timeout-minutes: "[0-9]*) pass "claude.yml: the claude job has timeout-minutes" ;;
    *) fail "claude.yml: the claude job has timeout-minutes" "$CHEAD" ;;
esac

harness_report
