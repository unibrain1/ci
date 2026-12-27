#!/bin/bash
#
# Tests the self-referential guard of claude-review.yml.
# The review action refuses to run when a workflow file at the PR head differs
# from the copy on the default branch. Then the action writes no execution
# file, and the run has no review. The cause can be a real failure, a branch
# that changed the workflow on purpose, or a base branch with an old copy.
# Each cause needs a different message and a different Gate result.
#
# The step "Check workflow match" finds the cause. It compares blobs at the
# default branch, the head, and the merge base. A lookup that fails counts as
# no answer, so the guard fails closed. The steps "Post review" and "Gate"
# read its result and give the matching message. The test checks four things
# for each of the 3 review jobs:
#   - structure: the steps are in the right order, and the Gate calls gh only
#     in the edited case and in person_label
#   - match: the step gives edited, stale, or none for each blob case
#   - post and gate: each result gives the right comment and exit code. Post
#     review also posts nothing when the Claude step did not run, except for a
#     diff that is too large (test-review-large-diff.sh).
#   - valid output: Post review posts the review with its verdict line for 0
#     and 2 blocking findings. When gh pr comment fails, the step fails and
#     records post_failed, not ok.
#
# The test runs the run: block of each step with a fake gh. It cannot check
# how GitHub Actions runs the workflow.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-review-gate-guard.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
REVIEW="$WORKFLOW_DIR/claude-review.yml"

TMPROOT="$(mktemp -d)"
BIN="$TMPROOT/bin"
gh_stub_install "$BIN"
mkdir -p "$TMPROOT/home" "$TMPROOT/scripts"
printf '[]\n' > "$TMPROOT/execution.json"
# Valid structured output: no findings, and 2 blocking and 1 important.
OUT0='{"summary_markdown":"ok","findings":[],"unread_files":[]}'
OUT2='{"summary_markdown":"ok","unread_files":[],"findings":[
{"severity":"blocking","location":"a:1","title":"t1","detail":"d1"},
{"severity":"blocking","location":"a:2","title":"t2","detail":"d2"},
{"severity":"important","location":"a:3","title":"t3","detail":"d3"}]}'

JOBS="pr-to-milestone-review milestone-review comment-deep-review"
MATCH_NAME="Check workflow match"
HEAD40="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
# Blob fixtures. The workflow keeps only a value that looks like a SHA.
BLOB_M="cccccccccccccccccccccccccccccccccccccccc"
BLOB_H="dddddddddddddddddddddddddddddddddddddddd"
BASE40="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
CALLER=".github/workflows/claude-code-review.yml"
SELF=".github/workflows/claude-review.yml"
WFREF="o/r/$CALLER@refs/heads/x"
URL="https://example.test/o/r/actions/runs/42"

if [ ! -f "$REVIEW" ]; then
    fail "claude-review.yml exists" "missing: $REVIEW"
    harness_report
fi

# step_line <name> <n>: prints the line of the n-th step with this name.
step_line() {
    awk -v want="      - name: $1" -v n="$2" '
        $0 == want { c++; if (c == n) { print NR; exit } }
    ' "$REVIEW"
}

# step_count <name>: prints how many steps have this name.
step_count() {
    awk -v want="      - name: $1" '$0 == want { c++ } END { print c + 0 }' "$REVIEW"
}

# job_of <line>: prints the name of the job that holds the line.
job_of() {
    awk -v l="$1" '
        NR > l { exit }
        /^  [a-z][a-z0-9-]*:$/ { j = $0; sub(/^ +/, "", j); sub(/:$/, "", j) }
        END { print j }
    ' "$REVIEW"
}

# step_text <line>: prints the step that starts at the line, up to the next
# step or job.
step_text() {
    awk -v s="$1" '
        NR == s { on = 1; print; next }
        on && (/^      - / || /^  [a-z]/) { exit }
        on { print }
    ' "$REVIEW"
}

# step_run <line>: prints the run: block of the step, with its indent removed.
# The block ends at the first non-blank line with less indent, such as the
# comment line above the next step.
step_run() {
    awk -v s="$1" '
        NR <= s { next }
        done { next }
        /^      - / || /^  [a-z]/ { done = 1; next }
        on && !/^ *$/ && !/^          / { done = 1; next }
        on { sub(/^          /, ""); print }
        /^        run: \|$/ { on = 1 }
    ' "$REVIEW"
}

# step_script <name> <n>: writes the run: block to a file and prints its path.
step_script() {
    local line f
    line="$(step_line "$1" "$2")"
    f="$TMPROOT/scripts/$(printf '%s' "$1" | tr -c 'A-Za-z0-9\n' '_')-$2.sh"
    [ -n "$line" ] && step_run "$line" > "$f"
    printf '%s' "$f"
}

# Each step must exist 3 times, or the cases below check nothing.
# Each group has its own flag, so a missing match step does not hide a wrong
# Post review or Gate.
steps_ok=1
match_ok=1
post_ok=1
gate_ok=1
for name in "$MATCH_NAME" "Post review" "Gate"; do
    count="$(step_count "$name")"
    if [ "$count" = 3 ]; then
        pass "claude-review.yml has 3 '$name' steps"
    else
        fail "claude-review.yml has 3 '$name' steps" "found $count"
        steps_ok=0
        case "$name" in
            "$MATCH_NAME") match_ok=0 ;;
            "Post review") post_ok=0 ;;
            Gate) gate_ok=0 ;;
        esac
    fi
done

# ---------------------------------------------------------------- structure
if [ "$steps_ok" = 1 ]; then
    n=0
    first_run=""
    for job in $JOBS; do
        n=$((n + 1))
        m="$(step_line "$MATCH_NAME" "$n")"
        p="$(step_line "Post review" "$n")"
        g="$(step_line "Gate" "$n")"
        mtext="$(step_text "$m")"
        ptext="$(step_text "$p")"
        gtext="$(step_text "$g")"

        if [ "$(job_of "$m")" = "$job" ] && [ "$(job_of "$p")" = "$job" ] \
            && [ "$(job_of "$g")" = "$job" ]; then
            pass "$job: match, Post review, and Gate are in this job"
        else
            fail "$job: match, Post review, and Gate are in this job" \
                "jobs: $(job_of "$m") $(job_of "$p") $(job_of "$g")"
        fi

        # The match step needs the outcome of the Claude step, so it must
        # come after it. Post review and the Gate need the match output.
        c="$(awk -v j="$job" -v m="$m" '
            /^  [a-z][a-z0-9-]*:$/ { cur = $0; sub(/^ +/, "", cur); sub(/:$/, "", cur) }
            cur == j && /^        id: claude-review$/ { print NR; exit }
        ' "$REVIEW")"
        if [ -n "$c" ] && [ "$c" -lt "$m" ] && [ "$m" -lt "$p" ] && [ "$p" -lt "$g" ]; then
            pass "$job: order is Claude step, match, Post review, Gate"
        else
            fail "$job: order is Claude step, match, Post review, Gate" \
                "lines: claude=${c:-none} match=$m post=$p gate=$g"
        fi

        if printf '%s\n' "$mtext" | grep -qx '        id: match' \
            && printf '%s\n' "$mtext" | grep -qxE "        if: always\\(\\)( && env\\.LOOKUP_ONLY != 'true')?"; then
            pass "$job: match step has id: match and if: always() (with or without the lookup guard)"
        else
            fail "$job: match step has id: match and if: always() (with or without the lookup guard)"
        fi

        if printf '%s\n' "$mtext" | grep -q 'continue-on-error'; then
            fail "$job: match step has no continue-on-error"
        else
            pass "$job: match step has no continue-on-error"
        fi

        # shellcheck disable=SC2016 # the text is literal workflow text
        want_env='          MATCH_RESULT: ${{ steps.match.outputs.result }}'
        if printf '%s\n' "$ptext" | grep -qxF "$want_env"; then
            pass "$job: Post review reads MATCH_RESULT from the match step"
        else
            fail "$job: Post review reads MATCH_RESULT from the match step"
        fi
        if printf '%s\n' "$gtext" | grep -qxF "$want_env"; then
            pass "$job: Gate reads MATCH_RESULT from the match step"
        else
            fail "$job: Gate reads MATCH_RESULT from the match step"
        fi

        # Each env line must have its exact value. A wrong value passes a
        # run of the step, because the test sets the env itself. These
        # lines are the same in each job. PR_NUM is not the same.
        # test-review-comment-trust.sh checks only that the Post review
        # PR_NUM equals the fetch step PR_NUM of the same job.
        env_bad=""
        NL='
'
        while IFS='|' read -r which line; do
            case "$which" in
                mtext) t="$mtext" ;;
                ptext) t="$ptext" ;;
                gtext) t="$gtext" ;;
                *) env_bad="$env_bad [bad tag $which]"; continue ;;
            esac
            # A shell match, not grep, so the loop starts no process for
            # each line.
            case "$NL$t$NL" in
                *"$NL$line$NL"*) ;;
                *) env_bad="$env_bad [$which $line]" ;;
            esac
        done << 'ENV'
mtext|          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
mtext|          REPO: ${{ github.repository }}
mtext|          HEAD_SHA: ${{ steps.head.outputs.sha }}
mtext|          EXECUTION_FILE: ${{ steps.claude-review.outputs.execution_file }}
mtext|          WF_REF: ${{ github.workflow_ref }}
mtext|          DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}
ptext|          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
ptext|          STRUCTURED_OUTPUT: ${{ steps.claude-review.outputs.structured_output }}
ptext|          HEAD_SHA: ${{ steps.head.outputs.sha }}
ptext|          REPO: ${{ github.repository }}
ptext|          RUN_URL: ${{ github.server_url }}/${{ github.repository }}/actions/runs/${{ github.run_id }}
ptext|          EXECUTION_FILE: ${{ steps.claude-review.outputs.execution_file }}
ptext|          MATCH_PATH: ${{ steps.match.outputs.path }}
ptext|          CLAUDE_OUTCOME: ${{ steps.claude-review.outcome }}
gtext|          VERDICT: ${{ steps.post.outputs.verdict }}
gtext|          BLOCKING: ${{ steps.post.outputs.blocking }}
gtext|          HEAD_SHA: ${{ steps.head.outputs.sha }}
gtext|          EXECUTION_FILE: ${{ steps.claude-review.outputs.execution_file }}
gtext|          DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}
gtext|          MATCH_PATH: ${{ steps.match.outputs.path }}
gtext|          CALLER_PATH: ${{ steps.match.outputs.caller }}
gtext|          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
gtext|          REPO: ${{ github.repository }}
gtext|          EVENT_ACTION: ${{ github.event.action }}
gtext|          LABEL_NAME: ${{ github.event.label.name }}
gtext|          SENDER: ${{ github.event.sender.login }}
gtext|          RUN_URL: ${{ github.server_url }}/${{ github.repository }}/actions/runs/${{ github.run_id }}
ENV
        if [ -z "$env_bad" ]; then
            pass "$job: Post review, Gate, and match steps have the exact env lines"
        else
            fail "$job: Post review, Gate, and match steps have the exact env lines" "missing:$env_bad"
        fi

        # The Gate reads outputs only, except in the edited case, where
        # it reads the changed files, and in person_label, which reads the
        # permission of the label sender. A gh
        # call anywhere else could fail for a reason that has nothing to do
        # with the review.
        grep_gh="$(step_run "$g" | awk '/^person_label\(\) \{$/ { fn = 1 } /^ *edited\)$/ { skip = 1 } !skip && !fn { print } skip && /^ *;;$/ { skip = 0 } fn && /^\}$/ { fn = 0 }' | grep -v '^ *#' | grep -E '(^|[^A-Za-z0-9_./-])gh[[:space:]]' || true)"
        if [ -z "$grep_gh" ] && [ -n "$(step_run "$g")" ]; then
            pass "$job: Gate run: block has no gh call outside the edited case and person_label"
        else
            fail "$job: Gate run: block has no gh call outside the edited case and person_label" "found: $grep_gh"
        fi

        this_run="$(step_run "$m")"
        if [ -z "$this_run" ]; then
            fail "$job: match step has a run: block"
        elif [ -z "$first_run" ]; then
            first_run="$this_run"
            pass "$job: match step has a run: block"
        elif [ "$this_run" = "$first_run" ]; then
            pass "$job: match run: block equals the first job's block"
        else
            fail "$job: match run: block equals the first job's block"
        fi
    done
fi

# -------------------------------------------------------------------- match
# The per-path fake. The shared stub gives one answer for every path. This
# script answers for one path only and passes the other calls (exit 3) to
# the stub. It takes its blobs from XMAIN, XHEAD, and XBASE.
cat > "$TMPROOT/extra.sh" << 'EOF'
#!/bin/bash
case "$2" in
    repos/*/contents/*\?ref=*) ;;
    *) exit 3 ;;
esac
path="${2#*/contents/}"
path="${path%%\?*}"
ref="${2##*\?ref=}"
[ "$path" = "${XPATH:-}" ] || exit 3
if [ "$ref" = main ]; then
    blob="${XMAIN:-}"
elif [ "$ref" = "${STUB_MERGE_BASE_SHA:-}" ]; then
    blob="${XBASE:-}"
else
    blob="${XHEAD:-}"
fi
[ -n "$blob" ] || exit 1
printf '%s\n' "$blob"
EOF
chmod +x "$TMPROOT/extra.sh"

# run_match <script> [VAR=value ...]
# Runs the match step in a clean environment. A later VAR replaces the
# default. It sets MOUT (output), MRC (exit code), MRESULT, MPATH, and MLOG
# (the gh calls).
run_match() {
    local script="$1"
    shift
    rm -f "$TMPROOT/gh.log" "$TMPROOT/gho"
    : > "$TMPROOT/gho"
    MOUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" \
        GH_TOKEN=x REPO=o/r HEAD_SHA="$HEAD40" EXECUTION_FILE= WF_REF="$WFREF" \
        DEFAULT_BRANCH=main GITHUB_OUTPUT="$TMPROOT/gho" STUB_LOG="$TMPROOT/gh.log" \
        STUB_MERGE_BASE_SHA="$BASE40" "$@" bash "$script" 2>&1)"
    MRC=$?
    MRESULT="$(grep '^result=' "$TMPROOT/gho" | tail -1 | cut -d= -f2-)"
    MPATH="$(grep '^path=' "$TMPROOT/gho" | tail -1 | cut -d= -f2-)"
    MLOG="$(cat "$TMPROOT/gh.log" 2>/dev/null || true)"
    MRCOUNT="$(grep -c '^result=' "$TMPROOT/gho" || true)"
}

# out_has <label> <text>: passes when the last match run printed the text.
out_has() {
    case "$MOUT" in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "output lacks [$2]: $MOUT" ;;
    esac
}

# expect_match <label> <result> <path> <script> [VAR=value ...]
expect_match() {
    local label="$1" want="$2" wpath="$3" script="$4"
    shift 4
    run_match "$script" "$@"
    if [ "$MRC" != 0 ]; then
        fail "$label" "exit $MRC: $MOUT"
    elif [ "$MRCOUNT" != 1 ]; then
        fail "$label" "GITHUB_OUTPUT has $MRCOUNT result= lines, not 1"
    elif [ "$MRESULT" != "$want" ] || [ "$MPATH" != "$wpath" ]; then
        fail "$label" "want result=$want path=$wpath, got result=$MRESULT path=$MPATH"
    else
        pass "$label"
    fi
}

if [ "$match_ok" = 1 ]; then
    n=0
    for job in $JOBS; do
        n=$((n + 1))
        s="$(step_script "$MATCH_NAME" "$n")"
        l="match ($job)"

        expect_match "$l: branch edited the caller file gives edited" \
            edited "$CALLER" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"

        expect_match "$l: head has the merge-base copy gives stale" \
            stale "$CALLER" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_H"

        expect_match "$l: equal blobs give none" \
            none "" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_M" STUB_BASE_BLOB="$BLOB_M"

        expect_match "$l: an execution file gives none" \
            none "" "$s" EXECUTION_FILE=/x/execution.json \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
        if [ -z "$MLOG" ]; then
            pass "$l: an execution file makes no gh call"
        else
            fail "$l: an execution file makes no gh call" "calls: $MLOG"
        fi

        expect_match "$l: a failed compare call gives none" \
            none "" "$s" STUB_MERGE_BASE_SHA= \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
        out_has "$l: a failed compare call prints the merge base warning" \
            "Could not get the merge base"

        expect_match "$l: a merge base that is not a SHA gives none" \
            none "" "$s" STUB_MERGE_BASE_SHA=null \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
        out_has "$l: a merge base that is not a SHA prints the merge base warning" \
            "Could not get the merge base"

        # Real gh prints an error body on stdout when a lookup fails. The stub
        # does the same, so a failed lookup is not an empty string.
        expect_match "$l: failed main and merge base lookups give none" \
            none "" "$s" STUB_MERGE_BASE_SHA= \
            STUB_MAIN_BLOB= STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB=
        expect_match "$l: a failed main lookup gives none" \
            none "" "$s" \
            STUB_MAIN_BLOB= STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
        expect_match "$l: a blob that is not a SHA gives none" \
            none "" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB=null STUB_BASE_BLOB="$BLOB_M"

        expect_match "$l: no blob at the head gives none" \
            none "" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB= STUB_BASE_BLOB="$BLOB_M"

        expect_match "$l: no blob at the merge base gives none" \
            none "" "$s" STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB=

        expect_match "$l: a bad WF_REF gives none" \
            none "" "$s" WF_REF=o/r/foo@x \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
        out_has "$l: a bad WF_REF prints a ::warning::" "::warning::Could not parse a workflow path"
        if [ -z "$MLOG" ]; then
            pass "$l: a bad WF_REF makes no gh call"
        else
            fail "$l: a bad WF_REF makes no gh call" "calls: $MLOG"
        fi

        # Only claude-review.yml differs. The caller file is the same on
        # both refs.
        expect_match "$l: only claude-review.yml edited gives edited for it" \
            edited "$SELF" "$s" STUB_EXTRA="$TMPROOT/extra.sh" XPATH="$SELF" \
            XMAIN="$BLOB_M" XHEAD="$BLOB_H" XBASE="$BLOB_M" \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_M" STUB_BASE_BLOB="$BLOB_M"

        # The caller path comes first, and stale ends the loop.
        expect_match "$l: stale caller and edited claude-review.yml give stale for the caller" \
            stale "$CALLER" "$s" STUB_EXTRA="$TMPROOT/extra.sh" XPATH="$SELF" \
            XMAIN="$BLOB_M" XHEAD="$BLOB_H" XBASE="$BLOB_M" \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_H"

        # The edited caller must not hide a stale claude-review.yml.
        expect_match "$l: edited caller and stale claude-review.yml give stale for claude-review.yml" \
            stale "$SELF" "$s" STUB_EXTRA="$TMPROOT/extra.sh" XPATH="$SELF" \
            XMAIN="$BLOB_M" XHEAD="$BLOB_H" XBASE="$BLOB_H" \
            STUB_MAIN_BLOB="$BLOB_M" STUB_HEAD_BLOB="$BLOB_H" STUB_BASE_BLOB="$BLOB_M"
    done
fi

# --------------------------------------------------------------- post review
# run_post <script> <posted dir> [VAR=value ...]
# Sets POUT, PRC, and PVERDICT. The run uses an empty STRUCTURED_OUTPUT and
# an empty EXECUTION_FILE unless the call replaces them. CLAUDE_OUTCOME is
# failure, which is the outcome when the action stops before Claude.
# RUN_ID and RUN_ATTEMPT name the run in the verdict line.
run_post() {
    local script="$1" posted="$2"
    shift 2
    rm -rf "$posted" "$TMPROOT/rt"
    mkdir -p "$TMPROOT/rt"
    : > "$TMPROOT/gho"
    POUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" \
        GH_TOKEN=x STRUCTURED_OUTPUT= HEAD_SHA="$HEAD40" PR_NUM=7341 REPO=o/r \
        RUN_URL="$URL" EXECUTION_FILE= MATCH_RESULT= MATCH_PATH= CLAUDE_OUTCOME=failure \
        RUN_ID=4242 RUN_ATTEMPT=2 RUNNER_TEMP="$TMPROOT/rt" GITHUB_OUTPUT="$TMPROOT/gho" \
        STUB_POSTED_DIR="$posted" "$@" bash "$script" 2>&1)"
    PRC=$?
    PVERDICT="$(grep '^verdict=' "$TMPROOT/gho" | tail -1 | cut -d= -f2-)"
}

# posted_count <dir>: prints the number of PR comments that the stub saved.
posted_count() {
    find "$1" -type f -name '*.md' 2> /dev/null | wc -l | tr -d ' '
}

# has <file> <text> <label>: passes when the file has the text.
has() {
    if grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3" "missing: $2"; fi
}

if [ "$post_ok" = 1 ]; then
    n=0
    for job in $JOBS; do
        n=$((n + 1))
        s="$(step_script "Post review" "$n")"
        l="post ($job)"
        posted="$TMPROOT/posted"

        run_post "$s" "$posted" MATCH_RESULT=edited MATCH_PATH="$CALLER"
        if [ "$PRC" = 0 ] && [ "$(posted_count "$posted")" = 0 ] && [ "$PVERDICT" = none ]; then
            pass "$l: edited exits 0, posts no comment, and records verdict none"
        else
            fail "$l: edited exits 0, posts no comment, and records verdict none" \
                "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT: $POUT"
        fi

        run_post "$s" "$posted" MATCH_RESULT=stale MATCH_PATH="$CALLER"
        if [ "$PRC" != 0 ] || [ "$(posted_count "$posted")" != 1 ]; then
            fail "$l: stale posts one comment and exits 0" \
                "exit $PRC, comments $(posted_count "$posted"): $POUT"
        else
            pass "$l: stale posts one comment and exits 0"
            body="$posted/1.md"
            has "$body" "$CALLER" "$l: stale comment names the path"
            has "$body" "If the base branch also has the old copy" \
                "$l: stale comment makes the base-branch copy conditional"
            has "$body" "copy the file from the default branch onto the base branch" \
                "$l: stale comment says to copy the file onto an old base branch"
            has "$body" "update this branch from its base branch" \
                "$l: stale comment says to update the branch from its base"
            has "$body" "Run log: $URL" "$l: stale comment has the run link"
            if [ "$PVERDICT" = none ]; then
                pass "$l: stale writes verdict=none"
            else
                fail "$l: stale writes verdict=none" "verdict: $PVERDICT"
            fi
            if grep -q 'claude-review-verdict' "$body"; then
                fail "$l: stale comment has no verdict line"
            else
                pass "$l: stale comment has no verdict line"
            fi
        fi

        run_post "$s" "$posted" MATCH_RESULT=none
        if [ "$PRC" != 0 ] || [ "$(posted_count "$posted")" != 1 ]; then
            fail "$l: none posts one comment and exits 0" \
                "exit $PRC, comments $(posted_count "$posted"): $POUT"
        else
            pass "$l: none posts one comment and exits 0"
            body="$posted/1.md"
            has "$body" "stopped before it started Claude" \
                "$l: none comment says the action stopped before Claude"
            has "$body" "Run log: $URL" "$l: none comment has the run link"
            if [ "$PVERDICT" = none ]; then
                pass "$l: none writes verdict=none"
            else
                fail "$l: none writes verdict=none" "verdict: $PVERDICT"
            fi
            if grep -q 'claude-review-verdict' "$body"; then
                fail "$l: none comment has no verdict line"
            else
                pass "$l: none comment has no verdict line"
            fi
        fi

        # The Claude step was skipped or cancelled (an earlier step failed,
        # or the run was cancelled). The log of the failed step has the cause.
        for outcome in skipped cancelled; do
            run_post "$s" "$posted" MATCH_RESULT=none CLAUDE_OUTCOME=$outcome
            if [ "$PRC" = 0 ] && [ "$(posted_count "$posted")" = 0 ] && [ "$PVERDICT" = none ]; then
                pass "$l: outcome $outcome posts no comment, exits 0, and writes verdict=none"
            else
                fail "$l: outcome $outcome posts no comment, exits 0, and writes verdict=none" \
                    "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT: $POUT"
            fi
        done

        # Claude ran, so the guard does not apply. The note says that the
        # output was not valid, whatever the match result is.
        run_post "$s" "$posted" MATCH_RESULT=edited MATCH_PATH="$CALLER" \
            CLAUDE_OUTCOME=success EXECUTION_FILE="$TMPROOT/execution.json"
        if [ "$PRC" = 0 ] && [ "$(posted_count "$posted")" = 1 ] && [ "$PVERDICT" = none ] \
            && grep -qF "did not return a valid review" "$posted/1.md"; then
            pass "$l: an execution file and edited post the invalid-review note"
        else
            fail "$l: an execution file and edited post the invalid-review note" \
                "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT: $POUT"
        fi

        # The action can exit 0 with no execution file, so success must
        # post the note too. An empty or unknown result is not edited, so
        # it must not silence the note.
        for case_ in "none success" "|failure" "bogus failure"; do
            mr="${case_%% *}"; oc="${case_##* }"
            [ "$case_" = "|failure" ] && { mr=""; oc=failure; }
            run_post "$s" "$posted" "MATCH_RESULT=$mr" "CLAUDE_OUTCOME=$oc"
            if [ "$PRC" = 0 ] && [ "$(posted_count "$posted")" = 1 ] \
                && grep -qF "stopped before it started Claude" "$posted/1.md"; then
                pass "$l: MATCH_RESULT '$mr' with outcome $oc posts the stopped-before-Claude comment"
            else
                fail "$l: MATCH_RESULT '$mr' with outcome $oc posts the stopped-before-Claude comment" \
                    "exit $PRC, comments $(posted_count "$posted"): $POUT"
            fi
        done

        # Valid output. The verdict line must be the last line of the body,
        # because readers of the verdict read only that line. The gh log must show
        # the PR_NUM and REPO from the env. A fixed number or repo in the
        # run: text sends the review to a different PR.
        for case_ in "0 0 $OUT0" "2 1 $OUT2"; do
            nb="${case_%% *}"; rest="${case_#* }"; ni="${rest%% *}"; out="${rest#* }"
            rm -f "$TMPROOT/ghlog"
            run_post "$s" "$posted" MATCH_RESULT=none CLAUDE_OUTCOME=success \
                EXECUTION_FILE="$TMPROOT/execution.json" "STRUCTURED_OUTPUT=$out" \
                STUB_LOG="$TMPROOT/ghlog"
            want="<!-- claude-review-verdict sha=$HEAD40 blocking=$nb important=$ni run=4242 attempt=2 -->"
            got_b="$(grep '^blocking=' "$TMPROOT/gho" | tail -1 | cut -d= -f2-)"
            last="$(tail -n 1 "$posted/1.md" 2> /dev/null)"
            calls="$(grep -c '^pr comment ' "$TMPROOT/ghlog" 2> /dev/null)"
            good="$(grep -c '^pr comment 7341 --repo o/r --body-file ' "$TMPROOT/ghlog" 2> /dev/null)"
            if [ "$PRC" = 0 ] && [ "$(posted_count "$posted")" = 1 ] && [ "$PVERDICT" = ok ] \
                && [ "$got_b" = "$nb" ] && [ "$last" = "$want" ] \
                && [ "$calls" = 1 ] && [ "$good" = 1 ]; then
                pass "$l: valid output with $nb blocking posts the review and records verdict ok"
            else
                fail "$l: valid output with $nb blocking posts the review and records verdict ok" \
                    "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT, blocking $got_b, last line [$last], gh log: $(tr '\n' ' ' < "$TMPROOT/ghlog" 2> /dev/null): $POUT"
            fi
        done

        # The verdict line names the run. A run ID or attempt
        # that is not a number must not reach the line. Post review then
        # posts nothing and records verdict none.
        for bad in "RUN_ID=abc" "RUN_ID=" "RUN_ATTEMPT=1x" "RUN_ATTEMPT="; do
            run_post "$s" "$posted" MATCH_RESULT=none CLAUDE_OUTCOME=success \
                EXECUTION_FILE="$TMPROOT/execution.json" "STRUCTURED_OUTPUT=$OUT0" "$bad"
            if [ "$PRC" != 0 ] && [ "$(posted_count "$posted")" = 0 ] && [ "$PVERDICT" = none ]; then
                pass "$l: $bad exits non-zero, posts nothing, and records verdict none"
            else
                fail "$l: $bad exits non-zero, posts nothing, and records verdict none" \
                    "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT: $POUT"
            fi
        done

        # A check of the last verdict is not enough. No line of the output
        # can be verdict=ok, not even a line written before the post.
        run_post "$s" "$posted" MATCH_RESULT=none CLAUDE_OUTCOME=success \
            EXECUTION_FILE="$TMPROOT/execution.json" "STRUCTURED_OUTPUT=$OUT0" \
            STUB_GH_FAIL_PR_COMMENT=1
        if [ "$PRC" != 0 ] && [ "$(posted_count "$posted")" = 0 ] && [ "$PVERDICT" = post_failed ] \
            && ! grep -qx 'verdict=ok' "$TMPROOT/gho"; then
            pass "$l: a failed post exits non-zero and records post_failed, not ok"
        else
            fail "$l: a failed post exits non-zero and records post_failed, not ok" \
                "exit $PRC, comments $(posted_count "$posted"), verdict $PVERDICT, output: $(tr '\n' ' ' < "$TMPROOT/gho")"
        fi
    done
fi

# --------------------------------------------------------------------- gate

# The fake gh for the edited case. It answers the changed-file list from
# $STUB_FILES (one path each, already through --jq) and the label sender
# permission from $STUB_PERM. STUB_FILES_FAIL=1 and STUB_PERM_FAIL=1 make
# the call fail.
cat > "$TMPROOT/gate-extra.sh" << 'GATEEXTRA'
#!/bin/bash
case "$2" in
    repos/*/pulls/*/files)
        [ "${STUB_FILES_FAIL:-0}" = 1 ] && exit 1
        case "$*" in
            *previous_filename*)
                [ -n "${STUB_PREV:-}" ] && cat "$STUB_PREV"
                exit 0
                ;;
        esac
        cat "$STUB_FILES"
        exit 0
        ;;
    repos/*/pulls/*)
        [ "${STUB_TOTAL_FAIL:-0}" = 1 ] && exit 1
        if [ -n "${STUB_TOTAL:-}" ]; then printf '%s\n' "$STUB_TOTAL"; else wc -l < "$STUB_FILES" | tr -d ' '; fi
        exit 0
        ;;
    repos/*/collaborators/*/permission)
        [ "${STUB_PERM_FAIL:-0}" = 1 ] && exit 1
        printf '%s\n' "$STUB_PERM"
        exit 0
        ;;
esac
exit 3
GATEEXTRA
chmod +x "$TMPROOT/gate-extra.sh"
printf '%s\n' ".github/workflows/ci.yml" "$CALLER" > "$TMPROOT/files-wf"
printf '%s\n' ".github/workflows/ci.yml" "$CALLER" "src/app.js" > "$TMPROOT/files-code-caller"
printf '%s\n' ".github/workflows/ci.yml" "src/app.js" > "$TMPROOT/files-code-base"
printf '%s\n' "src/app.js" "$SELF" > "$TMPROOT/files-code-self"
: > "$TMPROOT/files-empty"
printf '%s\n' ".github/workflows/ci.yml" ".github/workflows/x.yaml" > "$TMPROOT/files-wf-yaml"
printf '%s\n' ".github/workflows/ci.yml" "docs/x.yml" > "$TMPROOT/files-yml-docs"
printf '%s\n' ".github/workflows/ci.yml" ".github/workflows/sub/x.yml" > "$TMPROOT/files-wf-sub"
printf '%s\n' ".github/workflows/ci.yml" ".github/workflows/x.sh" > "$TMPROOT/files-wf-sh"
printf '%s\n' ".github/workflows/ci.yml" ".github/workflows/x.yml.txt" > "$TMPROOT/files-wf-txt"
printf '%s\n' ".github/workflows/ci.yml" ".github/workflows/new.yml" > "$TMPROOT/files-rename"
printf '%s\n' "src/old.js" > "$TMPROOT/prev-code"

# run_gate <script> [VAR=value ...]
# Sets GOUT and GRC. The defaults are the no-verdict case with no execution
# file.
run_gate() {
    local script="$1"
    shift
    GOUT="$(cd "$TMPROOT" && env -i PATH="$BIN:$PATH" HOME="$TMPROOT/home" \
        VERDICT=none BLOCKING= HEAD_SHA="$HEAD40" EXECUTION_FILE= \
        DEFAULT_BRANCH=main MATCH_RESULT= MATCH_PATH= RUN_URL="$URL" \
        GH_TOKEN=x REPO=o/r PR_NUM=7 CALLER_PATH="$CALLER" EVENT_ACTION=synchronize \
        LABEL_NAME= SENDER= STUB_EXTRA="$TMPROOT/gate-extra.sh" \
        STUB_FILES="$TMPROOT/files-wf" STUB_PERM=write \
        "$@" bash "$script" 2>&1)"
    GRC=$?
}

# gate_expect <label> <exit code> <text that the output must have>...
gate_expect() {
    local label="$1" want_rc="$2" t bad=""
    shift 2
    for t in "$@"; do
        case "$GOUT" in
            *"$t"*) ;;
            *) bad="$bad [$t]" ;;
        esac
    done
    if [ "$GRC" != "$want_rc" ]; then
        fail "$label" "want exit $want_rc, got $GRC: $GOUT"
    elif [ -n "$bad" ]; then
        fail "$label" "output lacks:$bad. Output: $GOUT"
    else
        pass "$label"
    fi
}

if [ "$gate_ok" = 1 ]; then
    n=0
    for job in $JOBS; do
        n=$((n + 1))
        s="$(step_script "Gate" "$n")"
        l="gate ($job)"

        run_gate "$s" VERDICT=ok BLOCKING=0 EXECUTION_FILE="$TMPROOT/execution.json"
        gate_expect "$l: verdict ok with 0 blocking exits 0" 0

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER"
        gate_expect "$l: no verdict and edited exits 0 with a warning" 0 \
            "::warning::" "$CALLER"
        case "$GOUT" in
            *'::error::'*) fail "$l: edited prints no ::error::" "output: $GOUT" ;;
            *) pass "$l: edited prints no ::error::" ;;
        esac

        # The edited case passes only for a PR of workflow files,
        # or with a person-reviewed label from a user who can write.
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-caller"
        if [ "$job" = milestone-review ]; then
            gate_expect "$l: edited, a caller and a code file, no label exits 1" 1 \
                "::error::" "person-reviewed"
            run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-caller" \
                EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=owner-user STUB_PERM=write
            gate_expect "$l: edited, a caller and a code file, a writer label exits 0" 0 "::warning::"
            run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-caller" \
                EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=eve STUB_PERM=read
            gate_expect "$l: edited, a caller and a code file, a non-writer label exits 1" 1 "::error::"
        else
            gate_expect "$l: edited, a caller and a code file exits 1 and says to split the PR" 1 \
                "::error::" "Split the PR"
            run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-caller" \
                EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=owner-user
            gate_expect "$l: edited, a caller and a code file, a label does not pass it" 1 \
                "::error::" "Split the PR"
            run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-self"
            gate_expect "$l: edited, claude-review.yml and a code file exits 1" 1 \
                "::error::" "Split the PR"
        fi

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base"
        gate_expect "$l: edited, a base-only change with a code file and no label exits 1" 1 \
            "::error::" "person-reviewed"

        # The workflow-file test is exact: only .github/workflows/<name>.yml
        # and .yaml count.
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-wf-yaml"
        gate_expect "$l: edited, a .yaml workflow counts as a workflow file" 0 "::warning::"
        for fx in yml-docs wf-sub wf-sh wf-txt; do
            run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-$fx"
            gate_expect "$l: edited, $fx is not a workflow file and exits 1" 1 "::error::"
        done

        # A rename out of a code path into a workflow path is not workflow-only.
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-rename" STUB_PREV="$TMPROOT/prev-code"
        gate_expect "$l: edited, a rename from a code file exits 1" 1 "::error::"

        # The list must match the count that the PR reports (3000 file cap,
        # file names with a line break).
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_TOTAL=3001
        gate_expect "$l: edited, a list shorter than the PR count exits 1" 1 "::error::" "does not match"
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_TOTAL=abc
        gate_expect "$l: edited, a count that is not a number exits 1" 1 "::error::"
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_TOTAL_FAIL=1
        gate_expect "$l: edited, a failed count lookup exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER='a/b' STUB_PERM=write
        gate_expect "$l: edited, a label sender with a bad login exits 1" 1 "::error::"
        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER='' STUB_PERM=write
        gate_expect "$l: edited, a label with no sender exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=owner-user STUB_PERM=write
        gate_expect "$l: edited, a base-only change, a writer label exits 0 with a warning" 0 "::warning::" "owner-user"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=eve STUB_PERM=read
        gate_expect "$l: edited, a label from a user without write exits 1" 1 "::error::" "eve"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=person-reviewed SENDER=owner-user STUB_PERM_FAIL=1
        gate_expect "$l: edited, a failed permission lookup exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=labeled LABEL_NAME=other-label SENDER=owner-user STUB_PERM=write
        gate_expect "$l: edited, another label does not pass" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-code-base" \
            EVENT_ACTION=synchronize LABEL_NAME=person-reviewed SENDER=owner-user STUB_PERM=write
        gate_expect "$l: edited, a label name on a push event does not pass" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES_FAIL=1
        gate_expect "$l: edited, a failed file list lookup exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" STUB_FILES="$TMPROOT/files-empty"
        gate_expect "$l: edited, an empty file list exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=edited MATCH_PATH="$CALLER" PR_NUM='7;x'
        gate_expect "$l: edited, a PR number that is not a number exits 1" 1 "::error::"

        run_gate "$s" MATCH_RESULT=stale MATCH_PATH="$CALLER"
        gate_expect "$l: no verdict and stale exits 1 and says to update the branch" 1 \
            "::error::" "$CALLER" "If the base branch also has the old copy" \
            "onto the base branch" \
            "update this branch from its base branch"

        run_gate "$s" MATCH_RESULT=none
        gate_expect "$l: no verdict, none, and no execution file exits 1" 1 \
            "::error::" "stopped before it started Claude" "$URL"

        run_gate "$s" MATCH_RESULT=none EXECUTION_FILE="$TMPROOT/execution.json"
        gate_expect "$l: no verdict, none, and an execution file exits 1" 1 \
            "::error::No review verdict" "Post review recorded no verdict"

        run_gate "$s"
        gate_expect "$l: an empty MATCH_RESULT with no execution file exits 1" 1 \
            "::error::" "stopped before it started Claude"

        run_gate "$s" MATCH_RESULT=bogus
        gate_expect "$l: an unknown MATCH_RESULT exits 1" 1 "::error::"

        # A verdict from Post review beats the match result.
        run_gate "$s" VERDICT=ok BLOCKING=2 MATCH_RESULT=edited MATCH_PATH="$CALLER" \
            EXECUTION_FILE="$TMPROOT/execution.json"
        gate_expect "$l: blocking findings and edited exit 1" 1 "::error::"

        run_gate "$s" VERDICT=post_failed MATCH_RESULT=edited MATCH_PATH="$CALLER"
        gate_expect "$l: a failed post and edited exit 1" 1 "::error::"
    done
fi

harness_report
