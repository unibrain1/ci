# shellcheck shell=bash
# The contract that a reader of the review verdict depends on. Source it; do
# not run it. The readers are outside this repo, so these are literals: a
# change to the workflow that breaks them must fail here.

# The last line of a review comment. Groups 4 and 5 are the run and attempt.
# shellcheck disable=SC2034 # read by the tests that source this file
VERDICT_RE='^<!-- claude-review-verdict sha=([0123456789abcdef]{40}) blocking=([0123456789]+) important=([0123456789]+) run=([0123456789]+) attempt=([0123456789]+) -->$'

# The name of the step that a reader looks up in the run attempt.
# verdict_step_name <sha> <blocking> <important>
verdict_step_name() {
    printf 'Verdict sha=%s blocking=%s important=%s' "$1" "$2" "$3"
}
