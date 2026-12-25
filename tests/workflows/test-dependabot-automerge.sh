#!/bin/bash
#
# Tests .github/workflows/dependabot-automerge.yml.
#
# Checks:
#   - structure: parses, top permissions are empty, the job runs only for
#     dependabot[bot] as actor and PR author, each uses: is a full commit SHA
#     with a version comment, no run: text holds a ${{ }} expression
#   - decide: the run: block of the "Decide" step, run with the values that
#     dependabot/fetch-metadata gives. The cases have the shape of real Dependabot
#     PRs.
#   - merge: the run: block of the wait step, run with a stub gh. It merges
#     only when each required check passes. It reads required_checks from the
#     base branch, then the branch protection, and merges nothing with no name.
#   - gh errors: a failed gh call fails the job with the gh message. HTTP 404
#     for project.md and "no checks reported" are not failures
#   - default doc: the exclude row of the docs equals the workflow default,
#     and the docs name the two actions that are not in it
#   - docs: docs/ci-workflows.md has a section for the workflow
#
# Break-it controls: each check also runs against a broken scratch copy of
# the workflow, and it must fail there with the reason of that check.
#
# Usage: bash tests/workflows/test-dependabot-automerge.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# The single quotes hold literal ${{ }} and $( ) on purpose.
# shellcheck disable=SC2016

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${WORKFLOW:-$REAL_REPO/.github/workflows/dependabot-automerge.yml}"
CI_DOC="${CI_DOC:-$REAL_REPO/docs/ci-workflows.md}"
CI_CALLER="${CI_CALLER:-$REAL_REPO/.github/workflows/dependabot-merge.yml}"

TMPROOT="$(mktemp -d)"
mkdir -p "$TMPROOT/bin"
gh_stub_install "$TMPROOT/bin"

if [ ! -f "$WORKFLOW" ] || [ ! -f "$CI_DOC" ]; then
    fail "input files exist" "workflow: $WORKFLOW" "doc: $CI_DOC"
    harness_report
fi

# Ruby (YAML 1.1) reads the key `on` as true, so the helper maps it back.
cat > "$TMPROOT/facts.rb" <<'RUBY'
require "yaml"
require "json"
doc = YAML.safe_load(File.read(ARGV[0]))
on = doc["on"] || doc[true] || {}
inputs = (on["workflow_call"] || {})["inputs"] || {}
job = (doc["jobs"] || {})["automerge"] || {}
steps = job["steps"] || []
puts JSON.generate(
  "inputs" => inputs,
  "top_permissions" => doc["permissions"],
  "concurrency" => doc["concurrency"],
  "job_if" => job["if"],
  "job_permissions" => job["permissions"],
  "steps" => steps,
  "job_ids" => (doc["jobs"] || {}).keys
)
RUBY

facts() { ruby "$TMPROOT/facts.rb" "$1" 2>/dev/null; }

# step_run <yml> <step name>: the run: text of the step.
step_run() { facts "$1" | jq -r --arg n "$2" '.steps[] | select(.name == $n) | .run // ""'; }

DECIDE="Decide"
WAIT="Wait for the required checks, then merge"

check_structure() {
    local f
    f="$(facts "$1")" || { echo "YAML does not parse"; return 1; }
    [ "$(echo "$f" | jq -c '.job_ids')" = '["automerge"]' ] || { echo "job ids are $(echo "$f" | jq -c '.job_ids')"; return 1; }
    [ "$(echo "$f" | jq -c '.top_permissions')" = '{}' ] || { echo "top permissions are not empty"; return 1; }
    local jif
    jif="$(echo "$f" | jq -r '.job_if')"
    case "$jif" in *"github.actor == 'dependabot[bot]'"*) ;; *) echo "job if: does not test the actor"; return 1 ;; esac
    case "$jif" in *"github.event.pull_request.user.login == 'dependabot[bot]'"*) ;; *) echo "job if: does not test the PR author"; return 1 ;; esac
    [ "$(echo "$f" | jq -r '.job_permissions["contents"]')" = "write" ] || { echo "job needs contents: write"; return 1; }
    [ "$(echo "$f" | jq -r '.job_permissions["pull-requests"]')" = "write" ] || { echo "job needs pull-requests: write"; return 1; }
    [ "$(echo "$f" | jq -r '.job_permissions["checks"]')" = "read" ] || { echo "job needs checks: read"; return 1; }
    [ "$(echo "$f" | jq -r '.job_permissions["statuses"]')" = "read" ] || { echo "job needs statuses: read"; return 1; }
    # gh pr checks reads the workflow run of each check. Without this scope it
    # fails with "Resource not accessible by integration".
    [ "$(echo "$f" | jq -r '.job_permissions["actions"]')" = "read" ] || { echo "job needs actions: read"; return 1; }
    [ "$(echo "$f" | jq -r '.concurrency["cancel-in-progress"]')" = "true" ] || { echo "concurrency needs cancel-in-progress: true"; return 1; }
    [ "$(echo "$f" | jq -r '.concurrency.group')" = 'dependabot-automerge-${{ github.event.pull_request.number }}' ] \
        || { echo "concurrency group is not one for each PR"; return 1; }
    local pat
    for pat in unibrain1/ci anthropics/claude-code-action trufflesecurity/trufflehog dependabot/fetch-metadata "docker/*"; do
        case " $(echo "$f" | jq -r '.inputs.exclude.default') " in
            *" $pat"*) ;;
            *) echo "exclude default lacks $pat"; return 1 ;;
        esac
    done
    local bad
    bad="$(grep -nE '^[[:space:]]*(-[[:space:]]+)?uses:' "$1" | grep -vE 'uses: [^@]+@[0-9a-f]{40} # v[0-9]' || true)"
    [ -z "$bad" ] || { echo "uses: without a full SHA and a version comment: $bad"; return 1; }
    if echo "$f" | jq -r '.steps[] | .run // ""' | grep -q '\${{'; then
        echo "a run: block holds a \${{ }} expression"; return 1
    fi
    return 0
}

# decide <ecosystem> <update-type> <dependency-names> [exclude]: prints merge=...
decide() {
    local script="$TMPROOT/decide.sh" out="$TMPROOT/decide.out"
    : > "$out"
    ECOSYSTEM="$1" UPDATE_TYPE="$2" DEPENDENCIES="$3" EXCLUDE="${4-$DEFAULT_EXCLUDE}" GITHUB_OUTPUT="$out" \
        bash -e "$script" > "$TMPROOT/decide.log" 2>&1 < /dev/null || { echo "Decide exit $?"; return 1; }
    cat "$out"
}

# check_decide <yml>
check_decide() {
    local label want eco type deps excl got
    DEFAULT_EXCLUDE="$(facts "$1" | jq -r '.inputs.exclude.default')"
    step_run "$1" "$DECIDE" > "$TMPROOT/decide.sh"
    [ -s "$TMPROOT/decide.sh" ] || { echo "no Decide step"; return 1; }
    # label|merge|ecosystem|update-type|dependencies|exclude
    while IFS='|' read -r label want eco type deps excl; do
        got="$(decide "$eco" "$type" "$deps" "${excl:-$DEFAULT_EXCLUDE}")" || { echo "$label: $got"; return 1; }
        [ "$got" = "merge=$want" ] || { echo "$label: wanted merge=$want, got '$got'"; return 1; }
    done <<'CASES'
actions group|true|github_actions|version-update:semver-minor|actions/checkout, actions/setup-node|
setup-uv patch|true|github_actions|version-update:semver-patch|astral-sh/setup-uv|
actions major merges|true|github_actions|version-update:semver-major|actions/checkout|
upload-artifact merges|true|github_actions|version-update:semver-minor|actions/upload-artifact|
ci pin stays manual|false|github_actions|version-update:semver-minor|unibrain1/ci/.github/workflows/x.yml|
ci pin inside a group|false|github_actions|version-update:semver-patch|actions/checkout, unibrain1/ci|
uv minor|true|uv|version-update:semver-minor|httpx2|
uv patch group|true|uv|version-update:semver-patch|httpx2, pydantic|
npm patch|true|npm_and_yarn|version-update:semver-patch|@anthropic-ai/claude-code|
docker patch|true|docker_compose|version-update:semver-patch|portainer/portainer-ce|
latest to latest|false|docker_compose||gibz104/spoolmansync|
docker version tag|false|docker_compose||linuxserver/bookstack|
npm major|false|npm_and_yarn|version-update:semver-major|react-chartjs-2|
exclude of a name from a list|false|github_actions|version-update:semver-patch|anthropics/claude-code-action|unibrain1/ci* anthropics/claude-code-action
exclude split on commas|false|npm_and_yarn|version-update:semver-patch|left-pad|foo, left-pad
exclude ignores case|false|github_actions|version-update:semver-minor|UniBrain1/CI|
a longer name is no match|true|npm_and_yarn|version-update:semver-patch|foo/unibrain1/ci|
CASES
    return 0
}

cat > "$TMPROOT/extra" <<'EXTRA'
#!/bin/bash
all="$*"
case "$all" in
    "api repos/"*"/contents/.claude/project.md?ref="*)
        [ -z "${WARN:-}" ] || echo "warning: a new gh release is available" >&2
        [ -z "${FAIL_API:-}" ] || { echo "$FAIL_API" >&2; exit 1; }
        if [ ! -f "$T/pm.md" ]; then
            printf '{"message":"Not Found","status":"404"}'
            echo "gh: Not Found (HTTP 404)" >&2
            exit 1
        fi
        base64 < "$T/pm.md" | fold -w 40
        exit 0 ;;
    "pr checks"*"--required"*)
        # $T/req holds the JSON of gh. Run the --jq text of the call on it,
        # as gh does, so that a wrong join shows.
        [ -z "${WARN:-}" ] || echo "warning: a new gh release is available" >&2
        [ -z "${FAIL_REQ:-}" ] || { echo "$FAIL_REQ" >&2; exit 1; }
        [ -f "$T/req" ] || { echo "no required checks reported on the 'dependabot/x' branch" >&2; exit 1; }
        filter=""
        while [ "$#" -gt 0 ]; do
            [ "$1" = "--jq" ] && { filter="$2"; break; }
            shift
        done
        [ -n "$filter" ] || exit 1
        jq -r "$filter" < "$T/req" || { echo "stub: jq failed on: $filter" >&2; exit 1; }
        exit 0 ;;
    "pr checks"*"--json name,bucket"*)
        n=0; [ -f "$T/counter" ] && n="$(cat "$T/counter")"
        n=$((n + 1)); echo "$n" > "$T/counter"
        # A script with no time limit would poll for ever. Stop it.
        [ "$n" -le 60 ] || { kill -9 "$(cat "$T/pid")"; exit 1; }
        [ -z "${WARN:-}" ] || echo "warning: a new gh release is available" >&2
        [ -z "${FAIL_JSON:-}" ] || { echo "$FAIL_JSON" >&2; exit 1; }
        f="$T/checks-$n.json"
        [ -f "$f" ] || f="$(ls "$T"/checks-*.json | sort | tail -1)"
        # The content NONE is the answer of gh for a PR with no check yet.
        if [ "$(cat "$f")" = NONE ]; then
            echo "no checks reported on the 'dependabot/x' branch" >&2
            exit 1
        fi
        cat "$f"
        # $T/rc-<n> holds the exit status of poll <n>. Some gh versions give 8 for pending.
        [ ! -f "$T/rc-$n" ] || exit "$(cat "$T/rc-$n")"
        exit 0 ;;
    "pr merge"*) exit 0 ;;
esac
exit 3
EXTRA
chmod +x "$TMPROOT/extra"

# merge_case <project.md text|-> <branch protection JSON|-> <checks json 1> [checks json 2 ...]
# Sets MERGE_RC and prints nothing. The stub log is in $TMPROOT/gh.log.
MERGE_RC=0
merge_case() {
    local script="$TMPROOT/wait.sh" pm="$1" req="$2" i=0 f
    shift 2
    rm -f "$TMPROOT/gh.log" "$TMPROOT"/checks-*.json "$TMPROOT/counter" "$TMPROOT/pm.md" "$TMPROOT/req" "$TMPROOT"/rc-*
    [ -z "${FIRST_RC:-}" ] || echo "$FIRST_RC" > "$TMPROOT/rc-1"
    for f in "$@"; do i=$((i + 1)); printf '%s' "$f" > "$TMPROOT/checks-$i.json"; done
    if [ "$pm" != "-" ]; then printf '%s\n' "$pm" > "$TMPROOT/pm.md"; fi
    if [ "$req" != "-" ]; then printf '%s' "$req" > "$TMPROOT/req"; fi
    PATH="$TMPROOT/bin:$PATH" T="$TMPROOT" FAIL_JSON="${FAIL_JSON:-}" FAIL_API="${FAIL_API:-}" FAIL_REQ="${FAIL_REQ:-}" WARN="${WARN:-}" STUB_EXTRA="$TMPROOT/extra" STUB_LOG="$TMPROOT/gh.log" \
        GH_TOKEN=x REPO=o/r PR=7 HEAD_SHA=abc123 BASE_REF="${BASE_REF:-milestone/v1}" TIMEOUT_MINUTES="${TIMEOUT_MINUTES:-5}" POLL_SECONDS=0 \
        bash -e "$script" > "$TMPROOT/wait.log" 2>&1 < /dev/null &
    echo $! > "$TMPROOT/pid"
    wait "$(cat "$TMPROOT/pid")"
    MERGE_RC=$?
}

merged() { grep -q '^pr merge' "$TMPROOT/gh.log" 2>/dev/null; }
# merged_ok: the job exited 0 and merged. not_merged: it exited 0 and did not.
merged_ok() { [ "$MERGE_RC" -eq 0 ] && merged; }
time_limit_hit() { [ "$MERGE_RC" -eq 1 ] && ! merged; }
not_merged() { [ "$MERGE_RC" -eq 0 ] && ! merged; }

PASS_ALL='[{"name":"lint","bucket":"pass"},{"name":"secrets-scan / trufflehog","bucket":"pass"},{"name":"other","bucket":"fail"}]'
PM_LINE='- required_checks: `lint, secrets-scan / trufflehog`'
COMMA_REQ='[{"name":"Build, Java lint & API tests"},{"name":"JS, HTML, CSS & Markdown"}]'
COMMA_PASS='[{"name":"Build, Java lint & API tests","bucket":"pass"},{"name":"JS, HTML, CSS & Markdown","bucket":"pass"}]'

# check_merge <yml>
check_merge() {
    step_run "$1" "$WAIT" > "$TMPROOT/wait.sh"
    [ -s "$TMPROOT/wait.sh" ] || { echo "no wait step"; return 1; }
    # All names from project.md pass. The extra failing check is not required.
    merge_case "$PM_LINE" - "$PASS_ALL" || return 1
    merged_ok || { echo "all required pass: no merge (rc $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }
    grep -q '^pr merge 7 -R o/r --squash --match-head-commit abc123$' "$TMPROOT/gh.log" \
        || { echo "merge call is wrong: $(grep '^pr merge' "$TMPROOT/gh.log")"; return 1; }
    # A name with spaces and slashes is kept whole.
    merge_case '- required_checks: `site / Build, secrets-scan / trufflehog`' - \
        '[{"name":"site / Build","bucket":"pass"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' || return 1
    merged || { echo "names with spaces and slashes: no merge"; return 1; }
    # One required check failed.
    merge_case "$PM_LINE" - '[{"name":"lint","bucket":"pass"},{"name":"secrets-scan / trufflehog","bucket":"fail"}]' || return 1
    not_merged || { echo "a failed required check: merged or exit $MERGE_RC"; return 1; }
    # A backtick pair around each name works too.
    merge_case '- required_checks: `lint`, `secrets-scan / trufflehog`' - \
        '[{"name":"lint","bucket":"pass"},{"name":"secrets-scan / trufflehog","bucket":"fail"}]' || return 1
    not_merged || { echo "backticks around each name: a name was dropped (merged or exit $MERGE_RC)"; return 1; }
    # A skipped or cancelled check is not a pass.
    merge_case "$PM_LINE" - '[{"name":"lint","bucket":"pass"},{"name":"secrets-scan / trufflehog","bucket":"skipping"}]' || return 1
    not_merged || { echo "a skipped required check: merged or exit $MERGE_RC"; return 1; }
    merge_case "$PM_LINE" - '[{"name":"lint","bucket":"cancel"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' || return 1
    not_merged || { echo "a cancelled required check: merged or exit $MERGE_RC"; return 1; }
    # A rerun with an old failure and a new pass is not clean.
    merge_case "$PM_LINE" - '[{"name":"lint","bucket":"pass"},{"name":"lint","bucket":"fail"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' || return 1
    not_merged || { echo "a lint entry that failed: merged or exit $MERGE_RC"; return 1; }
    # An empty entry in the list is not a name.
    merge_case '- required_checks: `lint,, secrets-scan / trufflehog`' - "$PASS_ALL" || return 1
    merged_ok || { echo "an empty list entry blocks the merge (exit $MERGE_RC)"; return 1; }
    # Pending first, then pass: the job waits and merges.
    merge_case "$PM_LINE" - \
        '[{"name":"lint","bucket":"pending"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' \
        '[{"name":"secrets-scan / trufflehog","bucket":"pass"}]' \
        "$PASS_ALL" || return 1
    merged_ok && [ "$(cat "$TMPROOT/counter")" -ge 3 ] || { echo "pending then pass: no merge, or no wait (rc $MERGE_RC)"; return 1; }
    # Pending to the time limit: exit 1, no merge.
    TIMEOUT_MINUTES=0 merge_case "$PM_LINE" - '[{"name":"lint","bucket":"pending"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' || return 1
    time_limit_hit || { echo "time limit: wanted exit 1 and no merge, got $MERGE_RC"; return 1; }
    grep -q '^::error::' "$TMPROOT/wait.log" || { echo "time limit: no ::error:: line"; return 1; }
    # A required check that never appears is not a pass.
    TIMEOUT_MINUTES=0 merge_case "$PM_LINE" - '[{"name":"lint","bucket":"pass"}]' || return 1
    time_limit_hit || { echo "a required check that never appears: wanted exit 1 and no merge, got exit $MERGE_RC"; return 1; }
    # A failing gh pr checks is not a pass and not a time limit: the job
    # fails at the first call. check_gh_errors has the other error cases.
    FAIL_JSON="gh: simulated failure" TIMEOUT_MINUTES=0 merge_case "$PM_LINE" - "$PASS_ALL" || return 1
    time_limit_hit || { echo "gh pr checks fails: wanted exit 1 and no merge, got exit $MERGE_RC"; return 1; }
    { [ "$(cat "$TMPROOT/counter")" -eq 1 ] && grep -q '^::error::gh pr checks failed (exit 1): gh: simulated failure' "$TMPROOT/wait.log" \
        && ! grep -q 'did not finish' "$TMPROOT/wait.log"; } \
        || { echo "gh pr checks fails: not an immediate failure with the gh message: $(cat "$TMPROOT/wait.log")"; return 1; }
    # No project.md: use the names of the branch protection.
    merge_case - '[{"name":"lint"},{"name":"secrets-scan / trufflehog"}]' "$PASS_ALL" || return 1
    merged_ok || { echo "branch protection names: no merge"; return 1; }
    # A project.md with no required_checks key: use the branch protection.
    merge_case '- test: `x`' '[{"name":"lint"}]' '[{"name":"lint","bucket":"pass"}]' || return 1
    merged || { echo "no key, protection names: no merge"; return 1; }
    # A branch protection name can hold a comma (as in the fixture). It stays
    # one name.
    merge_case - "$COMMA_REQ" "$COMMA_PASS" || return 1
    merged_ok || { echo "protection names with a comma: no merge (rc $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }
    merge_case - "$COMMA_REQ" '[{"name":"Build, Java lint & API tests","bucket":"pass"},{"name":"JS, HTML, CSS & Markdown","bucket":"fail"}]' || return 1
    not_merged || { echo "protection names with a comma, one failed: merged or exit $MERGE_RC"; return 1; }
    # A broken filter also gives no merge. The log must show that the job saw
    # both names and stopped at the failed check.
    grep -q "JS, HTML, CSS & Markdown' did not pass" "$TMPROOT/wait.log" \
        || { echo "protection names with a comma, one failed: no 'did not pass' notice: $(cat "$TMPROOT/wait.log")"; return 1; }
    # No name from either source: no merge, exit 0.
    merge_case - - "$PASS_ALL" || return 1
    not_merged || { echo "no names: merged or exit $MERGE_RC"; return 1; }
    merge_case '- test: `x`' - "$PASS_ALL" || return 1
    not_merged || { echo "no key and no protection: merged or exit $MERGE_RC"; return 1; }
    return 0
}

NO_NAMES='^::notice::Manual merge: this repo has no required check name'

# log_has <pattern>: a line of the job log matches.
log_has() { grep -q -- "$1" "$TMPROOT/wait.log"; }

# check_gh_errors <yml>
check_gh_errors() {
    local msg ref
    step_run "$1" "$WAIT" > "$TMPROOT/wait.sh"
    [ -s "$TMPROOT/wait.sh" ] || { echo "no wait step"; return 1; }

    # A warning on stderr of a successful call does not break the merge.
    WARN=1 merge_case "$PM_LINE" - "$PASS_ALL" || return 1
    merged_ok || { echo "warning on stderr, project.md names: no merge (exit $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }
    WARN=1 merge_case - '[{"name":"lint"}]' "$PASS_ALL" || return 1
    merged_ok || { echo "warning on stderr, protection names: no merge (exit $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }

    # gh api for project.md: only HTTP 404 permits the branch protection. A
    # ref name with 404 in it is in the message of another error.
    while IFS='|' read -r ref msg; do
        BASE_REF="$ref" FAIL_API="$msg" merge_case - '[{"name":"lint"}]' "$PASS_ALL" || return 1
        time_limit_hit || { echo "api error '$msg': wanted exit 1 and no merge, got exit $MERGE_RC"; return 1; }
        grep -qF "::error::gh api failed to read .claude/project.md on the base branch: $msg" "$TMPROOT/wait.log" \
            || { echo "api error '$msg': no ::error:: line with the gh message: $(cat "$TMPROOT/wait.log")"; return 1; }
        ! log_has '^::notice::' || { echo "api error '$msg': a notice"; return 1; }
        ! grep -q '^pr checks' "$TMPROOT/gh.log" || { echo "api error '$msg': the job went on to gh pr checks"; return 1; }
    done <<'API'
milestone/v1|gh: Bad credentials (HTTP 401)
milestone/v1|gh: Resource not accessible by integration (HTTP 403)
milestone/v1|gh: Server Error (HTTP 502)
milestone/v404|gh: HTTP 502: Server Error (https://api.github.com/repos/o/r/contents/.claude/project.md?ref=milestone/v404)
API

    # --required: another error fails the job, before the first poll.
    FAIL_REQ="gh: Server Error (HTTP 502)" merge_case - - "$PASS_ALL" || return 1
    time_limit_hit || { echo "--required error: wanted exit 1 and no merge, got exit $MERGE_RC"; return 1; }
    log_has '^::error::gh pr checks failed (exit 1): gh: Server Error (HTTP 502)' \
        || { echo "--required error: no ::error:: line with the gh message: $(cat "$TMPROOT/wait.log")"; return 1; }
    { [ ! -f "$TMPROOT/counter" ] && ! log_has "$NO_NAMES"; } \
        || { echo "--required error: reported as no required check name"; return 1; }

    # --required: both messages for an empty list give the notice and exit 0.
    for msg in "no required checks reported on the 'dependabot/x' branch" "no checks reported on the 'dependabot/x' branch"; do
        FAIL_REQ="$msg" merge_case - - "$PASS_ALL" || return 1
        { not_merged && log_has "$NO_NAMES"; } \
            || { echo "--required '$msg': wanted the notice and exit 0, got exit $MERGE_RC: $(cat "$TMPROOT/wait.log")"; return 1; }
    done

    # Poll call: "no checks reported" is an empty list, so the job waits.
    merge_case "$PM_LINE" - NONE "$PASS_ALL" || return 1
    { merged_ok && [ "$(cat "$TMPROOT/counter")" -eq 2 ]; } \
        || { echo "poll with no checks yet: no wait and merge (exit $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }
    # Poll call: exit 8 is pending checks, not an error.
    FIRST_RC=8 merge_case "$PM_LINE" - \
        '[{"name":"lint","bucket":"pending"},{"name":"secrets-scan / trufflehog","bucket":"pass"}]' "$PASS_ALL" || return 1
    { merged_ok && [ "$(cat "$TMPROOT/counter")" -eq 2 ]; } \
        || { echo "poll exit 8: no wait and merge (exit $MERGE_RC): $(cat "$TMPROOT/wait.log")"; return 1; }
    # Another exit status fails at once, also with output on stdout.
    FIRST_RC=4 merge_case "$PM_LINE" - "$PASS_ALL" || return 1
    { time_limit_hit && log_has '^::error::gh pr checks failed (exit 4)'; } \
        || { echo "poll exit 4: wanted an immediate failure, got exit $MERGE_RC"; return 1; }

    return 0
}

# check_default_doc <markdown>
check_default_doc() {
    local section want cell
    section="$(awk '/^## `dependabot-automerge.yml`/ { on = 1; next } on && /^## / { exit } on' "$1")"
    want="$(facts "$WORKFLOW" | jq -r '.inputs.exclude.default')"
    [ -n "$want" ] || { echo "the workflow has no exclude default"; return 1; }
    cell="$(printf '%s\n' "$section" | awk -F'|' '$2 ~ /^ *`exclude` *$/ && $3 ~ /^ *string *$/ { gsub(/^ *`|` *$/, "", $4); print $4 }')"
    [ "$cell" = "$want" ] || { echo "the Default cell of exclude is '$cell', the workflow default is '$want'"; return 1; }
    printf '%s' "$section" | tr -s '[:space:]' ' ' \
        | grep -qF '`actions/checkout` and `actions/upload-artifact` are not in the default `exclude` list' \
        || { echo "the section does not name the two actions as not added"; return 1; }
    return 0
}

# check_ci_caller <yml>: this repo's own caller. Its exclude list must keep
# the ci pin, the two secret-holding actions, and fetch-metadata.
check_ci_caller() {
    local j ex pat script="$TMPROOT/caller-decide.sh" out="$TMPROOT/caller-decide.out"
    j="$(ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))' "$1" 2>/dev/null)" \
        || { echo "ci caller does not parse"; return 1; }
    [ "$(echo "$j" | jq -c '.jobs | keys')" = '["dependabot-automerge"]' ] || { echo "ci caller job id is not dependabot-automerge"; return 1; }
    [ "$(echo "$j" | jq -r '.jobs["dependabot-automerge"].uses')" = "./.github/workflows/dependabot-automerge.yml" ] \
        || { echo "ci caller does not call ./.github/workflows/dependabot-automerge.yml"; return 1; }
    for pat in contents:write pull-requests:write checks:read statuses:read actions:read; do
        [ "$(echo "$j" | jq -r --arg k "${pat%%:*}" '.jobs["dependabot-automerge"].permissions[$k]')" = "${pat##*:}" ] \
            || { echo "ci caller permission $pat is missing"; return 1; }
    done
    # With no with: exclude, the job takes the default of the reusable file.
    ex="$(echo "$j" | jq -r --arg d "$(facts "$WORKFLOW" | jq -r '.inputs.exclude.default')" '.jobs["dependabot-automerge"].with.exclude // $d')"
    step_run "$WORKFLOW" "$DECIDE" > "$script"
    for pat in unibrain1/ci/.github/workflows/x.yml anthropics/claude-code-action trufflesecurity/trufflehog dependabot/fetch-metadata docker/login-action docker/build-push-action; do
        : > "$out"
        ECOSYSTEM=github_actions UPDATE_TYPE=version-update:semver-patch DEPENDENCIES="$pat" EXCLUDE="$ex" GITHUB_OUTPUT="$out" \
            bash -e "$script" > /dev/null 2>&1 < /dev/null
        [ "$(cat "$out")" = "merge=false" ] || { echo "ci caller exclude does not hold $pat"; return 1; }
    done
    return 0
}

check_doc() {
    local section
    section="$(awk '/^## `dependabot-automerge.yml`/ { on = 1; next } on && /^## / { exit } on' "$1")"
    [ -n "$section" ] || { echo "no section for dependabot-automerge.yml"; return 1; }
    local term
    for term in exclude required_checks comma 'starts no other workflow' 'unibrain1/ci' 'dependabot-merge.yml'; do
        printf '%s\n' "$section" | grep -q -- "$term" || { echo "doc section does not name: $term"; return 1; }
    done
    return 0
}

run_real() {
    local out
    if out="$("$2" "$3")"; then pass "$1"; else fail "$1" "$out"; fi
}

run_real "structure: permissions, actor guard, SHA pins, no expression in run:" check_structure "$WORKFLOW"
run_real "decide: real Dependabot PR cases, exclude list, update types" check_decide "$WORKFLOW"
run_real "merge: waits for each required check, then squash-merges the head SHA" check_merge "$WORKFLOW"
run_real "gh errors: a failed gh call fails the job with the gh message" check_gh_errors "$WORKFLOW"
run_real "doc: the exclude default and the two actions that are not in it" check_default_doc "$CI_DOC"
run_real "caller: this repo's own caller keeps the exclude patterns" check_ci_caller "$CI_CALLER"
run_real "doc: ci-workflows.md has the dependabot-automerge.yml section" check_doc "$CI_DOC"

# control <label> <function> <file> <reason>
control() {
    local out
    if out="$("$2" "$3")"; then
        fail "control $1: check passed on the broken copy"
        return
    fi
    case "$out" in
        *"$4"*) pass "control $1: check failed as expected" ;;
        *) fail "control $1: check failed for another reason" "wanted: $4" "got: $out" ;;
    esac
}

BROKEN="$TMPROOT/broken.yml"

# mutate_ruby <label> <function> <reason> <ruby-code>: the code reads ARGV[0]
# and writes ARGV[1]. It must call abort when its edit does not apply.
mutate_ruby() {
    local label="$1" fn="$2" reason="$3" err
    rm -f "$BROKEN"
    if ! err="$(ruby -e "$4" "$WORKFLOW" "$BROKEN" 2>&1)"; then
        fail "control $label: the mutation did not apply" "$err"
        return
    fi
    control "$label" "$fn" "$BROKEN" "$reason"
}

# mutate_sed <label> <function> <reason> <sed-arg> ...
mutate_sed() {
    local label="$1" fn="$2" reason="$3"
    shift 3
    rm -f "$BROKEN"
    if ! sed "$@" "$WORKFLOW" > "$BROKEN"; then
        fail "control $label: sed failed"
        return
    fi
    if cmp -s "$BROKEN" "$WORKFLOW"; then
        fail "control $label: the edit changed nothing"
        return
    fi
    control "$label" "$fn" "$BROKEN" "$reason"
}

mutate_sed "drop concurrency" check_structure "concurrency needs" \
    -e '/^concurrency:/,/^  cancel-in-progress: true$/d'
mutate_sed "drop checks: read" check_structure "job needs checks: read" \
    -e '/^      checks: read$/d'
mutate_sed "drop actions: read" check_structure "job needs actions: read" \
    -e '/^      actions: read$/d'
mutate_sed "missing counts as a pass" check_merge "no wait" \
    -e 's/if length == 0 then "missing"/if length == 0 then "pass"/'
mutate_sed "keep the empty entry" check_merge "empty list entry" \
    -e 's/\[ -n "\$trimmed" \] && //'
mutate_sed "drop the actor guard" check_structure "does not test the actor" \
    -e "s/github.actor == 'dependabot\[bot\]'/true/"
mutate_sed "drop the author guard" check_structure "does not test the PR author" \
    -e "s/github.event.pull_request.user.login == 'dependabot\[bot\]'/true/"
mutate_sed "tag instead of SHA" check_structure "without a full SHA" \
    -e 's/dependabot\/fetch-metadata@[0-9a-f]\{40\}/dependabot\/fetch-metadata@v3/'
mutate_sed "expression in run:" check_structure "holds a" \
    -e 's/^          patterns="\${EXCLUDE\/\/,\/ }"$/          patterns="${{ inputs.exclude }}"/'
mutate_sed "no ci pin in the default" check_decide "ci pin stays manual" \
    -e 's/default: "unibrain1\/ci\* /default: "/'
mutate_sed "exclude default is empty" check_structure "exclude default" \
    -e 's/default: "unibrain1\/ci\* [^"]*"/default: "unibrain1\/ci*"/'
mutate_sed "exclude is case-sensitive" check_decide "exclude ignores case" \
    -e '/shopt -s nocasematch/d'
mutate_ruby "keep only the first backtick pair" check_merge "backticks around each name" '
  t = File.read(ARGV[0])
  t2 = t.sub("names=\"${rest//\x27`\x27/}\"") { "rest=\"${rest#*\\`}\"; names=\"${rest%%\\`*}\"" }
  abort "pattern not found" if t2 == t
  File.write(ARGV[1], t2)
'
mutate_sed "merge a major" check_decide "wanted merge=false" \
    -e 's/version-update:semver-patch | version-update:semver-minor)/version-update:semver-patch | version-update:semver-minor | version-update:semver-major | "")/'
mutate_sed "drop the exclude check" check_decide "wanted merge=false" \
    -e 's/if \[\[ "\$dep" == \$pattern \]\]; then/if false; then/'
mutate_sed "no head SHA match" check_merge "merge call is wrong" \
    -e 's/ --match-head-commit "\$HEAD_SHA"//'
mutate_sed "merge on any bucket" check_merge "a failed required check" \
    -e 's/elif any(. == "fail" or . == "cancel" or . == "skipping") then "bad"/elif false then "bad"/'
mutate_sed "skip is a pass" check_merge "skipped required check" \
    -e 's/or . == "skipping"//'
mutate_sed "merge with no names" check_merge "no names: merged" \
    -e 's/^          if \[ "\${#required_names\[@\]}" -eq 0 \]; then$/          if false; then/'
mutate_sed "no time limit" check_merge "time limit" \
    -e 's/if \[ "\$SECONDS" -ge "\$deadline" \]; then/if false; then/'
# A comma join makes one long name of the list, so the first protection case
# fails. The comma case fails on the old comma split. That was
# checked by hand against the old workflow, not by a control.
mutate_sed "comma join of protection names" check_merge "branch protection names: no merge" \
    -e 's/join("\\n")/join(",")/'

# gh error controls. sub_control <label> <reason> <from> <to> [count]: replace
# the literal <from>, which must occur <count> times (default 1).
sub_control() {
    FROM="$3" TO="$4" COUNT="${5:-1}" mutate_ruby "$1" check_gh_errors "$2" '
      t = File.read(ARGV[0])
      from = ENV["FROM"]
      abort "pattern count is #{t.scan(from).size}" unless t.scan(from).size == ENV["COUNT"].to_i
      File.write(ARGV[1], t.gsub(from) { ENV["TO"] })
    '
}
sub_control "api errors fall back" "api error 'gh: Bad credentials" \
    "elif ! grep -q 'HTTP 404' \"\$gh_err\"; then" 'elif false; then'
sub_control "any 404 text falls back" "ref=milestone/v404" "grep -q 'HTTP 404'" "grep -q '404'"
sub_control "--required errors ignored" "--required error" \
    $'2>"$gh_err")" || rc=$?\n            fail_on_gh_checks_error "$rc"\n          fi' \
    $'2>"$gh_err")" || rc=$?\n          fi'
sub_control "poll errors ignored" "poll exit 4" \
    $'fail_on_gh_checks_error "$rc"\n            [ -n "$json" ]' '[ -n "$json" ]'
sub_control "exit 8 is an error" "poll exit 8" '0 | 8) return 0' '0) return 0'
sub_control "empty list is an error" "no required checks reported" \
    'return 0
            echo "::error::gh pr checks failed' 'false
            echo "::error::gh pr checks failed'
sub_control "only the required message" "no checks reported on the" '(required )?' 'required '
sub_control "stderr in the poll output" "warning on stderr, project.md names" \
    $'--json name,bucket 2>"$gh_err")"' '--json name,bucket 2>&1)"'

# Own caller control: the caller sets a short exclude list of its own.
{ cat "$CI_CALLER"; printf '    with:\n      exclude: "unibrain1/ci*"\n'; } > "$BROKEN"
control "short exclude in the caller" check_ci_caller "$BROKEN" "does not hold anthropics/claude-code-action"

# Doc controls.
BROKEN_DOC="$TMPROOT/broken.md"
rm -f "$BROKEN_DOC"
sed 's/^## `dependabot-automerge.yml`/## `other.yml`/' "$CI_DOC" > "$BROKEN_DOC"
if cmp -s "$BROKEN_DOC" "$CI_DOC"; then
    fail "control rename the doc section: the edit changed nothing"
else
    control "rename the doc section" check_doc "$BROKEN_DOC" "no section for dependabot-automerge.yml"
fi

# doc_control <label> <reason> <sed-expression>
doc_control() {
    rm -f "$BROKEN_DOC"
    sed "$3" "$CI_DOC" > "$BROKEN_DOC"
    if cmp -s "$BROKEN_DOC" "$CI_DOC"; then
        fail "control $1: the edit changed nothing"
    else
        control "$1" check_default_doc "$BROKEN_DOC" "$2"
    fi
}
doc_control "shorter default in the docs" "the Default cell of exclude" \
    '/^| `exclude` | string |/s| docker/\*`|`|'
doc_control "no record of the two actions" "does not name the two actions" \
    's/are not in the default$/are in the default/'

harness_report
