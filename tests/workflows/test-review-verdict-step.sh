#!/bin/bash
#
# Tests the run binding of the review verdict.
#
# Each workflow that posts with GITHUB_TOKEN posts as github-actions[bot].
# So a reader cannot trust the author of a verdict comment alone.
# The verdict line names its run attempt, and a reader looks up the step
# "Verdict sha=<sha> blocking=<n> important=<n>" of that run attempt. This
# test checks the workflow side of that contract in claude-review.yml:
#   - Post review of each of the 3 review jobs gets the run ID and the run
#     attempt through env, not through an expression in run: text.
#   - Its printf writes a line that VERDICT_RE (tests/lib/verdict.sh) accepts,
#     with the run and attempt from env.
#   - The step right after Post review has the Verdict name, from the head
#     step and the Post review outputs, and runs only when the post is ok.
#   - The name, with values, is the name of verdict_step_name.
#   - docs/ci-workflows.md records where a reader finds the verdict.
#
# The test cannot check how GitHub Actions renders the step name. The
# owner checks that in a sandbox repo.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-verdict-step.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/verdict.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
DOC="$REAL_REPO/docs/ci-workflows.md"

TMPROOT="$(mktemp -d)"

if [ ! -f "$REVIEW" ]; then
    fail "claude-review.yml exists" "missing: $REVIEW"
    harness_report
fi

# The expected text. The single quotes keep ${{ }} literal.
# shellcheck disable=SC2016 # literal workflow text
WANT_NAME='Verdict sha=${{ steps.head.outputs.sha }} blocking=${{ steps.post.outputs.blocking }} important=${{ steps.post.outputs.important }}'
WANT_IF="always() && steps.post.outputs.verdict == 'ok'"
# The same condition with the lookup guard. It skips the step
# on a label that is not a review label.
WANT_IF_GUARD="$WANT_IF && env.LOOKUP_ONLY != 'true'"
# shellcheck disable=SC2016 # literal workflow text
WANT_RUN_ID='${{ github.run_id }}'
# shellcheck disable=SC2016 # literal workflow text
WANT_RUN_ATTEMPT='${{ github.run_attempt }}'

# step_field <job> <step name> <field>: prints one field of a step as JSON.
# <field> "next.name" and "next.if" read the step after the named step.
step_field() {
    ruby -ryaml -rjson -e '
        wf = YAML.safe_load(File.read(ARGV[0]), aliases: true)
        steps = wf.fetch("jobs").fetch(ARGV[1]).fetch("steps")
        i = steps.index { |s| s["name"] == ARGV[2] }
        exit 3 if i.nil?
        f = ARGV[3]
        v = case f
            when "next.name" then steps[i + 1] && steps[i + 1]["name"]
            when "next.if" then steps[i + 1] && steps[i + 1]["if"]
            when "run" then steps[i]["run"]
            else steps[i].fetch("env", {})[f]
            end
        puts JSON.generate(v)
    ' "$REVIEW" "$1" "$2" "$3"
}

for job in pr-to-milestone-review milestone-review comment-deep-review; do
    # --- Post review gets the run ID and attempt through env ---------------
    run_id="$(step_field "$job" "Post review" RUN_ID)"
    run_attempt="$(step_field "$job" "Post review" RUN_ATTEMPT)"
    if [ "$run_id" = "\"$WANT_RUN_ID\"" ] && [ "$run_attempt" = "\"$WANT_RUN_ATTEMPT\"" ]; then
        pass "$job: Post review gets RUN_ID and RUN_ATTEMPT through env"
    else
        fail "$job: Post review gets RUN_ID and RUN_ATTEMPT through env" \
            "RUN_ID: $run_id" "RUN_ATTEMPT: $run_attempt"
    fi

    # --- The run: text has no run ID expression ----------------------------
    step_field "$job" "Post review" run | ruby -rjson -e 'print JSON.parse(STDIN.read)' > "$TMPROOT/$job.run"
    if grep -q 'github.run_id\|github.run_attempt' "$TMPROOT/$job.run"; then
        fail "$job: the Post review run: text has no run expression" \
            "$(grep -n 'github.run_' "$TMPROOT/$job.run")"
    else
        pass "$job: the Post review run: text has no run expression"
    fi

    # --- The printf writes a line that each VERDICT_RE accepts ------------
    # Take the verdict printf (two lines) from the run: text and run it with
    # fixture values. A printf that loses run= or attempt= fails here.
    awk "/printf '<!-- claude-review-verdict/ { print; getline; print }" "$TMPROOT/$job.run" \
        > "$TMPROOT/$job.printf"
    SHA="9fceb02d0ae598e95dc970b74767f19372d61af8"
    line="$(cd "$TMPROOT" && BODY_FILE="$TMPROOT/$job.body" HEAD_SHA="$SHA" BLOCKING=2 \
        IMPORTANT=1 RUN_ID=777 RUN_ATTEMPT=3 bash -c ". '$TMPROOT/$job.printf'" && cat "$TMPROOT/$job.body")"
    want_line="<!-- claude-review-verdict sha=$SHA blocking=2 important=1 run=777 attempt=3 -->"
    if [ "$line" = "$want_line" ]; then
        pass "$job: Post review writes sha, counts, run and attempt"
    else
        fail "$job: Post review writes sha, counts, run and attempt" "got:  [$line]" "want: [$want_line]"
    fi
    if [[ $line =~ $VERDICT_RE ]] && [ "${BASH_REMATCH[4]}" = 777 ] && [ "${BASH_REMATCH[5]}" = 3 ]; then
        pass "$job: VERDICT_RE reads the run and attempt"
    else
        fail "$job: VERDICT_RE reads the run and attempt" "line: [$line]"
    fi

    # --- The Verdict step follows Post review ------------------------------
    name="$(step_field "$job" "Post review" next.name)"
    cond="$(step_field "$job" "Post review" next.if)"
    if [ "$name" = "\"$WANT_NAME\"" ] && { [ "$cond" = "\"$WANT_IF\"" ] || [ "$cond" = "\"$WANT_IF_GUARD\"" ]; }; then
        pass "$job: the Verdict step follows Post review and runs only on a posted verdict"
    else
        fail "$job: the Verdict step follows Post review and runs only on a posted verdict" \
            "name: $name" "if: $cond"
    fi
done

# --- The rendered name is the name that a reader looks up -------------------
# Put fixture values in the expressions, as Actions does.
# shellcheck disable=SC2016 # literal workflow text
RENDERED="$(printf '%s' "$WANT_NAME" | sed -e 's/\${{ steps.head.outputs.sha }}/S/' \
    -e 's/\${{ steps.post.outputs.blocking }}/B/' -e 's/\${{ steps.post.outputs.important }}/I/')"
if [ "$RENDERED" = "$(verdict_step_name S B I)" ]; then
    pass "the Verdict step name renders as verdict_step_name"
else
    fail "the Verdict step name renders as verdict_step_name" "rendered: [$RENDERED]"
fi

# --- The doc records where a reader finds the verdict ---------------------
if grep -q 'Verdict sha=<sha> blocking=<n> important=<n>' "$DOC" \
    && grep -q 'run=<run ID> attempt=<n>' "$DOC"; then
    pass "docs/ci-workflows.md names the Verdict step and the run= field"
else
    fail "docs/ci-workflows.md names the Verdict step and the run= field" "file: $DOC"
fi

harness_report
