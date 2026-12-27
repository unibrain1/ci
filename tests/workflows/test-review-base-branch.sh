#!/bin/bash
#
# Tests the base-branch rule of claude-review.yml. GitHub counts a skipped job
# as a pass for a required check. So a PR with a base branch that no review job
# accepts must not skip both pull_request jobs. The job that would review the
# head if the base were the default branch runs, and its "Stop a skipped
# review" step fails it.
#
# The test evaluates the two job if: blocks and the BASE_OK env expression of
# each stop step with tests/lib/gha-expr.rb, and runs the run: block of each
# stop step. It cannot check how GitHub Actions itself evaluates them.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-base-branch.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
EXPR="$REAL_REPO/tests/lib/gha-expr.rb"
PRJOB=pr-to-milestone-review
MSJOB=milestone-review

TMPROOT="$(mktemp -d)"

if [ ! -f "$REVIEW" ]; then
    fail "claude-review.yml exists" "missing: $REVIEW"
    harness_report
fi

# wf <job> if|base_ok|run: prints the job if:, or the BASE_OK env value or the
# run: block of the stop step. It exits 1 when the text is not there.
wf() {
    ruby -ryaml -e '
        job = YAML.load_file(ARGV[0])["jobs"][ARGV[1]]
        step = job["steps"].find { |s| s["name"] == "Stop a skipped review" } || {}
        v = { "if" => job["if"], "base_ok" => (step["env"] || {})["BASE_OK"], "run" => step["run"] }[ARGV[2]]
        v ? puts(v) : exit(1)
    ' "$REVIEW" "$1" "$2"
}

# context <event> <action> <base> <head> <actor> <author> <extra bases> <label>
context() {
    jq -n --arg e "$1" --arg a "$2" --arg b "$3" --arg h "$4" --arg actor "$5" \
        --arg author "$6" --arg x "$7" --arg l "$8" '
        {inputs: {extra_base_branches: $x},
         github: {event_name: $e, actor: $actor,
           event: (if $e == "pull_request" then
               {action: $a, label: {name: $l}, repository: {default_branch: "main"},
                pull_request: {base: {ref: $b}, head: {ref: $h}, user: {login: $author}}}
             else {repository: {default_branch: "main"}} end)}}' > "$TMPROOT/ctx.json"
}

# job_state <job>: prints run, skip, or an error text.
job_state() {
    local text out
    text="$(wf "$1" if)" || { echo "no if:"; return; }
    out="$(ruby "$EXPR" "$TMPROOT/ctx.json" "$text" 2>&1)" || { echo "$out"; return; }
    case "$out" in
        true) echo run ;;
        false) echo skip ;;
        *) echo "not a boolean: $out" ;;
    esac
}

# base_ok <job>: prints the value of BASE_OK, or an error text.
base_ok() {
    local text
    text="$(wf "$1" base_ok)" || { echo "no BASE_OK"; return; }
    ruby "$EXPR" "$TMPROOT/ctx.json" "$text" 2>&1
}

# row <label> <pr job> <milestone job> <BASE_OK or -> <context args...>
# BASE_OK counts only in a job that runs.
row() {
    local label="$1" wpr="$2" wms="$3" wok="$4" gpr gms got
    shift 4
    context "$@"
    gpr="$(job_state "$PRJOB")"
    gms="$(job_state "$MSJOB")"
    if [ "$gpr" = "$wpr" ] && [ "$gms" = "$wms" ]; then
        pass "$label: $PRJOB $wpr, $MSJOB $wms"
    else
        fail "$label: $PRJOB $wpr, $MSJOB $wms" "got: $gpr, $gms"
    fi
    [ "$wok" = - ] && return
    if [ "$wpr" = run ]; then
        got="$(base_ok "$PRJOB")"
        if [ "$got" = "$wok" ]; then pass "$label: BASE_OK is $wok in $PRJOB"; else fail "$label: BASE_OK is $wok in $PRJOB" "got: $got"; fi
    fi
    if [ "$wms" = run ]; then
        got="$(base_ok "$MSJOB")"
        if [ "$got" = "$wok" ]; then pass "$label: BASE_OK is $wok in $MSJOB"; else fail "$label: BASE_OK is $wok in $MSJOB" "got: $got"; fi
    fi
}

D='dependabot[bot]'
row "milestone base" run skip true \
    pull_request opened milestone/v1.0.0 issue/1-a dev dev "" ""
row "default base, ordinary head" run skip true \
    pull_request opened main fix/a dev dev "" ""
row "listed base, milestone head" run skip true \
    pull_request opened staging milestone/v1.0.0 dev dev staging ""
row "unexpected base, ordinary head" run skip false \
    pull_request opened feature/x fix/a dev dev "" ""
row "unexpected base, milestone head" skip run false \
    pull_request opened feature/x milestone/v1.0.0 dev dev "" ""
row "unexpected base, Dependabot label event" run skip false \
    pull_request labeled feature/x dependabot/npm/a "$D" "$D" "" dependencies
row "default base, milestone head" skip run true \
    pull_request opened main milestone/v1.0.0 dev dev "" ""
row "listed base in a different case" run skip true \
    pull_request opened Staging fix/a dev dev staging ""
row "accepted base, Dependabot" skip skip - \
    pull_request opened main dependabot/npm/a "$D" "$D" "" ""
row "workflow_dispatch" run skip - \
    workflow_dispatch "" "" "" dev "" "" ""

# ------------------------------------------------------------ stop steps
for job in "$PRJOB" "$MSJOB"; do
    script="$TMPROOT/stop-$job.sh"
    if ! wf "$job" run > "$script"; then
        fail "$job: the stop step has a run: block"
        continue
    fi
    for ok in false true; do
        out="$(env -i PATH="$PATH" PR_TITLE="feat: x" PR_DRAFT=false EVENT_ACTION=opened \
            BASE_OK="$ok" bash -e "$script" 2>&1)"
        rc=$?
        if [ "$ok" = true ]; then
            if [ "$rc" = 0 ]; then pass "$job: BASE_OK=true passes"; else fail "$job: BASE_OK=true passes" "exit $rc: $out"; fi
        else
            case "$rc:$out" in
                "1:::error::"*"base branch"*) pass "$job: BASE_OK=false fails with the base message" ;;
                *) fail "$job: BASE_OK=false fails with the base message" "exit $rc: $out" ;;
            esac
        fi
    done
done

harness_report
