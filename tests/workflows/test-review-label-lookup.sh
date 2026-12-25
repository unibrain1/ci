#!/bin/bash
#
# Tests the label rule of the review jobs. Each label event makes
# a new check run of each job on the PR head, and the check rollup shows only
# the newest run of a name. A skipped run would hide a failed run, and GitHub
# counts a skip as a pass.
#   - pr-to-milestone-review and milestone-review run on each label. For a
#     label that is not a review label, LOOKUP_ONLY is true. Then "Check the
#     last review" reads the newest completed run of the job on
#     the head. After a pass, or a failure, LOOKUP_ONLY stays true and each
#     later step skips (no model review). A cancelled run does not count. With
#     no such run, the step writes LOOKUP_ONLY=false to GITHUB_ENV, and the label run
#     does the review.
#   - comment-deep-review runs only on issue_comment, so no label starts it.
#
# The test runs the run: block of "Check the last review" with the gh stub
# and fixture check runs. It cannot check how GitHub Actions evaluates an if:.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-label-lookup.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# shellcheck disable=SC2016 # the expressions are literal workflow text
set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
CALLER="$WORKFLOW_DIR/claude-code-review.yml"
STEP_NAME="Check the last review"
SHA="0123456789abcdef0123456789abcdef01234567"

TMPROOT="$(mktemp -d)"
trap 'rm -rf "$TMPROOT"' EXIT
gh_stub_install "$TMPROOT/bin"

if [ ! -f "$REVIEW" ]; then
    fail "the review workflow exists" "missing: $REVIEW"
    harness_report
fi

# job_text <job>: prints the job, from its key line to the next job.
job_text() {
    awk -v j="  $1:" '
        $0 == j { on = 1; print; next }
        on && /^  [a-z]/ { exit }
        on { print }
    ' "$REVIEW"
}

# job_if <job>: prints the if: expression of the job.
job_if() {
    job_text "$1" | awk '/^    if: \|$/ { on = 1; next } on && /^    [a-z-]+:/ { exit } on { print }'
}

# step_text <job> <step name>: prints the step, up to the next step.
step_text() {
    job_text "$1" | awk -v name="      - name: $2" '
        $0 == name { on = 1; print; next }
        on && /^      - / { exit }
        on { print }
    '
}

# step_ifs <job>: prints "<step name>|<if: value>" for each step.
step_ifs() {
    job_text "$1" | awk '
        /^      - name: / { if (n != "") print n "|" c; n = $0; sub(/^      - name: /, "", n); c = ""; next }
        n != "" && /^        if: / { c = $0; sub(/^        if: /, "", c) }
        END { if (n != "") print n "|" c }
    '
}

# lookup_script <job>: writes the run: block of the lookup step, prints the path.
lookup_script() {
    local f="$TMPROOT/lookup-$1.sh"
    step_text "$1" "$STEP_NAME" | awk '
        /^        run: \|$/ { on = 1; next }
        on { if ($0 ~ /^ *$/ || $0 ~ /^          /) { sub(/^          /, ""); print } else exit }
    ' > "$f"
    printf '%s' "$f"
}

# runs_file <name> <run JSON>...: writes a check-runs fixture, prints the path.
# Each run is "name|status|conclusion|completed_at".
runs_file() {
    local f="$TMPROOT/$1.json"
    shift
    printf '%s\n' "$@" | jq -R 'split("|") | {name: .[0], status: .[1],
        conclusion: (if .[2] == "" then null else .[2] end),
        completed_at: (if .[3] == "" then null else .[3] end)}' \
        | jq -s '{total_count: length, check_runs: .}' > "$f"
    printf '%s' "$f"
}

# run_lookup <script> <job> [VAR=value ...]: runs the step with a new, empty
# GITHUB_ENV file. Sets OUT, RC, and ENV_TEXT.
run_lookup() {
    local script="$1" job="$2"
    shift 2
    : > "$TMPROOT/github-env"
    OUT="$(env -i PATH="$TMPROOT/bin:$PATH" REPO=o/r HEAD_SHA="$SHA" JOB_ID="$job" \
        NEXT_STEP="NEXT-STEP-HINT" GH_TOKEN=x GITHUB_ENV="$TMPROOT/github-env" \
        "$@" bash "$script" 2>&1)"
    RC=$?
    ENV_TEXT="$(cat "$TMPROOT/github-env")"
}

# expect_lookup <label> <exit> <text> <script> <job> [VAR=value ...]
# GITHUB_ENV must hold WANT_ENV after the step. The default is empty, so the
# job stays in lookup mode.
expect_lookup() {
    local label="$1" want="$2" text="$3" script="$4" job="$5" out rc
    shift 5
    run_lookup "$script" "$job" "$@"
    out="$OUT" rc="$RC"
    if [ "$ENV_TEXT" != "${WANT_ENV:-}" ]; then
        fail "$label" "GITHUB_ENV holds [$ENV_TEXT], want [${WANT_ENV:-}]: $out"
        return
    fi
    case "$out" in
        *"$text"*) ;;
        *) fail "$label" "output lacks [$text]: $out"; return ;;
    esac
    if [ "$rc" = "$want" ]; then pass "$label"; else fail "$label" "want exit $want, got $rc: $out"; fi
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

T1=2026-12-01T00:00:00Z
T2=2026-12-02T00:00:00Z
T3=2026-12-03T00:00:00Z

for job in pr-to-milestone-review milestone-review; do
    other=milestone-review
    [ "$job" = milestone-review ] && other=pr-to-milestone-review
    jt="$(job_text "$job")"
    st="$(step_text "$job" "$STEP_NAME")"
    if [ -z "$st" ]; then
        fail "$job: has the '$STEP_NAME' step"
        continue
    fi
    pass "$job: has the '$STEP_NAME' step"

    # ------------------------------------------------ job keys and step order
    if [ "$job" = pr-to-milestone-review ]; then
        has_text "$job: LOOKUP_ONLY is true for a label other than person-reviewed" \
            "LOOKUP_ONLY: \${{ github.event_name == 'pull_request' && github.event.action == 'labeled' && github.event.label.name != 'person-reviewed' && github.run_attempt == 1 }}" "$jt"
    else
        has_text "$job: LOOKUP_ONLY is true for a label other than deep-review and person-reviewed" \
            "LOOKUP_ONLY: \${{ github.event_name == 'pull_request' && github.event.action == 'labeled' && github.event.label.name != 'deep-review' && github.event.label.name != 'person-reviewed' && github.run_attempt == 1 }}" "$jt"
    fi
    has_text "$job: the job grants checks: read" "      checks: read" "$jt"
    has_text "$job: the lookup step runs only in lookup mode" "        if: env.LOOKUP_ONLY == 'true'" "$st"
    has_text "$job: the lookup step names its own job" "          JOB_ID: $job" "$st"
    has_text "$job: the head SHA comes through env" 'HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$st"
    script="$(lookup_script "$job")"
    lacks_text "$job: the run: block has no expression" '${{' "$(cat "$script")"

    # Each step before the lookup runs in lookup mode. Each step after it
    # skips, so no model review starts and the Gate does not run.
    seen=0
    bad=""
    claude_guarded=0
    while IFS='|' read -r name cond; do
        if [ "$name" = "$STEP_NAME" ]; then seen=1; continue; fi
        if [ "$seen" = 0 ]; then
            case "$cond" in *LOOKUP_ONLY*) bad="$bad [$name runs before the lookup but has a LOOKUP_ONLY guard]" ;; esac
            continue
        fi
        case "$cond" in
            *"env.LOOKUP_ONLY != 'true'"*) ;;
            *) bad="$bad [$name: if: $cond]" ;;
        esac
        case "$name" in "Run Claude"*) claude_guarded=1 ;; esac
    done <<< "$(step_ifs "$job")"
    if [ -z "$bad" ]; then pass "$job: each step after the lookup skips in lookup mode"; else fail "$job: each step after the lookup skips in lookup mode" "$bad"; fi
    if [ "$claude_guarded" = 1 ]; then pass "$job: the Claude step comes after the lookup"; else fail "$job: the Claude step comes after the lookup"; fi
    names="$(step_ifs "$job" | cut -d'|' -f1)"
    before="$(printf '%s\n' "$names" | awk -v s="$STEP_NAME" '$0 == s { exit } { print }' | tr '\n' ',')"
    has_text "$job: the stop step runs before the lookup" "Stop a skipped review," "$before"

    # --------------------------------------------------------- the lookup
    # A failed run, then a skipped label run: the check fails.
    f="$(runs_file "$job-fail" "claude-review / $job|completed|failure|$T1" "claude-review / $job|completed|skipped|$T2")"
    expect_lookup "$job: a failed run, then a skipped run: fails" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    expect_lookup "$job: the failure message says what to do" 1 "NEXT-STEP-HINT" "$script" "$job" STUB_CHECK_RUNS="$f"
    # A passed run, then a skipped label run: the check passes.
    f="$(runs_file "$job-pass" "claude-review / $job|completed|success|$T1" "claude-review / $job|completed|skipped|$T2")"
    expect_lookup "$job: a passed run, then a skipped run: passes" 0 "passed" "$script" "$job" STUB_CHECK_RUNS="$f"
    # No completed run, other than skipped or cancelled: the label run reviews.
    f="$(runs_file "$job-skip" "claude-review / $job|completed|skipped|$T1")"
    WANT_ENV="LOOKUP_ONLY=false" expect_lookup "$job: no completed run: does the review" 0 \
        "does the full review" "$script" "$job" STUB_CHECK_RUNS="$f"
    # A step that does not write GITHUB_ENV must not pass the check above.
    grep -v 'GITHUB_ENV' "$script" > "$TMPROOT/no-env-write.sh"
    run_lookup "$TMPROOT/no-env-write.sh" "$job" STUB_CHECK_RUNS="$f"
    if ! cmp -s "$script" "$TMPROOT/no-env-write.sh" && [ "$ENV_TEXT" != "LOOKUP_ONLY=false" ]; then
        pass "$job: a step with no GITHUB_ENV write is seen, so the check can fail"
    else
        fail "$job: a step with no GITHUB_ENV write is seen, so the check can fail" "GITHUB_ENV: $ENV_TEXT"
    fi
    # The newest completed run wins, in any list order.
    f="$(runs_file "$job-newpass" "claude-review / $job|completed|success|$T2" "claude-review / $job|completed|failure|$T1")"
    expect_lookup "$job: a newer pass over an older failure: passes" 0 "passed" "$script" "$job" STUB_CHECK_RUNS="$f"
    f="$(runs_file "$job-newfail" "claude-review / $job|completed|success|$T1" "claude-review / $job|completed|failure|$T2")"
    expect_lookup "$job: a newer failure over an older pass: fails" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    # A run in progress with a later time and a pass must not win.
    f="$(runs_file "$job-inprog2" "claude-review / $job|completed|failure|$T1" "claude-review / $job|in_progress|success|$T3")"
    expect_lookup "$job: a run in progress is ignored, also with a conclusion" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    # The call must ask for every run, with all pages. The stub ignores the
    # query string, so the text is checked.
    has_text "$job: the lookup asks for filter=all" "filter=all" "$st"
    has_text "$job: the lookup reads all pages" "--paginate" "$st"
    has_text "$job: the lookup asks for 100 runs on each page" "per_page=100" "$st"
    # Output that is not JSON fails.
    mkdir -p "$TMPROOT/badbin"
    printf '#!/bin/bash\necho "not json"\n' > "$TMPROOT/badbin/gh"
    chmod +x "$TMPROOT/badbin/gh"
    expect_lookup "$job: output that is not JSON fails" 1 "not valid JSON" "$script" "$job" "PATH=$TMPROOT/badbin:$PATH"
    expect_lookup "$job: the failure message names the way to recover" 1 "re-run the last run that did a review" "$script" "$job" "PATH=$TMPROOT/badbin:$PATH"
    # A run in progress (this label run) does not count.
    f="$(runs_file "$job-inprog" "claude-review / $job|completed|failure|$T1" "claude-review / $job|in_progress||")"
    expect_lookup "$job: a run in progress is ignored" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    # Another job name does not count.
    f="$(runs_file "$job-other" "claude-review / $job|completed|failure|$T1" "claude-review / $other|completed|success|$T3" "claude-review / $job-x|completed|success|$T3")"
    expect_lookup "$job: a pass of another job name does not count" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    f="$(runs_file "$job-bare" "$job|completed|success|$T1")"
    expect_lookup "$job: a bare job name matches" 0 "passed" "$script" "$job" STUB_CHECK_RUNS="$f"
    # A cancelled run has no result. An older failure still counts, and with
    # no other run the label run does the review.
    f="$(runs_file "$job-cancel" "claude-review / $job|completed|failure|$T1" "claude-review / $job|completed|cancelled|$T2")"
    expect_lookup "$job: a failed run, then a cancelled run: fails" 1 "'failure'" "$script" "$job" STUB_CHECK_RUNS="$f"
    f="$(runs_file "$job-only-cancel" "claude-review / $job|completed|cancelled|$T1")"
    WANT_ENV="LOOKUP_ONLY=false" expect_lookup "$job: only a cancelled run: does the review" 0 \
        "does the full review" "$script" "$job" STUB_CHECK_RUNS="$f"
    # A failed lookup fails closed.
    expect_lookup "$job: an API error fails" 1 "could not be read" "$script" "$job" STUB_GH_FAIL=1
    expect_lookup "$job: no fixture (HTTP error) fails" 1 "could not be read" "$script" "$job"
    expect_lookup "$job: a bad head SHA fails" 1 "not a 40-character SHA" "$script" "$job" HEAD_SHA='not-a-sha'
done

# ------------------------------------------------------------- job if:
PRIF="$(job_if pr-to-milestone-review)"
MSIF="$(job_if milestone-review)"
CDIF="$(job_if comment-deep-review)"
has_text "pr-to-milestone-review: a label on a PR that Dependabot did not open runs the job" \
    "github.event.pull_request.user.login != 'dependabot[bot]'" "$PRIF"
has_text "pr-to-milestone-review: the person-reviewed label runs the job" "github.event.label.name == 'person-reviewed'" "$PRIF"
has_text "pr-to-milestone-review: the label clause starts with the event check" "github.event.action != 'labeled' ||" "$PRIF"
has_text "milestone-review: each label runs the job" "github.event.action == 'labeled'" "$MSIF"
lacks_text "milestone-review: no label name limits the job" "github.event.label.name" "$MSIF"
has_text "comment-deep-review: only an issue_comment event runs the job" "github.event_name == 'issue_comment' &&" "$CDIF"
lacks_text "comment-deep-review: no pull_request event runs the job" "pull_request'" "$CDIF"
lacks_text "comment-deep-review: has no lookup step" "$STEP_NAME" "$(job_text comment-deep-review)"

# ---------------------------------------------------------- caller grant
if [ -f "$CALLER" ]; then
    has_text "the caller of this repo grants checks: read" "      checks: read" "$(cat "$CALLER")"
else
    fail "the caller of this repo exists" "missing: $CALLER"
fi
harness_report
