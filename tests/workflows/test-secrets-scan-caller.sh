#!/usr/bin/env bash
#
# Tests this repo's own caller of the reusable secrets-scan.yml. The caller job
# id and the reusable job name make the check name "secrets-scan / trufflehog",
# which the owner adds to the required checks of main. A change to the
# triggers or to either name leaves that required check with no report.
#
# Also tests that the reusable workflow sets the trufflehog version to the
# version in the comment of the action pin, and that the default of extra_args
# reports only verified secrets.
#
# Usage: bash tests/workflows/test-secrets-scan-caller.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CALLER="$REAL_REPO/.github/workflows/ci-secrets-scan.yml"
REUSABLE="$REAL_REPO/.github/workflows/secrets-scan.yml"
DOCS="$REAL_REPO/docs/ci-workflows.md"

TMPROOT="$(mktemp -d)" || exit 1

# check_caller <workflow>
# Prints one reason for each broken rule. Returns nonzero when any is broken.
check_caller() {
    ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        # YAML 1.1 reads the key "on" as the boolean true.
        on = doc.key?("on") ? doc["on"] : doc[true]
        jobs = doc["jobs"] || {}
        job = jobs["secrets-scan"] || {}
        want_on = { "pull_request" => { "branches" => ["main", "milestone/**"] },
                    "push" => { "branches" => ["main"] } }
        bad = []
        bad << "triggers are #{on.inspect}" unless on == want_on
        bad << "jobs are #{jobs.keys.inspect}" unless jobs.keys == ["secrets-scan"]
        bad << "the job has a name" if job.key?("name")
        perms = [doc["permissions"], job["permissions"]].compact
        bad << "permissions are #{perms.inspect}" unless job["permissions"] == { "contents" => "read" } &&
                                                         perms.all? { |p| p == { "contents" => "read" } }
        bad << "uses is #{job["uses"].inspect}" unless job["uses"] == "./.github/workflows/secrets-scan.yml"
        bad << "the job has with" if job.key?("with")
        # A skipped job passes a required check.
        bad << "the job has if" if job.key?("if")
        puts bad
        exit(bad.empty? ? 0 : 1)
    ' "$1"
}

# check_reusable <workflow>
check_reusable() {
    ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        on = doc.key?("on") ? doc["on"] : doc[true]
        bad = []
        bad << "no workflow_call trigger" unless on.is_a?(Hash) && on.key?("workflow_call")
        names = (doc["jobs"] || {}).values.map { |j| j["name"] }
        bad << "job names are #{names.inspect}" unless names == ["trufflehog"]
        puts bad
        exit(bad.empty? ? 0 : 1)
    ' "$1"
}

# check_version <workflow>
# The image version of the trufflehog step equals the pin comment.
check_version() {
    local pin version
    pin="$(sed -nE 's|^[[:space:]]*(-[[:space:]]+)?uses: trufflesecurity/trufflehog@[0-9a-f]{40} # v([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$|\2|p' "$1")"
    [ -n "$pin" ] || { echo "no version comment on the trufflehog pin"; return 1; }
    version="$(ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        steps = doc["jobs"].values.flat_map { |j| j["steps"] || [] }
        step = steps.find { |s| s["uses"].to_s.start_with?("trufflesecurity/trufflehog@") }
        print((step && step["with"] || {})["version"].to_s)
    ' "$1")" || { echo "the workflow does not parse"; return 1; }
    [ -n "$version" ] || { echo "no version input on the trufflehog step"; return 1; }
    [ "$version" = "$pin" ] || { echo "version is $version, the pin comment is $pin"; return 1; }
}

# check_default <workflow>
# A caller that sets no extra_args gets only verified secrets.
check_default() {
    ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        on = doc.key?("on") ? doc["on"] : doc[true]
        got = on.dig("workflow_call", "inputs", "extra_args", "default")
        abort("the extra_args default is #{got.inspect}") unless got == "--only-verified"
    ' "$1" 2>&1
}

# check_docs <markdown>
# Reads only the secrets-scan.yml section, with whitespace collapsed because
# the text wraps across lines.
check_docs() {
    local section bad=0
    section="$(awk '/^## /{on = ($0 == "## `secrets-scan.yml`")} on' "$1" | tr -s '[:space:]' ' ')"
    if ! grep -qF 'ci-secrets-scan.yml' <<< "$section"; then
        echo "the section does not name ci-secrets-scan.yml"
        bad=1
    fi
    # shellcheck disable=SC2016 # the backticks are literal Markdown
    if ! grep -qiF 'add `secrets-scan / trufflehog` to the required checks of `main` only after the caller is on `main`' <<< "$section"; then
        echo "the section does not state the required-check rule"
        bad=1
    fi
    return "$bad"
}

# expect_ok <label> <check> <file>
expect_ok() {
    local out
    if out="$("$2" "$3" 2>&1)"; then
        pass "$1"
    else
        fail "$1" "$out"
    fi
}

expect_ok "caller has the triggers, job, permissions and local uses" check_caller "$CALLER"
expect_ok "reusable workflow is callable and its job is trufflehog" check_reusable "$REUSABLE"
expect_ok "trufflehog version equals the pin comment" check_version "$REUSABLE"
expect_ok "extra_args defaults to --only-verified" check_default "$REUSABLE"
expect_ok "docs name the caller and the required-check rule" check_docs "$DOCS"

# --- Negative controls: each changed copy must fail -----------------------
# expect_broken <label> <check> <original> <copy> [wanted reason]
expect_broken() {
    local out
    if cmp -s "$3" "$4"; then
        fail "control: $1 copy differs from the original"
    elif out="$("$2" "$4")"; then
        fail "control: $1 fails the check"
    elif [[ "$out" != *"${5:-}"* ]]; then
        fail "control: $1 fails for another reason" "wanted: $5" "got: $out"
    else
        pass "control: $1 fails the check ($out)"
    fi
}

sed 's#, "milestone/\*\*"##' "$CALLER" > "$TMPROOT/no-milestone.yml"
expect_broken "no milestone/**" check_caller "$CALLER" "$TMPROOT/no-milestone.yml"

sed 's/^  secrets-scan:$/  scan:/' "$CALLER" > "$TMPROOT/job-id.yml"
expect_broken "another job id" check_caller "$CALLER" "$TMPROOT/job-id.yml"

sed 's#uses: \./.*#uses: ./.github/workflows/other.yml#' "$CALLER" > "$TMPROOT/uses.yml"
expect_broken "another uses" check_caller "$CALLER" "$TMPROOT/uses.yml"

awk '{print} $0 == "  secrets-scan:" {print "    if: false"}' "$CALLER" > "$TMPROOT/job-if.yml"
expect_broken "a job-level if" check_caller "$CALLER" "$TMPROOT/job-if.yml"

sed 's/only after/after/' "$DOCS" > "$TMPROOT/no-rule.md"
expect_broken "docs with no rule" check_docs "$DOCS" "$TMPROOT/no-rule.md"

sed -E '/^ +version: /d' "$REUSABLE" > "$TMPROOT/no-version.yml"
expect_broken "no trufflehog version" check_version "$REUSABLE" "$TMPROOT/no-version.yml" "no version input"

sed -E 's/(trufflehog@[0-9a-f]+ # v).*/\199.0.0/' "$REUSABLE" > "$TMPROOT/bumped.yml"
expect_broken "the pin comment moves alone" check_version "$REUSABLE" "$TMPROOT/bumped.yml" \
    "the pin comment is 99.0.0"

sed 's/default: "--only-verified"/default: ""/' "$REUSABLE" > "$TMPROOT/no-default.yml"
expect_broken "an empty extra_args default" check_default "$REUSABLE" "$TMPROOT/no-default.yml" \
    "the extra_args default is"

harness_report
