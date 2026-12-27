#!/bin/bash
#
# Tests the too-large diff case of claude-review.yml. GitHub refuses the diff
# of a PR over 20,000 lines or 300 files. The model then cannot read it. So a workflow step,
# "Check the diff size", reads the diff first. On a too-large diff, the model
# does not run, "Post review" posts the cause, and the Gate passes only when a
# person who can write to the repo added the person-reviewed label.
#
# The test runs the run: block of each step with a fake gh. It evaluates the
# env: values with tests/lib/gha-expr.rb, so a wrong wiring fails. It checks
# the text of the Claude step if:. It cannot check the text of the real gh error.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-large-diff.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"
EXPR="$REAL_REPO/tests/lib/gha-expr.rb"
DIFF_STEP="Check the diff size"
HEAD40="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

TMPROOT="$(mktemp -d)"
BIN="$TMPROOT/bin"
gh_stub_install "$BIN"
mkdir -p "$TMPROOT/home"

if [ ! -f "$REVIEW" ]; then
    fail "claude-review.yml exists" "missing: $REVIEW"
    harness_report
fi

printf 'diff --git a/x b/x\n' > "$TMPROOT/small.diff"
# The shape of the gh message for a refused diff.
TOO_LARGE_ERR='could not find pull request diff: HTTP 406: Sorry, the diff exceeded the maximum number of lines (20000) (https://api.github.com/repos/o/r/pulls/7)
PullRequest.diff too_large'
OTHER_ERR='could not find pull request diff: HTTP 502: Server Error (https://api.github.com/repos/o/r/pulls/7)'

# The label sender permission. Every other call goes to the shared stub.
cat > "$TMPROOT/extra.sh" <<'EXTRA'
#!/bin/bash
case "$2" in
    repos/o/r/collaborators/*/permission) printf '%s\n' "$STUB_PERM"; exit 0 ;;
esac
exit 3
EXTRA
chmod +x "$TMPROOT/extra.sh"

# The context for the env: values of the steps.
cat > "$TMPROOT/env-ctx.json" <<'JSON'
{"github": {"repository": "o/r", "event": {"pull_request": {"number": 7}, "issue": {"number": 7}}},
 "secrets": {"GITHUB_TOKEN": "x"},
 "steps": {"ctx": {"outputs": {"pr_number": "7"}}, "diff": {"outputs": {"too_large": "true"}}}}
JSON

# step <job> <step name> <field>: field is run, if, or env.<NAME>. The name
# "@claude" selects the Claude step. Exit 1 when the text is not there.
step() {
    ruby -ryaml -e '
        steps = YAML.load_file(ARGV[0])["jobs"][ARGV[1]]["steps"]
        s = steps.find { |x| ARGV[2] == "@claude" ? x["id"] == "claude-review" : x["name"] == ARGV[2] } or exit(1)
        v = ARGV[3].split(".").reduce(s) { |n, k| n && n[k] }
        v ? puts(v) : exit(1)
    ' "$REVIEW" "$1" "$2" "$3"
}

# run_diff <script> <PR_NUM> <REPO> [VAR=value ...]: sets OUT, RC, and GHO.
run_diff() {
    local script="$1" num="$2" repo="$3"
    shift 3
    : > "$TMPROOT/gho"
    : > "$TMPROOT/gh.log"
    mkdir -p "$TMPROOT/rt"
    OUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" GH_TOKEN=x \
        PR_NUM="$num" REPO="$repo" RUNNER_TEMP="$TMPROOT/rt" GITHUB_OUTPUT="$TMPROOT/gho" \
        STUB_LOG="$TMPROOT/gh.log" "$@" bash -e "$script" 2>&1)"
    RC=$?
    GHO="$(cat "$TMPROOT/gho")"
}

# run_gate <script> [VAR=value ...]: sets OUT and RC.
run_gate() {
    local script="$1"
    shift
    OUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" GH_TOKEN=x \
        REPO=o/r PR_NUM=7 VERDICT=none BLOCKING= HEAD_SHA="$HEAD40" EXECUTION_FILE= \
        DEFAULT_BRANCH=main MATCH_RESULT=none MATCH_PATH= CALLER_PATH= \
        RUN_URL=https://example.test/run TOO_LARGE=true EVENT_ACTION=labeled \
        LABEL_NAME=person-reviewed SENDER=alice STUB_PERM=write \
        STUB_EXTRA="$TMPROOT/extra.sh" "$@" bash -e "$script" 2>&1)"
    RC=$?
}

# gate <label> <pass|fail> <text> <script> [VAR=value ...]
gate() {
    local label="$1" want="$2" text="$3" script="$4" got=fail
    shift 4
    run_gate "$script" "$@"
    [ "$RC" = 0 ] && got=pass
    case "$OUT" in
        *"$text"*) ;;
        *) fail "$label" "output lacks [$text]: $OUT"; return ;;
    esac
    if [ "$got" = "$want" ]; then pass "$label"; else fail "$label" "want $want, exit $RC: $OUT"; fi
}

for job in pr-to-milestone-review milestone-review comment-deep-review; do
    # --- the diff step
    script="$TMPROOT/diff-$job.sh"
    if step "$job" "$DIFF_STEP" run > "$script"; then
        pass "$job: has the '$DIFF_STEP' step"
        num="$(ruby "$EXPR" "$TMPROOT/env-ctx.json" "$(step "$job" "$DIFF_STEP" env.PR_NUM)" 2>&1)"
        repo="$(ruby "$EXPR" "$TMPROOT/env-ctx.json" "$(step "$job" "$DIFF_STEP" env.REPO)" 2>&1)"
        id="$(step "$job" "$DIFF_STEP" id)"
        if [ "$id" = diff ] && [ -n "$(step "$job" "$DIFF_STEP" env.GH_TOKEN)" ]; then
            pass "$job: the diff step has id diff and a GH_TOKEN"
        else
            fail "$job: the diff step has id diff and a GH_TOKEN" "id: $id"
        fi

        run_diff "$script" "$num" "$repo" STUB_PR_DIFF="$TMPROOT/small.diff"
        if [ "$RC" = 0 ] && ! grep -q '^too_large=true' <<< "$GHO" && grep -q '^pr diff 7' "$TMPROOT/gh.log"; then
            pass "$job: a diff that reads is not too large"
        else
            fail "$job: a diff that reads is not too large" "exit $RC, output [$GHO], calls $(cat "$TMPROOT/gh.log"): $OUT"
        fi

        run_diff "$script" "$num" "$repo" STUB_PR_DIFF_ERR="$TOO_LARGE_ERR"
        if [ "$RC" = 0 ] && grep -qx 'too_large=true' <<< "$GHO"; then
            pass "$job: a refused diff sets too_large=true"
        else
            fail "$job: a refused diff sets too_large=true" "exit $RC, output [$GHO]: $OUT"
        fi

        run_diff "$script" "$num" "$repo" STUB_PR_DIFF_ERR="$OTHER_ERR"
        if [ "$RC" != 0 ] && ! grep -q '^too_large=true' <<< "$GHO"; then
            pass "$job: another diff error fails the step"
        else
            fail "$job: another diff error fails the step" "exit $RC, output [$GHO]: $OUT"
        fi
    else
        fail "$job: has the '$DIFF_STEP' step"
    fi

    # --- order and guard
    if ruby -ryaml -e '
        steps = YAML.load_file(ARGV[0])["jobs"][ARGV[1]]["steps"]
        d = steps.index { |s| s["id"] == "diff" }
        c = steps.index { |s| s["id"] == "claude-review" }
        exit(d && c && d < c && !steps[d].key?("continue-on-error") ? 0 : 1)
    ' "$REVIEW" "$job"; then
        pass "$job: the diff step is before the Claude step and can fail the job"
    else
        fail "$job: the diff step is before the Claude step and can fail the job"
    fi
    cond="$(step "$job" @claude if)"
    case "$cond" in
        *"steps.diff.outputs.too_large != 'true'"*) pass "$job: the Claude step skips a too-large diff" ;;
        *) fail "$job: the Claude step skips a too-large diff" "if: ${cond:-none}" ;;
    esac

    # --- wiring of TOO_LARGE
    for name in "Post review" Gate; do
        got="$(ruby "$EXPR" "$TMPROOT/env-ctx.json" "$(step "$job" "$name" env.TOO_LARGE)" 2>&1)"
        if [ "$got" = true ]; then
            pass "$job: $name gets TOO_LARGE from the diff step"
        else
            fail "$job: $name gets TOO_LARGE from the diff step" "got: $got"
        fi
    done

    # --- Post review
    script="$TMPROOT/post-$job.sh"
    step "$job" "Post review" run > "$script"
    rm -rf "$TMPROOT/posted" "$TMPROOT/rt"
    mkdir -p "$TMPROOT/rt"
    : > "$TMPROOT/gho"
    OUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" GH_TOKEN=x \
        REPO=o/r PR_NUM=7 STRUCTURED_OUTPUT= HEAD_SHA="$HEAD40" EXECUTION_FILE= \
        MATCH_RESULT=none MATCH_PATH= CLAUDE_OUTCOME=skipped TOO_LARGE=true \
        RUN_URL=https://example.test/run RUN_ID=4242 RUN_ATTEMPT=1 RUNNER_TEMP="$TMPROOT/rt" \
        GITHUB_OUTPUT="$TMPROOT/gho" STUB_POSTED_DIR="$TMPROOT/posted" bash -e "$script" 2>&1)"
    RC=$?
    body="$TMPROOT/posted/1.md"
    if [ "$RC" = 0 ] && [ -f "$body" ] && [ ! -f "$TMPROOT/posted/2.md" ] \
        && grep -qF '20,000' "$body" && grep -qF 'person-reviewed' "$body" \
        && ! grep -qF 'claude-review-verdict' "$body" && ! grep -qiF 'not read' "$body" \
        && ! grep -qx 'verdict=ok' "$TMPROOT/gho"; then
        pass "$job: Post review posts one note with the cause and no verdict"
    else
        fail "$job: Post review posts one note with the cause and no verdict" \
            "exit $RC, body: $(cat "$body" 2>/dev/null): $OUT"
    fi

    # --- Gate
    script="$TMPROOT/gate-$job.sh"
    step "$job" Gate run > "$script"
    if [ "$job" = comment-deep-review ]; then
        gate "$job: a comment run fails with the cause" fail "20,000" "$script" \
            EVENT_ACTION=created LABEL_NAME=
        continue
    fi
    gate "$job: the label from a writer passes" pass "person-reviewed" "$script"
    gate "$job: the label from a non-writer fails" fail "'read'" "$script" STUB_PERM=read
    gate "$job: a push fails" fail "20,000" "$script" EVENT_ACTION=synchronize LABEL_NAME=
    gate "$job: another label fails" fail "20,000" "$script" LABEL_NAME=bug
    # A diff error that is not "too large" never sets TOO_LARGE, so the label
    # cannot clear it.
    gate "$job: the label does not pass a run with no too-large diff" fail "No review ran" "$script" TOO_LARGE=
    gate "$job: a stale workflow file fails before the label" fail "old copy" "$script" \
        MATCH_RESULT=stale MATCH_PATH=.github/workflows/claude-review.yml
done

harness_report
