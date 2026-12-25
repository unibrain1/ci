#!/bin/bash
#
# Tests container-image.yml, its section in docs/ci-workflows.md, and the
# rule that lets a release start the run.
#
# Checks:
#   - tags: the real Tags run: block gives the exact outputs for each event of
#     the tag table: push, commit, image, version, tags (in order), labels,
#     and build args. A fork PR, a Dependabot PR, and a PR with the input off
#     do not push.
#   - rejects: each other event, ref, release flag, SHA, image, or repository
#     exits 1 with an error and writes no output
#   - release commit, smoke test lookup, smoke test run, Add tags: the real
#     run: block of each step runs with a fake gh and a fake docker
#   - structure: trigger, inputs, jobs, permissions, step order, env:, if:,
#     the build step inputs, and no expression in a run: block
#   - pins: each uses: is a 40-hex SHA with a version comment
#   - doc: the container-image.yml section of docs/ci-workflows.md
#   - release event: no workflow creates a release with the
#     workflow token, because such a release starts no run
#
# Break-it controls: each check also runs against a broken scratch copy, and
# it must fail there, with the reason of that check. A mutation that does not
# apply fails its control.
#
# CONTAINER_IMAGE_YML and CI_DOC point the test at other copies of the files.
#
# Usage: bash tests/workflows/test-container-image.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# The single quotes hold literal ${{ }} and $ text on purpose.
# shellcheck disable=SC2016

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"
# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/gh-stub.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CONTAINER_IMAGE_YML="${CONTAINER_IMAGE_YML:-$REAL_REPO/.github/workflows/container-image.yml}"
CI_DOC="${CI_DOC:-$REAL_REPO/docs/ci-workflows.md}"

TMPROOT="$(mktemp -d)"

if [ ! -f "$CONTAINER_IMAGE_YML" ] || [ ! -f "$CI_DOC" ]; then
    fail "input files exist" "workflow: $CONTAINER_IMAGE_YML" "doc: $CI_DOC"
    harness_report
fi

SHA1="0123456789abcdef0123456789abcdef01234567"
SHA2="fedcba9876543210fedcba9876543210fedcba98"
REPO="owner/app"
IMG="ghcr.io/owner/app"
DIGEST="sha256:1111111111111111111111111111111111111111111111111111111111111111"

# ---------------------------------------------------------------- fakes

BIN="$TMPROOT/bin"
gh_stub_install "$BIN"

# Answers only the two calls of the workflow. Another endpoint fails.
cat > "$TMPROOT/gh-extra" <<'STUB'
#!/usr/bin/env bash
paginate=0 filter="" endpoint=""
[ "${1:-}" = "api" ] || exit 1
shift
while [ $# -gt 0 ]; do
    case "$1" in
        --paginate) paginate=1 ;;
        --jq) filter="$2"; shift ;;
        *) endpoint="$1" ;;
    esac
    shift
done
if [ "$endpoint" = "repos/$FAKE_REPO/compare/main...$FAKE_COMMIT" ]; then
    [ "$FAKE_STATUS" = "error" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    jq -cn --arg s "$FAKE_STATUS" '{status: $s}' | jq -r "$filter"
    exit 0
fi
if [ "$endpoint" = "repos/$FAKE_REPO/releases" ]; then
    [ "${FAKE_RELEASES_FAIL:-0}" = "1" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    jq -r "$filter" "$FAKE_PAGE1" || exit 1
    if [ "$paginate" = "1" ]; then jq -r "$filter" "$FAKE_PAGE2" || exit 1; fi
    exit 0
fi
echo "gh: unexpected endpoint (fake)" >&2
exit 1
STUB

cat > "$BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DOCKER_LOG"
ref="${!#}"
case "$*" in
    "buildx imagetools inspect "*)
        case "$DOCKER_INSPECT" in
            exists) echo "Name: $ref"; exit 0 ;;
            absent) echo "ERROR: $ref: not found" >&2; exit 1 ;;
            *) echo 'ERROR: credential helper: executable file not found in $PATH' >&2; exit 1 ;;
        esac
        ;;
    "buildx imagetools create "*)
        case "$*" in
            *" -t ${DOCKER_FAIL_TAG:-none} "*) echo "ERROR: create failed" >&2; exit 1 ;;
        esac
        exit 0
        ;;
esac
echo "docker: unexpected call (fake)" >&2
exit 1
STUB
chmod +x "$BIN/docker" "$TMPROOT/gh-extra"

# ---------------------------------------------------------------- workflow facts

# Ruby (YAML 1.1) reads the key `on` as true, so the helper maps it back.
cat > "$TMPROOT/facts.rb" <<'RUBY'
require "yaml"
require "json"
doc = YAML.safe_load(File.read(ARGV[0]))
on = doc["on"] || doc[true] || {}
jobs = doc["jobs"] || {}
build = jobs["build"] || {}
steps = (build["steps"] || []).map do |s|
  s.merge("key" => s["name"] || s["uses"].to_s.split("@").first.to_s)
end
lint_steps = (jobs["hadolint"] || {})["steps"] || []
puts JSON.generate(
  "on_keys" => on.is_a?(Hash) ? on.keys : [],
  "inputs" => (on["workflow_call"] || {})["inputs"] || {},
  "top_permissions" => doc["permissions"],
  "job_ids" => jobs.keys,
  "build_needs" => build["needs"],
  "build_permissions" => build["permissions"],
  "hadolint_permissions" => (jobs["hadolint"] || {})["permissions"],
  "steps" => steps,
  "all_runs" => jobs.values.flat_map { |j| (j["steps"] || []).map { |s| s["run"] } }.compact,
  "lint_step" => lint_steps.find { |s| s["uses"].to_s.start_with?("hadolint/hadolint-action@") } || {}
)
RUBY

# facts <yml>: JSON on stdout. Nonzero on a parse error.
facts() { ruby "$TMPROOT/facts.rb" "$1" 2>/dev/null; }

# step_script <yml> <step name>: writes the run: text to $SCRIPT. The step
# name must be unique and the text must not be empty.
step_script() {
    local f
    f="$(facts "$1")" || { echo "YAML does not parse"; return 1; }
    [ "$(echo "$f" | jq --arg n "$2" '[.steps[] | select(.name == $n)] | length')" = "1" ] \
        || { echo "build job needs exactly one '$2' step"; return 1; }
    SCRIPT="$TMPROOT/step.sh"
    echo "$f" | jq -r --arg n "$2" '.steps[] | select(.name == $n) | .run // ""' > "$SCRIPT"
    [ -n "$(tr -d '[:space:]' < "$SCRIPT")" ] || { echo "$2 step has an empty run: block"; return 1; }
}

# ---------------------------------------------------------------- Tags

# run_tags <NAME=value>...: runs the Tags block. Later values win.
run_tags() {
    local gho="$TMPROOT/github_output"
    : > "$gho"
    OUT="$(cd "$TMPROOT" && env GITHUB_OUTPUT="$gho" EVENT="" REF="" SHA="$SHA1" \
        HEAD_SHA="" HEAD_REPO="" PR_AUTHOR="" PUSH_PR_IMAGE=false PRERELEASE="" \
        IMAGE="" REPOSITORY="$REPO" TZ=Pacific/Kiritimati "$@" bash -e "$SCRIPT" 2>&1)"
    RC=$?
    RAW="$(cat "$gho")"
}

out_value() { printf '%s\n' "$RAW" | sed -n "s/^$1=//p"; }
out_block() { printf '%s\n' "$RAW" | awk -v a="$1<<$2" -v b="$2" '$0 == a {on=1; next} $0 == b {on=0} on'; }

# expect_tags <label> <push> <commit> <image> <version> <tags> <NAME=value>...
# <tags> has one tag on each line, in the order of the output.
expect_tags() {
    # push, commit, image, and version are read by name through ${!a}.
    # shellcheck disable=SC2034
    local label="$1" push="$2" commit="$3" image="$4" version="$5" tags="$6"
    local before after created got want repo="$REPO" a
    shift 6
    for a in "$@"; do
        case "$a" in REPOSITORY=*) repo="${a#REPOSITORY=}" ;; esac
    done
    before="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    run_tags "$@"
    after="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ "$RC" -eq 0 ] || { echo "case $label: exit $RC: $OUT"; return 1; }
    for a in push commit image version; do
        got="$(out_value "$a")"
        want="${!a}"
        [ "$got" = "$want" ] || { echo "case $label: $a=$got, wanted $want"; return 1; }
    done
    printf '%s\n' "$RAW" | grep -qx 'tags<<TAGS_EOF' || { echo "case $label: no tags key"; return 1; }
    got="$(out_block tags TAGS_EOF)"
    [ "$got" = "$tags" ] || { echo "case $label: tags are [${got//$'\n'/ }], wanted [${tags//$'\n'/ }]"; return 1; }
    created="$(out_block args ARGS_EOF | sed -n 's/^CREATED=//p')"
    if ! [[ "$created" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
        || [[ "$created" < "$before" || "$created" > "$after" ]]; then
        echo "case $label: CREATED=$created is not the UTC time of the run"
        return 1
    fi
    want="VERSION=$version
REVISION=$commit
CREATED=$created"
    got="$(out_block args ARGS_EOF)"
    [ "$got" = "$want" ] || { echo "case $label: args are [${got//$'\n'/ }]"; return 1; }
    want="org.opencontainers.image.source=https://github.com/$repo
org.opencontainers.image.revision=$commit
org.opencontainers.image.created=$created"
    if [ "$version" != "pr" ]; then
        want="$want
org.opencontainers.image.version=$version"
    fi
    got="$(out_block labels LABELS_EOF)"
    [ "$got" = "$want" ] || { echo "case $label: labels are [${got//$'\n'/ }]"; return 1; }
}

check_events() {
    local pr=(EVENT=pull_request REF=refs/pull/7/merge HEAD_SHA="$SHA2" HEAD_REPO="$REPO" PR_AUTHOR=owner-user)
    local rel=(EVENT=release PRERELEASE=false SHA="$SHA2")
    step_script "$1" Tags || return 1
    expect_tags "PR" false "$SHA1" "$IMG" pr "" "${pr[@]}" || return 1
    expect_tags "PR push" true "$SHA2" "$IMG" pr "$IMG:sha-$SHA2" "${pr[@]}" PUSH_PR_IMAGE=true || return 1
    expect_tags "fork PR" false "$SHA1" "$IMG" pr "" "${pr[@]}" PUSH_PR_IMAGE=true HEAD_REPO=evil/app || return 1
    expect_tags "deleted fork PR" false "$SHA1" "$IMG" pr "" "${pr[@]}" PUSH_PR_IMAGE=true HEAD_REPO= || return 1
    expect_tags "Dependabot PR" false "$SHA1" "$IMG" pr "" "${pr[@]}" PUSH_PR_IMAGE=true 'PR_AUTHOR=dependabot[bot]' || return 1
    expect_tags "main" true "$SHA1" "$IMG" edge "$IMG:edge
$IMG:sha-$SHA1" EVENT=push REF=refs/heads/main || return 1
    expect_tags "release 1.2.3" true "$SHA2" "$IMG" 1.2.3 "$IMG:latest
$IMG:1.2
$IMG:1.2.3" "${rel[@]}" REF=refs/tags/v1.2.3 || return 1
    expect_tags "release 10.0.0" true "$SHA2" "$IMG" 10.0.0 "$IMG:latest
$IMG:10.0
$IMG:10.0.0" "${rel[@]}" REF=refs/tags/v10.0.0 || return 1
    expect_tags "release rc.1" true "$SHA2" "$IMG" 1.2.3-rc.1 "$IMG:1.2.3-rc.1" \
        "${rel[@]}" REF=refs/tags/v1.2.3-rc.1 PRERELEASE=true || return 1
    expect_tags "release rc.10" true "$SHA2" "$IMG" 2.0.0-rc.10 "$IMG:2.0.0-rc.10" \
        "${rel[@]}" REF=refs/tags/v2.0.0-rc.10 PRERELEASE=true || return 1
    expect_tags "uppercase owner" true "$SHA1" "$IMG" edge "$IMG:edge
$IMG:sha-$SHA1" EVENT=push REF=refs/heads/main REPOSITORY=Owner/App || return 1
    expect_tags "image input" true "$SHA1" ghcr.io/owner/other edge "ghcr.io/owner/other:edge
ghcr.io/owner/other:sha-$SHA1" EVENT=push REF=refs/heads/main IMAGE=ghcr.io/Owner/Other || return 1
}

# expect_reject <label> <NAME=value>...
expect_reject() {
    local label="$1"
    shift
    run_tags "$@"
    [ "$RC" -eq 1 ] || { echo "reject case $label: exit $RC, wanted 1"; return 1; }
    [ -z "$RAW" ] || { echo "reject case $label: GITHUB_OUTPUT is not empty"; return 1; }
    case "$OUT" in
        *"::error::"*) ;;
        *) echo "reject case $label: no ::error:: line"; return 1 ;;
    esac
}

check_rejects() {
    local ref
    local pr=(EVENT=pull_request PUSH_PR_IMAGE=true HEAD_REPO="$REPO" PR_AUTHOR=owner-user)
    local main=(EVENT=push REF=refs/heads/main)
    step_script "$1" Tags || return 1
    for ref in refs/tags/v1.2.3 refs/tags/v1.2.3-rc.1 refs/heads/develop \
        refs/heads/main2 refs/heads/main/x "" $'refs/heads/main\nx'; do
        expect_reject "push $ref" EVENT=push REF="$ref" || return 1
    done
    for ref in refs/tags/v1.2.3rc1 refs/tags/v1.2.3.4 refs/tags/v1.2 refs/tags/v01.2.3 \
        refs/tags/v1.02.3 refs/tags/v1.2.03 refs/tags/1.2.3 refs/tags/latest \
        refs/heads/main refs/heads/v1.2.3 "" $'refs/tags/v1.2.3\n'; do
        expect_reject "release $ref" EVENT=release PRERELEASE=false REF="$ref" || return 1
    done
    for ref in refs/tags/v1.2.3-rc1 refs/tags/v1.2.3-rc.1.2 refs/tags/v1.2.3-rc.01 \
        refs/tags/v1.2.3-rc. refs/tags/v1.2.3-beta.1 refs/tags/v1.2.3-RC.1; do
        expect_reject "release $ref" EVENT=release PRERELEASE=true REF="$ref" || return 1
    done
    expect_reject "stable tag, pre-release flag" EVENT=release REF=refs/tags/v1.2.3 PRERELEASE=true || return 1
    expect_reject "rc tag, stable flag" EVENT=release REF=refs/tags/v1.2.3-rc.1 PRERELEASE=false || return 1
    expect_reject "stable tag, no flag" EVENT=release REF=refs/tags/v1.2.3 || return 1
    expect_reject "rc tag, no flag" EVENT=release REF=refs/tags/v1.2.3-rc.1 || return 1
    expect_reject "workflow_dispatch" EVENT=workflow_dispatch REF=refs/heads/main || return 1
    expect_reject "pull_request_target" "${pr[@]}" EVENT=pull_request_target REF=refs/heads/main HEAD_SHA="$SHA2" || return 1
    expect_reject "empty event" REF=refs/heads/main || return 1
    expect_reject "empty SHA" "${main[@]}" SHA= || return 1
    expect_reject "short SHA" "${main[@]}" SHA=0123456 || return 1
    expect_reject "bad SHA on a PR" EVENT=pull_request SHA=$'0123456789abcdef0123456789abcdef01234567\nx' || return 1
    expect_reject "bad head SHA" "${pr[@]}" HEAD_SHA=$'0123456789abcdef0123456789abcdef01234567\nx' || return 1
    expect_reject "empty head SHA" "${pr[@]}" HEAD_SHA= || return 1
    expect_reject "image with a tag" "${main[@]}" IMAGE=ghcr.io/a/b:1 || return 1
    expect_reject "image with a newline" "${main[@]}" IMAGE=$'ghcr.io/a/b\nx' || return 1
    expect_reject "image with a space" EVENT=pull_request "IMAGE=ghcr.io/a b" || return 1
    # With an image input, the image name check never sees REPOSITORY.
    expect_reject "repository with a newline" EVENT=pull_request IMAGE=ghcr.io/a/b REPOSITORY=$'a/b\nx' || return 1
    expect_reject "repository with no owner" "${main[@]}" IMAGE=ghcr.io/a/b REPOSITORY=app || return 1
}

# ---------------------------------------------------------------- release commit

check_release_commit() {
    local status want out rc
    step_script "$1" "Check the release commit" || return 1
    for status in behind:0 identical:0 ahead:1 diverged:1 :1 error:1; do
        want="${status#*:}" status="${status%:*}"
        out="$(env PATH="$BIN:$PATH" STUB_EXTRA="$TMPROOT/gh-extra" FAKE_REPO="$REPO" \
            FAKE_COMMIT="$SHA2" FAKE_STATUS="$status" REPOSITORY="$REPO" COMMIT="$SHA2" \
            GH_TOKEN=x bash -e "$SCRIPT" 2>&1)"
        rc=$?
        [ "$rc" -eq "$want" ] || { echo "compare status '$status': exit $rc, wanted $want: $out"; return 1; }
        if [ "$want" = "1" ] && [[ "$out" != *"::error::"* ]]; then
            echo "compare status '$status': no ::error:: line"
            return 1
        fi
    done
}

# ---------------------------------------------------------------- smoke test

# expect_find <label> <SMOKE_TEST> <exit> <script output>: runs in $REPODIR.
expect_find() {
    local gho="$TMPROOT/smoke_output" out rc
    : > "$gho"
    out="$(cd "$REPODIR" && env GITHUB_OUTPUT="$gho" SMOKE_TEST="$2" bash -e "$SCRIPT" 2>&1)"
    rc=$?
    [ "$rc" -eq "$3" ] || { echo "find case $1: exit $rc, wanted $3: $out"; return 1; }
    if [ "$3" -eq 0 ]; then
        [ "$(cat "$gho")" = "script=$4" ] || { echo "find case $1: output is [$(cat "$gho")]"; return 1; }
        if [ -z "$4" ] && [[ "$out" != *"::notice::"* ]]; then
            echo "find case $1: no ::notice:: line"
            return 1
        fi
    else
        [[ "$out" == *"::error::"* ]] || { echo "find case $1: no ::error:: line"; return 1; }
    fi
}

# repo_file <path> <mode>
repo_file() {
    mkdir -p "$(dirname "$REPODIR/$1")"
    printf '#!/usr/bin/env bash\n' > "$REPODIR/$1"
    chmod "$2" "$REPODIR/$1"
}

check_find_smoke() {
    step_script "$1" "Find the smoke test" || return 1
    REPODIR="$TMPROOT/repo"
    rm -rf "$REPODIR"
    mkdir -p "$REPODIR/adir"
    expect_find "no default script" "" 0 "" || return 1
    repo_file ci/own.sh 755
    repo_file ci/plain.sh 644
    expect_find "input" ci/own.sh 0 ci/own.sh || return 1
    expect_find "missing input path" ci/none.sh 1 "" || return 1
    expect_find "directory input" adir 1 "" || return 1
    expect_find "input not executable" ci/plain.sh 1 "" || return 1
    repo_file scripts/smoke-test.sh 644
    expect_find "default not executable" "" 1 "" || return 1
    chmod 755 "$REPODIR/scripts/smoke-test.sh"
    expect_find "default script" "" 0 scripts/smoke-test.sh || return 1
    expect_find "input wins" ci/own.sh 0 ci/own.sh || return 1
    expect_find "missing input with a default" ci/none.sh 1 "" || return 1
    rm "$REPODIR/scripts/smoke-test.sh"
    ln -s missing "$REPODIR/scripts/smoke-test.sh"
    expect_find "broken default link" "" 1 "" || return 1
}

check_smoke_run() {
    local dir="$TMPROOT/smokerun" out rc want
    step_script "$1" "Smoke test" || return 1
    mkdir -p "$dir/scripts"
    printf '#!/usr/bin/env bash\necho "got $IMAGE $VERSION $REVISION"\nexit "$FAKE_RC"\n' > "$dir/scripts/smoke-test.sh"
    chmod 755 "$dir/scripts/smoke-test.sh"
    for want in 0 7; do
        out="$(cd "$dir" && env SCRIPT=scripts/smoke-test.sh IMAGE="$IMG@$DIGEST" VERSION=1.2.3 \
            REVISION="$SHA1" FAKE_RC="$want" bash -e "$SCRIPT" 2>&1)"
        rc=$?
        [ "$rc" -eq "$want" ] || { echo "smoke script exit $want: step exit $rc"; return 1; }
        [ "$out" = "got $IMG@$DIGEST 1.2.3 $SHA1" ] || { echo "smoke script got: $out"; return 1; }
    done
}

# ---------------------------------------------------------------- Add tags

# releases <file> <tag>[:draft|:pre]...
releases() {
    local file="$1" t
    shift
    for t in "$@"; do
        jq -cn --arg t "${t%%:*}" --arg k "${t#*:}" \
            '{tag_name: $t, draft: ($k == "draft"), prerelease: ($k == "pre")}'
    done | jq -s . > "$file"
}

# run_add <event> <version> <tags, space between> <NAME=value>...
run_add() {
    local event="$1" version="$2" tags="" t
    for t in $3; do tags+="$IMG:$t"$'\n'; done
    shift 3
    DLOG="$TMPROOT/docker.log" GLOG="$TMPROOT/gh.log"
    : > "$DLOG"
    : > "$GLOG"
    OUT="$(cd "$TMPROOT" && env PATH="$BIN:$PATH" STUB_EXTRA="$TMPROOT/gh-extra" STUB_LOG="$GLOG" \
        DOCKER_LOG="$DLOG" DOCKER_INSPECT=absent FAKE_REPO="$REPO" FAKE_COMMIT="" FAKE_STATUS="" \
        FAKE_PAGE1="$TMPROOT/page1.json" FAKE_PAGE2="$TMPROOT/page2.json" \
        GH_TOKEN=x EVENT="$event" REPOSITORY="$REPO" IMAGE="$IMG" DIGEST="$DIGEST" \
        VERSION="$version" TAGS="${tags%$'\n'}" "$@" bash -e "$SCRIPT" 2>&1)"
    RC=$?
}

# created: the tags that got a create call, in order, with a space between.
created() {
    sed -n "s|^buildx imagetools create --prefer-index=false -t $IMG:\([^ ]*\) $IMG@$DIGEST\$|\1|p" "$DLOG" \
        | tr '\n' ' ' | sed 's/ $//'
}

# expect_add <label> <event> <version> <tags> <wanted tags> <NAME=value>...
expect_add() {
    local label="$1" want="$5"
    run_add "$2" "$3" "$4" "${@:6}"
    [ "$RC" -eq 0 ] || { echo "add case $label: exit $RC: $OUT"; return 1; }
    [ "$(created)" = "$want" ] || { echo "add case $label: created [$(created)], wanted [$want]"; return 1; }
}

# expect_add_fail <label> <message> <version> <tags> <NAME=value>...
expect_add_fail() {
    local label="$1" msg="$2"
    run_add release "$3" "$4" "${@:5}"
    [ "$RC" -ne 0 ] || { echo "add case $label: exit 0"; return 1; }
    ! grep -q ' create ' "$DLOG" || { echo "add case $label: it created a tag"; return 1; }
    [[ "$OUT" == *"$msg"* ]] || { echo "add case $label: wrong error: $OUT"; return 1; }
}

# stable <label> <version> <wanted tags> <page1 release>... [-- <page2 release>...]
stable() {
    local label="$1" version="$2" want="$3" line="${2%.*}" p1=() p2=()
    shift 3
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do p1+=("$1"); shift; done
    [ $# -gt 0 ] && shift
    p2=("$@")
    releases "$TMPROOT/page1.json" ${p1[@]+"${p1[@]}"}
    releases "$TMPROOT/page2.json" ${p2[@]+"${p2[@]}"}
    expect_add "$label" release "$version" "latest $line $version" "$want"
}

check_add_tags() {
    step_script "$1" "Add tags" || return 1
    stable "highest" 1.10.0 "latest 1.10 1.10.0" v1.10.0 v1.9.0 v1.2.0 || return 1
    stable "1.9 below 1.10" 1.9.5 "1.9 1.9.5" v1.9.5 v1.10.0 || return 1
    stable "older major" 1.5.0 "1.5 1.5.0" v2.0.0 v1.5.0 || return 1
    stable "older patch" 1.2.3 "1.2.3" v1.2.4 v1.2.3 || return 1
    stable "patch 9 below 10" 1.2.9 "1.2.9" v1.2.10 v1.2.9 || return 1
    stable "patch 10 above 9" 1.2.10 "latest 1.2 1.2.10" v1.2.10 v1.2.9 || return 1
    stable "older patch of the top line, other line higher" 1.2.3 "1.2.3" v1.2.4 v1.2.3 v3.0.0 || return 1
    stable "higher draft" 1.0.0 "latest 1.0 1.0.0" v1.0.0 v1.0.1:draft v2.0.0:draft || return 1
    stable "higher pre-release" 1.0.0 "latest 1.0 1.0.0" v1.0.0 v1.0.1:pre v2.0.0:pre || return 1
    stable "other tag names" 1.0.0 "latest 1.0 1.0.0" v1.0.0 nightly v2.0.0-rc.1 v02.0.0 || return 1
    stable "top version on page 2" 1.2.0 "1.2 1.2.0" v1.2.0 -- v2.0.0 || return 1
    stable "top patch on page 2" 1.2.0 "1.2.0" v1.2.0 -- v1.2.1 || return 1

    stable "higher major, lower minor in the list" 2.0.0 "latest 2.0 2.0.0" v2.0.0 v1.5.0 || return 1
    stable "higher minor, lower patch in the list" 1.3.0 "latest 1.3 1.3.0" v1.3.0 v1.2.4 || return 1
    stable "same minor in a higher major" 1.2.3 "1.2 1.2.3" v1.2.3 v2.2.9 || return 1

    releases "$TMPROOT/page1.json" v1.0.0
    releases "$TMPROOT/page2.json"
    expect_add "pre-release" release 2.0.0-rc.1 "2.0.0-rc.1" "2.0.0-rc.1" || return 1
    [ ! -s "$GLOG" ] || { echo "add case pre-release: it read the releases"; return 1; }
    expect_add "main" push edge "edge sha-$SHA1" "edge sha-$SHA1" DOCKER_INSPECT=exists || return 1
    [ "$(grep -c ' inspect ' "$DLOG")" = "0" ] || { echo "add case main: it checked the version tag"; return 1; }
    expect_add "PR push" pull_request pr "sha-$SHA2" "sha-$SHA2" DOCKER_INSPECT=exists || return 1

    expect_add_fail "version exists" "exists in the registry" 1.0.0 "latest 1.0 1.0.0" DOCKER_INSPECT=exists || return 1
    expect_add_fail "pre-release version exists" "exists in the registry" 2.0.0-rc.1 "2.0.0-rc.1" DOCKER_INSPECT=exists || return 1
    expect_add_fail "inspect error" "cannot find out" 1.0.0 "latest 1.0 1.0.0" DOCKER_INSPECT=error || return 1
    # Registry text must not start a line, or it can be a workflow command.
    [[ "$OUT" == "docker: "* ]] || { echo "add case inspect error: the registry text has no prefix: $OUT"; return 1; }
    expect_add_fail "release list error" "cannot get the list of releases" 1.0.0 "latest 1.0 1.0.0" FAKE_RELEASES_FAIL=1 || return 1
    grep -qx "buildx imagetools inspect $IMG:1.0.0" "$DLOG" || { echo "add: inspect does not name the version tag"; return 1; }
    releases "$TMPROOT/page1.json" v0.9.0
    releases "$TMPROOT/page2.json"
    expect_add_fail "release not in the list" "does not have this release" 1.0.0 "latest 1.0 1.0.0" || return 1

    # A failed create leaves no version tag, so a new run can start again.
    releases "$TMPROOT/page1.json" v1.0.0
    run_add release 1.0.0 "latest 1.0 1.0.0" DOCKER_FAIL_TAG="$IMG:1.0"
    [ "$RC" -ne 0 ] || { echo "add case create fails: exit 0"; return 1; }
    grep -qF -- "-t $IMG:1.0 " "$DLOG" || { echo "add case create fails: it did not reach the create"; return 1; }
    ! grep -qF -- "-t $IMG:1.0.0 " "$DLOG" || { echo "add case create fails: the version tag was created"; return 1; }
}

# ---------------------------------------------------------------- structure

# want_json <label> <jq filter> <wanted compact JSON>: reads $F.
want_json() {
    local got
    got="$(echo "$F" | jq -cS "$2")"
    [ "$got" = "$(printf '%s' "$3" | jq -cS .)" ] || { echo "$1 is $got"; return 1; }
}

step() { printf '(.steps[] | select(.key == "%s"))' "$1"; }

check_structure() {
    local build="Build and push" load="Load the image for the smoke test" args
    F="$(facts "$1")" || { echo "YAML does not parse"; return 1; }
    want_json "trigger" '.on_keys' '["workflow_call"]' || return 1
    want_json "inputs" '.inputs | map_values([.type, .required, .default])' '{
        "image": ["string", false, ""], "context": ["string", false, "."],
        "dockerfile": ["string", false, "Dockerfile"],
        "platforms": ["string", false, "linux/amd64,linux/arm64"],
        "build-args": ["string", false, ""], "smoke-test": ["string", false, ""],
        "push-pr-image": ["boolean", false, false]}' || return 1
    want_json "job ids" '.job_ids' '["hadolint","build"]' || return 1
    want_json "build needs" '.build_needs' '"hadolint"' || return 1
    want_json "top permissions" '.top_permissions' '{"contents":"read"}' || return 1
    want_json "build permissions" '.build_permissions' '{"contents":"read","packages":"write"}' || return 1
    want_json "hadolint permissions" '.hadolint_permissions' 'null' || return 1
    want_json "step order" '[.steps[].key]' '["Tags", "Check the release commit",
        "actions/checkout", "Find the smoke test", "docker/setup-qemu-action",
        "docker/setup-buildx-action", "Log in to GHCR", "Build and push",
        "Load the image for the smoke test", "Smoke test", "Add tags"]' || return 1
    want_json "continue-on-error" '[.steps[] | select(has("continue-on-error"))]' '[]' || return 1
    want_json "if: conditions" '[.steps[] | select(has("if")) | {(.key): .if}] | add' '{
        "Check the release commit": "github.event_name == '\''release'\''",
        "Log in to GHCR": "steps.tags.outputs.push == '\''true'\''",
        "Load the image for the smoke test": "steps.tags.outputs.push != '\''true'\'' && steps.smoke.outputs.script != '\'''\''",
        "Smoke test": "steps.smoke.outputs.script != '\'''\''",
        "Add tags": "steps.tags.outputs.push == '\''true'\''"}' || return 1
    want_json "step ids" '[.steps[] | select(has("id")) | {(.key): .id}] | add' \
        '{"Tags":"tags","Find the smoke test":"smoke","Build and push":"build"}' || return 1
    want_json "Tags env" "$(step Tags).env" '{
        "EVENT": "${{ github.event_name }}", "REF": "${{ github.ref }}", "SHA": "${{ github.sha }}",
        "HEAD_SHA": "${{ github.event.pull_request.head.sha }}",
        "HEAD_REPO": "${{ github.event.pull_request.head.repo.full_name }}",
        "PR_AUTHOR": "${{ github.event.pull_request.user.login }}",
        "PUSH_PR_IMAGE": "${{ inputs.push-pr-image }}",
        "PRERELEASE": "${{ github.event.release.prerelease }}",
        "IMAGE": "${{ inputs.image }}", "REPOSITORY": "${{ github.repository }}"}' || return 1
    want_json "release check env" "$(step "Check the release commit").env" '{
        "GH_TOKEN": "${{ github.token }}", "REPOSITORY": "${{ github.repository }}",
        "COMMIT": "${{ steps.tags.outputs.commit }}"}' || return 1
    want_json "checkout with" "$(step actions/checkout).with" \
        '{"ref":"${{ steps.tags.outputs.commit }}","persist-credentials":false}' || return 1
    want_json "smoke lookup env" "$(step "Find the smoke test").env" \
        '{"SMOKE_TEST":"${{ inputs.smoke-test }}"}' || return 1
    args='${{ inputs.build-args }}\n${{ steps.tags.outputs.args }}\n'
    want_json "build step with" "$(step "$build").with" '{
        "context": "${{ inputs.context }}", "file": "${{ inputs.dockerfile }}",
        "platforms": "${{ inputs.platforms }}",
        "outputs": "${{ steps.tags.outputs.push == '\''true'\'' && format('\''type=image,name={0},push-by-digest=true,name-canonical=true,push=true'\'', steps.tags.outputs.image) || '\'''\'' }}",
        "labels": "${{ steps.tags.outputs.labels }}", "build-args": "'"$args"'",
        "cache-from": "type=gha",
        "cache-to": "${{ github.event_name == '\''push'\'' && '\''type=gha,mode=max'\'' || '\'''\'' }}"}' || return 1
    want_json "load step with" "$(step "$load").with" '{
        "context": "${{ inputs.context }}", "file": "${{ inputs.dockerfile }}",
        "platforms": "linux/amd64", "load": true, "tags": "smoke-test:local",
        "labels": "${{ steps.tags.outputs.labels }}", "build-args": "'"$args"'",
        "cache-from": "type=gha"}' || return 1
    want_json "smoke env" "$(step "Smoke test").env" '{
        "SCRIPT": "${{ steps.smoke.outputs.script }}",
        "IMAGE": "${{ steps.tags.outputs.push == '\''true'\'' && format('\''{0}@{1}'\'', steps.tags.outputs.image, steps.build.outputs.digest) || '\''smoke-test:local'\'' }}",
        "VERSION": "${{ steps.tags.outputs.version }}",
        "REVISION": "${{ steps.tags.outputs.commit }}"}' || return 1
    want_json "Add tags env" "$(step "Add tags").env" '{
        "GH_TOKEN": "${{ github.token }}", "EVENT": "${{ github.event_name }}",
        "REPOSITORY": "${{ github.repository }}", "IMAGE": "${{ steps.tags.outputs.image }}",
        "DIGEST": "${{ steps.build.outputs.digest }}",
        "VERSION": "${{ steps.tags.outputs.version }}",
        "TAGS": "${{ steps.tags.outputs.tags }}"}' || return 1
    want_json "hadolint dockerfile" '.lint_step.with.dockerfile' '"${{ inputs.dockerfile }}"' || return 1
    want_json "run: blocks with an expression" '[.all_runs[] | select(contains("${{"))] | length' '0' || return 1
}

check_pins() {
    local lines n bad
    lines="$(grep -E '^[[:space:]-]*uses:' "$1")"
    n="$(printf '%s\n' "$lines" | grep -c 'uses:')"
    [ "$n" -ge 5 ] || { echo "only $n uses: lines"; return 1; }
    bad="$(printf '%s\n' "$lines" | grep -vE 'uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$')"
    [ -z "$bad" ] || { echo "not pinned with a version comment: $(echo "$bad" | sed 's/^ *//' | head -1)"; return 1; }
}

# ---------------------------------------------------------------- doc

# doc_section <md>: the container-image.yml section, up to the next ## heading.
doc_section() {
    awk '/^## `container-image\.yml`$/ {on=1; print; next} on && /^## / {on=0} on' "$1"
}

check_doc() {
    local sec row
    sec="$(doc_section "$1")"
    [ -n "$sec" ] || { echo "no container-image.yml section"; return 1; }
    for row in \
        '| `pull_request` | No | None |' \
        '| `pull_request` with `push-pr-image`, from this repo, not by Dependabot | Yes | `sha-<head SHA>` |' \
        '| `push` to `main` | Yes | `edge`, `sha-<40 hex>` |' \
        '| `release` `vX.Y.Z` published | Yes | `X.Y.Z`, `X.Y`, `latest` |' \
        '| `release` `vX.Y.Z-rc.N` published as a pre-release | Yes | `X.Y.Z-rc.N` |' \
        '| A tag push, or other event or ref | No | None. The job fails. |'; do
        printf '%s\n' "$sec" | grep -qxF "$row" || { echo "tag table row missing: $row"; return 1; }
    done
    for row in '| `build-args` | string | `""` |' '| `smoke-test` | string | `""` |' \
        '| `push-pr-image` | boolean | `false` |' '| `VERSION` |' '| `REVISION` |' '| `CREATED` |'; do
        printf '%s\n' "$sec" | grep -qF "$row" || { echo "input or build arg row missing: $row"; return 1; }
    done
    for row in org.opencontainers.image.version org.opencontainers.image.revision \
        org.opencontainers.image.source org.opencontainers.image.created scripts/smoke-test.sh; do
        printf '%s\n' "$sec" | grep -qF "\`$row\`" || { echo "name missing: $row"; return 1; }
    done
    printf '%s\n' "$sec" | grep -qF 'The host must pull an exact `X.Y.Z` tag only.' \
        || { echo "host pull-tag rule missing"; return 1; }
    printf '%s' "$sec" | tr -s '[:space:]' ' ' \
        | grep -qF 'a host that pulls `:main` changes its pull tag to an exact `X.Y.Z`.' \
        || { echo "host move example missing"; return 1; }
    printf '%s\n' "$sec" | grep -qxF '    types: [published]' \
        || { echo "caller example has no published release trigger"; return 1; }
    ! printf '%s\n' "$sec" | grep -qE '^ +tags:' || { echo "caller example has a tag push trigger"; return 1; }
    printf '%s\n' "$sec" | grep -qxF "  group: \${{ github.workflow }}-\${{ github.event_name == 'release' && 'release' || github.ref }}" \
        || { echo "caller example concurrency group is not shared by release runs"; return 1; }
}

# ---------------------------------------------------------------- release event

# A release that the workflow token creates starts no release event.
check_release_event() {
    local root="$1" f hits n=0
    while IFS= read -r f; do
        n=$((n + 1))
        hits="$(grep -vE '^[[:space:]]*#' "$f" | grep -E 'gh[[:space:]]+release[[:space:]]+create')"
        [ -z "$hits" ] || { echo "release with the workflow token in ${f#"$root"/}"; return 1; }
    done < <(find "$root/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \))
    [ "$n" -ge 6 ] || { echo "only $n workflow files found"; return 1; }
}

# ---------------------------------------------------------------- real files

# run_real <label> <function> <file>
run_real() {
    local out
    if out="$("$2" "$3")"; then pass "$1"; else fail "$1" "$out"; fi
}

Y="$CONTAINER_IMAGE_YML"
D="$CI_DOC"
run_real "events: each event of the tag table gives the exact outputs; fork, Dependabot, flag off do not push" check_events "$Y"
run_real "rejects: each other event, ref, flag, SHA, image, or repository exits 1 with no output" check_rejects "$Y"
run_real "release commit: only behind and identical pass" check_release_commit "$Y"
run_real "smoke lookup: input, default, none, missing, not executable" check_find_smoke "$Y"
run_real "smoke run: the script gets the image and its exit status is the step status" check_smoke_run "$Y"
run_real "Add tags: existing version, errors, and latest and X.Y for the highest only" check_add_tags "$Y"
run_real "structure: inputs, permissions, step order, env, if, build inputs, no expression in run:" check_structure "$Y"
run_real "pins: each uses: is a 40-hex SHA with a version comment" check_pins "$Y"
run_real "doc: tag table, inputs, build args, labels, host rule, caller example" check_doc "$D"
run_real "release event: no workflow creates a release with the workflow token" check_release_event "$REAL_REPO"

# ---------------------------------------------------------------- controls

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

# mutate <label> <function> <reason> <file> <old> <new>: replaces the first
# <old> text with <new> in a copy of <file>, then runs the control.
mutate() {
    local label="$1" fn="$2" reason="$3" src="$4" broken err
    broken="$TMPROOT/broken.${src##*.}"
    rm -f "$broken"
    if ! err="$(ruby -e '
        t = File.read(ARGV[0])
        i = t.index(ARGV[2]) or abort "text not found"
        t[i, ARGV[2].length] = ARGV[3]
        File.write(ARGV[1], t)
    ' "$src" "$broken" "$5" "$6" 2>&1)"; then
        fail "control $label: the mutation did not apply" "$err"
        return
    fi
    control "$label" "$fn" "$broken" "$reason"
}

# PR push rules.
mutate "PR push without the input" check_events "case PR: push=true" "$Y" \
    '[ "$PUSH_PR_IMAGE" = "true" ]' 'true'
mutate "fork PR pushes" check_events "case fork PR: push=true" "$Y" \
    '[ "$HEAD_REPO" = "$REPOSITORY" ]' 'true'
mutate "Dependabot PR pushes" check_events "case Dependabot PR: push=true" "$Y" \
    '[ "$PR_AUTHOR" != "dependabot[bot]" ]' 'true'
mutate "PR push tags the merge commit" check_events "case PR push: commit=" "$Y" \
    'commit="$HEAD_SHA"' 'commit="$SHA"'
mutate "head SHA not checked" check_rejects "reject case bad head SHA" "$Y" \
    'if ! [[ "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]]; then' 'if false; then'
mutate "pull_request_target accepted" check_rejects "reject case pull_request_target" "$Y" \
    '[ "$EVENT" = "pull_request" ]; then' '[[ "$EVENT" == pull_request* ]]; then'
# Ref, event, and value rules.
mutate "tag push publishes" check_rejects "reject case push refs/tags/v1.2.3" "$Y" \
    'if [ "$REF" != "refs/heads/main" ]; then' 'if false; then'
mutate "other event accepted" check_rejects "reject case workflow_dispatch" "$Y" \
    'stop "The event is not pull_request, push, or release. The job writes no tags."' 'push=false version=x tags='
mutate "release ref open at the end" check_rejects "reject case release refs/tags/v1.2.3rc1" "$Y" \
    '(-rc\.$num)?$ ]]' '(-rc\.$num)? ]]'
mutate "leading zero allowed" check_rejects "reject case release refs/tags/v01.2.3" "$Y" \
    "num='(0|[1-9][0-9]*)'" "num='([0-9]+)'"
mutate "rc flag mismatch allowed" check_rejects "reject case rc tag, stable flag" "$Y" \
    'if [ "$PRERELEASE" != "true" ]; then' 'if false; then'
mutate "stable flag mismatch allowed" check_rejects "reject case stable tag, pre-release flag" "$Y" \
    'if [ "$PRERELEASE" != "false" ]; then' 'if false; then'
mutate "SHA not checked" check_rejects "reject case empty SHA" "$Y" \
    'if ! [[ "$SHA" =~ ^[0-9a-f]{40}$ ]]; then' 'if false; then'
mutate "image not checked" check_rejects "reject case image with a tag" "$Y" \
    'if ! [[ "$image" =~ ^[a-z0-9][a-z0-9._/-]*$ ]]; then' 'if false; then'
mutate "repository not checked" check_rejects "reject case repository with a newline" "$Y" \
    'if ! [[ "$REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then' 'if false; then'
# Tag, label, and build arg rules.
mutate "main emits latest" check_events "case main: tags are" "$Y" \
    'tags="$image:edge"$'"'"'\n'"'" 'tags="$image:latest"$'"'"'\n'"'"'"$image:edge"$'"'"'\n'"'"
mutate "short sha tag" check_events "case PR push: tags are" "$Y" \
    '"$image:sha-$commit"' '"$image:sha-${commit:0:7}"'
mutate "version tag not last" check_events "case release 1.2.3: tags are" "$Y" \
    '"$image:${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"$'"'"'\n'"'"'"$tags"' '"$tags"$'"'"'\n'"'"'"$image:${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"'
mutate "rc moves latest" check_events "case release rc.1: tags are" "$Y" \
    'but the release is not a pre-release. The job writes no tags."
              fi' 'but the release is not a pre-release. The job writes no tags."
              fi
              tags="$image:latest"$'"'"'\n'"'"'"$tags"'
mutate "version gets a v" check_events "case release 1.2.3: version=" "$Y" \
    'version="${REF#refs/tags/v}"' 'version="${REF#refs/tags/}"'
mutate "no lowercase" check_events "case uppercase owner" "$Y" \
    "tr '[:upper:]' '[:lower:]'" 'cat'
mutate "image input ignored" check_events "case image input" "$Y" \
    'image="${IMAGE:-ghcr.io/$REPOSITORY}"' 'image="ghcr.io/$REPOSITORY"'
mutate "local time" check_events "is not the UTC time" "$Y" \
    'date -u +%Y-%m-%dT%H:%M:%SZ' 'date +%Y-%m-%dT%H:%M:%SZ'
mutate "no created label" check_events "labels are" "$Y" \
    'labels="$labels"$'"'"'\n'"'"'"org.opencontainers.image.created=$created"' ':'
mutate "source label dropped" check_events "labels are" "$Y" \
    'labels="org.opencontainers.image.source=https://github.com/$REPOSITORY"' 'labels="x=y"'
mutate "no REVISION arg" check_events "args are" "$Y" \
    '"REVISION=$commit" ' ''
# Release commit rules.
mutate "ahead commit passes" check_release_commit "compare status 'ahead'" "$Y" \
    '[ "$status" != "identical" ]; then' '[ "$status" != "identical" ] && [ "$status" != "ahead" ]; then'
mutate "diverged commit passes" check_release_commit "compare status 'diverged'" "$Y" \
    '[ "$status" != "identical" ]; then' '[ "$status" != "identical" ] && [ "$status" != "diverged" ]; then'
mutate "compare error passes" check_release_commit "compare status 'error'" "$Y" \
    'echo "::error::The job cannot compare the release commit with main. It publishes nothing."
            exit 1' 'status=behind'
mutate "compare reversed" check_release_commit "compare status 'behind'" "$Y" \
    'compare/main...$COMMIT' 'compare/$COMMIT...main'
# Smoke test rules.
mutate "not executable accepted" check_find_smoke "find case input not executable" "$Y" \
    'elif [ ! -x "./$script" ]; then' 'elif false; then'
mutate "missing input skipped" check_find_smoke "find case missing input path" "$Y" \
    'if [ -z "$SMOKE_TEST" ] && [ ! -e "$script" ] && [ ! -L "$script" ]; then' 'if [ ! -e "$script" ] && [ ! -L "$script" ]; then'
mutate "default script ignored" check_find_smoke "find case default" "$Y" \
    'script="${SMOKE_TEST:-scripts/smoke-test.sh}"' 'script="${SMOKE_TEST:-scripts/none.sh}"'
mutate "smoke failure ignored" check_smoke_run "smoke script exit 7" "$Y" \
    '"./$SCRIPT"' '"./$SCRIPT" || true'
mutate "smoke step continues on error" check_structure "continue-on-error is" "$Y" \
    '      - name: Smoke test
' '      - name: Smoke test
        continue-on-error: true
'
mutate "tags after a failed smoke test" check_structure "if: conditions is" "$Y" \
    "      - name: Add tags
        if: steps.tags.outputs.push == 'true'" "      - name: Add tags
        if: always() && steps.tags.outputs.push == 'true'"
mutate "smoke test of a tag, not the digest" check_structure "smoke env is" "$Y" \
    "format('{0}@{1}', steps.tags.outputs.image, steps.build.outputs.digest)" "format('{0}:edge', steps.tags.outputs.image)"
# The smoke test step moves to the end of the job, after Add tags.
rm -f "$TMPROOT/broken-order.yml"
if ruby -e '
    t = File.read(ARGV[0])
    s = t[/^      - name: Smoke test\n.*?\n\n/m] or abort "text not found"
    t.sub!(s) { "" }
    File.write(ARGV[1], t + "\n" + s.chomp)
' "$Y" "$TMPROOT/broken-order.yml"; then
    control "tags before the smoke test" check_structure "$TMPROOT/broken-order.yml" "step order is"
else
    fail "control tags before the smoke test: the mutation did not apply"
fi
# Add tags rules.
mutate "existing version replaced" check_add_tags "add case version exists" "$Y" \
    'stop "The version tag exists in the registry. The job does not replace it."' 'absent_skip=1; out="$IMAGE:$VERSION: not found"'
mutate "inspect error passes" check_add_tags "add case inspect error" "$Y" \
    'if [ "$absent" != "true" ]; then' 'if false; then'
mutate "any not found passes" check_add_tags "add case inspect error" "$Y" \
    '*"$IMAGE:$VERSION: not found"' '*"not found"*'
mutate "release list error passes" check_add_tags "add case release list error" "$Y" \
    'stop "The job cannot get the list of releases. It adds no tags."' 'releases=""'
mutate "latest always moves" check_add_tags "add case 1.9 below 1.10" "$Y" \
    '[ "$newer" = "true" ]' 'false'
mutate "X.Y always moves" check_add_tags "add case older patch" "$Y" \
    '[ "$newer_in_line" = "true" ]' 'false'
mutate "minor compared as text" check_add_tags "add case highest" "$Y" \
    '(a == major && b > minor)' '(a == major && $([[ "$b" > "$minor" ]] && echo 1 || echo 0) == 1)'
mutate "patch compared as text" check_add_tags "add case patch 9 below 10" "$Y" \
    'c > patch))' '${c:0:1} > ${patch:0:1}))'
mutate "only page 1 read" check_add_tags "add case top version on page 2" "$Y" \
    'gh api --paginate ' 'gh api '
mutate "draft counts" check_add_tags "add case higher draft" "$Y" \
    '.draft == false and ' ''
mutate "pre-release counts" check_add_tags "add case higher pre-release" "$Y" \
    ' and .prerelease == false' ''
mutate "new index, not the digest" check_add_tags "add case highest" "$Y" \
    'create --prefer-index=false' 'create'
mutate "broken link skipped" check_find_smoke "find case broken default link" "$Y" \
    ' && [ ! -L "$script" ]' ''
mutate "higher major ignored by minor" check_add_tags "add case higher major, lower minor" "$Y" \
    '(a == major && b > minor)' '(b > minor)'
mutate "higher minor ignored by patch" check_add_tags "add case higher minor, lower patch" "$Y" \
    'b == minor && c > patch' 'c > patch'
mutate "line of another major" check_add_tags "add case same minor in a higher major" "$Y" \
    'a == major && b == minor && c > patch' 'b == minor && c > patch'
mutate "raw registry text" check_add_tags "add case inspect error: the registry text" "$Y" \
    "sed 's/^/docker: /'" 'cat'
mutate "partial release list passes" check_add_tags "add case release not in the list" "$Y" \
    'stop "The list of releases does not have this release. It adds no tags."' 'true'
# Structure rules.
mutate "tags on the build step" check_structure "build step with is" "$Y" \
    '          labels: ${{ steps.tags.outputs.labels }}' '          tags: ${{ steps.tags.outputs.tags }}
          labels: ${{ steps.tags.outputs.labels }}'
mutate "push with a tag" check_structure "build step with is" "$Y" \
    'push-by-digest=true,' ''
mutate "PR writes the cache" check_structure "build step with is" "$Y" \
    "github.event_name == 'push' && " "steps.tags.outputs.push == 'true' && "
mutate "caller args win" check_structure "build step with is" "$Y" \
    '            ${{ inputs.build-args }}
            ${{ steps.tags.outputs.args }}' '            ${{ steps.tags.outputs.args }}
            ${{ inputs.build-args }}'
mutate "PR push on by default" check_structure "inputs is" "$Y" \
    'default: false' 'default: true'
mutate "login always runs" check_structure "if: conditions is" "$Y" \
    "        if: steps.tags.outputs.push == 'true'
        uses: docker/login-action" "        uses: docker/login-action"
mutate "release commit not checked" check_structure "if: conditions is" "$Y" \
    "if: github.event_name == 'release'" "if: false"
mutate "checkout keeps the token" check_structure "checkout with is" "$Y" \
    '          ref: ${{ steps.tags.outputs.commit }}
          persist-credentials: false' '          ref: ${{ steps.tags.outputs.commit }}
          persist-credentials: true'
mutate "expression in run:" check_structure "run: blocks with an expression" "$Y" \
    '"./$SCRIPT"' '"./${{ inputs.smoke-test }}"'
mutate "one action unpinned" check_pins "not pinned with a version comment: uses: docker/login-action@v4" "$Y" \
    'docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 # v4.8.0' 'docker/login-action@v4'
# Doc.
mutate "doc: main row" check_doc "tag table row missing" "$D" \
    '| `push` to `main` | Yes |' '| `push` to `main` | No |'
mutate "doc: smoke-test input" check_doc "input or build arg row missing" "$D" \
    '| `smoke-test` | string |' '| `smoke` | string |'
mutate "doc: host rule" check_doc "host pull-tag rule missing" "$D" \
    'The host must pull an exact `X.Y.Z` tag only.' 'The host pulls a tag.'
mutate "doc: caller group" check_doc "concurrency group is not shared" "$D" \
    "\${{ github.event_name == 'release' && 'release' || github.ref }}" '${{ github.ref }}'
mutate "doc: caller tag push" check_doc "tag push trigger" "$D" \
    '    branches: [main]
  release:' '    branches: [main]
    tags: ["v*"]
  release:'
mutate "doc: section heading" check_doc "no container-image.yml section" "$D" \
    '## `container-image.yml`' '## Container images'

# release_control <label> <file under the root> <line>
release_control() {
    local root="$TMPROOT/root"
    rm -rf "$root"
    mkdir -p "$root/.github"
    cp -R "$REAL_REPO/.github/workflows" "$root/.github/workflows"
    mkdir -p "$(dirname "$root/$2")"
    printf '      - run: %s\n' "$3" >> "$root/$2"
    control "$1" check_release_event "$root" "release with the workflow token in $2"
}
release_control "workflow runs gh release create" .github/workflows/self-test.yml 'gh release create v1.0.0'
release_control "a new workflow runs gh release create" .github/workflows/new.yml 'gh release create v1.0.0'

harness_report
