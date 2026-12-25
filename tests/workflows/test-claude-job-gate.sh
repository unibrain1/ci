#!/usr/bin/env bash
#
# Tests who can start the claude job in claude.yml. The job has
# secrets. So its if: accepts only the text of an OWNER, MEMBER, or
# COLLABORATOR, and its "Skip fork PRs" step stops a run on a fork PR.
#
# The test checks the workflow text, and it runs the script of the fork step
# with a fake gh. It cannot check how GitHub Actions evaluates the if:.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-claude-job-gate.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
CLAUDE="$WORKFLOW_DIR/claude.yml"

TMPROOT="$(mktemp -d)"
BIN="$TMPROOT/bin"
gh_stub_install "$BIN"

if [ ! -f "$CLAUDE" ]; then
    fail "claude.yml exists" "missing: $CLAUDE"
    harness_report
fi

# roles <object>: prints the role check of the comment, review, or issue.
roles() {
    local a="github.event.$1.author_association"
    echo "($a == 'OWNER' || $a == 'MEMBER' || $a == 'COLLABORATOR')"
}

# The whole if: of the job, with its lines joined by a space. Only this text
# passes, because a changed operator can also open the gate.
WANT_IF="( github.event_name == 'issue_comment' && contains(github.event.comment.body, '@claude') && !contains(github.event.comment.body, '@claude deep-review') && $(roles comment) )"
WANT_IF="$WANT_IF || ( github.event_name == 'pull_request_review_comment' && contains(github.event.comment.body, '@claude') && $(roles comment) )"
WANT_IF="$WANT_IF || ( github.event_name == 'pull_request_review' && contains(github.event.review.body, '@claude') && $(roles review) )"
WANT_IF="$WANT_IF || ( github.event_name == 'issues' && (contains(github.event.issue.body, '@claude') || contains(github.event.issue.title, '@claude')) && $(roles issue) )"

# job_if <file>: prints the if: block of the claude job on one line.
job_if() {
    awk '
        /^  claude:$/ { job = 1; next }
        job && /^    if: \|$/ { on = 1; next }
        on && /^ *$/ { next }
        on && !/^      / { exit }
        on { sub(/^ +/, ""); out = out (out == "" ? "" : " ") $0 }
        END { print out }
    ' "$1"
}

# check_file <file>: prints one line for each problem. Each step after the
# fork step must have the if: that reads its output. The one step before it
# checks an input only.
check_file() {
    if [ "$(job_if "$1")" != "$WANT_IF" ]; then
        echo "the job if: is not the expected text"
    fi
    awk '
        function close_step() {
            if (step != "" && seen && !gated) print "no fork check on the step: " step
            if (step == "Skip fork PRs") { seen = 1; if (id) hasid = 1 }
            else if (step != "" && !seen && step != "Check extra_allowed_tools") print "a step before the fork step: " step
            step = ""; gated = 0; id = 0
        }
        /^          ISSUE_PR: \$\{\{ github\.event\.issue\.pull_request && github\.event\.issue\.number \|\| .. \}\}$/ { issue = 1 }
        /^          REVIEW_PR: \$\{\{ github\.event\.pull_request\.number \}\}$/ { review = 1 }
        /^      - / { close_step(); step = $0; sub(/^      - (name: )?/, "", step) }
        /^        id: fork$/ { id = 1 }
        /^        if: steps\.fork\.outputs\.fork == .false.$/ { gated = 1 }
        END {
            close_step()
            if (!hasid) print "no fork step"
            if (!issue || !review) print "the fork step does not get the PR number"
        }
    ' "$1"
}

out="$(check_file "$CLAUDE")"
if [ -z "$out" ]; then
    pass "claude.yml has the actor check and the fork check"
else
    fail "claude.yml has the actor check and the fork check" "$out"
fi

# mutant <label> <reason> <awk program>
# Changes a copy of claude.yml with the awk program. The check must then
# report <reason>. An unchanged copy is a failure of the case itself.
mutant() {
    local out copy="$TMPROOT/mutant.yml"
    if ! awk "$3" "$CLAUDE" > "$copy"; then
        fail "$1" "awk failed"
        return
    fi
    if cmp -s "$CLAUDE" "$copy"; then
        fail "$1" "the change did not apply"
        return
    fi
    out="$(check_file "$copy")"
    case "$out" in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "expected: $2" "got: ${out:-no problem}" ;;
    esac
}

mutant "no role check on one event fails" "the job if: is not the expected text" \
    '!/github\.event\.review\.author_association/'
# shellcheck disable=SC2016 # awk code, not shell: $0 is the awk line
mutant "no fork step fails" "no fork step" \
    '/^      - / { skip = ($0 ~ /name: Skip fork PRs$/) } !skip'
# shellcheck disable=SC2016 # awk code, not shell: $0 is the awk line
mutant "no fork check on the action step fails" "no fork check on the step: Run Claude Code" \
    '/^      - / { on = ($0 ~ /name: Run Claude Code$/) } !(on && /^        if:/)'

mutant "no PR number for a review event fails" "the fork step does not get the PR number" \
    '!/^          REVIEW_PR:/'

# -------------------------------------------------------- run the fork step
SCRIPT="$TMPROOT/fork.sh"
awk '
    /^      - / { step = ($0 ~ /name: Skip fork PRs$/); on = 0 }
    on && /[^ ]/ && !/^          / { exit }
    on { sub(/^          /, ""); print }
    step && /^        run: \|$/ { on = 1 }
' "$CLAUDE" > "$SCRIPT"
if [ ! -s "$SCRIPT" ]; then
    fail "the script of the fork step exists"
    harness_report
fi
echo '{"isCrossRepository": true}' > "$TMPROOT/fork.json"
echo '{"isCrossRepository": false}' > "$TMPROOT/same.json"

# run_case <label> <want: true, false, or error> <ISSUE_PR> <PR fixture>
#          [REVIEW_PR]
run_case() {
    local got rc
    : > "$TMPROOT/output"
    PATH="$BIN:$PATH" GITHUB_OUTPUT="$TMPROOT/output" REPO=example-org/example-repo \
        ISSUE_PR="$3" REVIEW_PR="${5:-}" STUB_PR_JSON="$4" bash "$SCRIPT" > "$TMPROOT/log" 2>&1
    rc=$?
    got="$(cat "$TMPROOT/output")"
    if [ "$2" = error ]; then
        if [ "$rc" -ne 0 ] && [ -z "$got" ]; then pass "$1"; else fail "$1" "exit $rc, output: $got"; fi
    elif [ "$rc" -eq 0 ] && [ "$got" = "fork=$2" ]; then
        pass "$1"
    else
        fail "$1" "exit $rc, output: $got" "$(cat "$TMPROOT/log")"
    fi
}

run_case "a fork PR gives fork=true" true 7 "$TMPROOT/fork.json"
run_case "a PR of the same repo gives fork=false" false 7 "$TMPROOT/same.json"
run_case "a fork PR in a review event gives fork=true" true "" "$TMPROOT/fork.json" 7
run_case "an issue gives fork=false" false "" ""
run_case "a gh error fails the step" error 7 ""

harness_report
