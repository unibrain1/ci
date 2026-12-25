#!/usr/bin/env bash
#
# Tests that each caller job of a reusable workflow of this repo, in the
# files of .github/workflows and in the examples of the docs, has a job-level
# `permissions` block that grants what the called workflow asks for. A caller
# here uses `./`, and an example uses `unibrain1/ci`.
#
# The rule exists because a new repo can have a read-only default token.
# GitHub then rejects a run whose caller grants less than the called
# workflow asks for. A block on the job also does not depend on that
# default.
#
# A workflow "asks for", for each scope, the highest level over all its
# jobs. A job uses its own block, else the top-level block.
#
# The scan has no file list, so that a new caller is checked too.
#
# A caller example in docs/ci-workflows.md or README.md must also pass only
# inputs and secrets that the called workflow declares, and each required
# secret.
#
# Usage: bash tests/workflows/test-caller-permissions.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOWS="$REAL_REPO/.github/workflows"
# The number of caller jobs when this test was written. Fewer than this
# means that the scan missed files, and then it can prove nothing.
MIN_CALLERS=3

TMPROOT="$(mktemp -d)" || exit 1

# y2j.rb <file>: YAML to JSON. Ruby (YAML 1.1) reads the key `on` as true,
# so the helper renames a true key to "on".
cat > "$TMPROOT/y2j.rb" <<'RUBY'
require "yaml"
require "json"
def fix(o)
  case o
  when Hash then o.each_with_object({}) { |(k, v), h| h[k == true ? "on" : k.to_s] = fix(v) }
  when Array then o.map { |v| fix(v) }
  else o
  end
end
puts JSON.generate(fix(YAML.safe_load(File.read(ARGV[0]), aliases: false)))
RUBY

if command -v ruby >/dev/null 2>&1 && ruby -ryaml -rjson -e 'exit 0' 2>/dev/null; then
    pass "ruby with yaml and json is available"
else
    fail "ruby with yaml and json is available" "install ruby"
    harness_report
fi

y2j() { ruby "$TMPROOT/y2j.rb" "$1" 2>/dev/null; }

# A level that is not known is an error, so that a typo cannot pass as "none".
JQ_LVL='def lvl: if . == "none" then 0 elif . == "read" then 1
    elif . == "write" then 2 else error("unknown level") end;'

# asked <reusable-file>: JSON map of scope to level number.
# A string form, such as read-all, is an error: this test cannot compare it.
asked() {
    y2j "$1" | jq -ce "$JQ_LVL"'
        . as $d
        | [.jobs[] | .permissions // $d.permissions // {}]
        | if all(type == "object") then . else error("not a map") end
        | reduce (.[] | to_entries[]) as $e
            ({}; .[$e.key] = ([.[$e.key] // 0, ($e.value | lvl)] | max))
    ' 2>/dev/null
}

# check_callers <callers-dir> <workflows-dir>
# Prints one line for each caller job: "OK <tab> label", or
# "BAD <tab> label <tab> reason". A file that the check cannot read is also
# a BAD line. Both the real tree and the fixtures go through this function.
check_callers() {
    local dir="$1" wf="$2" file rel json rows job name perms label want short
    while IFS= read -r file; do
        rel="${file#"$dir"/}"
        if ! json="$(y2j "$file")"; then
            printf 'BAD\t%s\t%s\n' "$rel" "does not parse as YAML"
            continue
        fi
        if ! rows="$(printf '%s' "$json" | jq -r '
            (objects | .jobs // {}) | to_entries[]
            | (.value.uses // "" | capture(
                "^(\\./|unibrain1/ci/)\\.github/workflows/(?<n>[^@/]+)(@|$)")) as $c
            | [.key, $c.n, (.value.permissions | tojson)] | @tsv')"; then
            printf 'BAD\t%s\t%s\n' "$rel" "jobs cannot be read"
            continue
        fi
        [ -n "$rows" ] || continue
        while IFS=$'\t' read -r job name perms; do
            label="$rel job $job"
            if [ ! -f "$wf/$name" ]; then
                printf 'BAD\t%s\t%s\n' "$label" "called workflow $name is missing"
            elif ! want="$(asked "$wf/$name")"; then
                printf 'BAD\t%s\t%s\n' "$label" "cannot read the permissions of $name"
            elif ! short="$(jq -rn --argjson have "$perms" --argjson want "$want" \
                "$JQ_LVL"'
                if ($have | type) != "object" then
                    "no job-level permissions block"
                else
                    [ $want | to_entries[]
                      | (($have[.key] // "none") | lvl) as $h
                      | select($h < .value)
                      | "\(.key): asks \(["none","read","write"][.value]), grants \(["none","read","write"][$h])"
                    ] | join("; ")
                end' 2>/dev/null)"; then
                printf 'BAD\t%s\t%s\n' "$label" "permissions block has an unknown level"
            elif [ -n "$short" ]; then
                printf 'BAD\t%s\t%s\n' "$label" "$short"
            else
                printf 'OK\t%s\n' "$label"
            fi
        done <<< "$rows"
    done < <(find "$dir" -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)
}

# --- Fixtures: the check can fail, and can pass ------------------------
FIX="$TMPROOT/fix"
# The fixture folder starts with a dot, as the real .github folders do.
mkdir -p "$FIX/wf" "$FIX/tpl/.github/workflows" || exit 1

# The highest level of contents is in the middle job, so that neither the
# first nor the last job can stand for all jobs. The last job has no block,
# so the top-level block applies to it.
cat > "$FIX/wf/called.yml" <<'YAML'
on: workflow_call
permissions:
  issues: read
jobs:
  first:
    permissions:
      contents: read
    runs-on: ubuntu-latest
  high:
    permissions:
      contents: write
      checks: read
    runs-on: ubuntu-latest
  low:
    permissions:
      contents: read
    runs-on: ubuntu-latest
  inherits:
    runs-on: ubuntu-latest
YAML

# expect <label> <want-line> <job-body-line> ...
# Writes one caller job and compares the whole output of check_callers.
expect() {
    local label="$1" want="$2" got
    shift 2
    {
        printf 'jobs:\n  c:\n    uses: unibrain1/ci/.github/workflows/called.yml@abc\n'
        [ "$#" -eq 0 ] || printf '%s\n' "$@"
    } > "$FIX/tpl/.github/workflows/ci.yml"
    got="$(check_callers "$FIX/tpl" "$FIX/wf")"
    if [ "$got" = "$want" ]; then
        pass "fixture: $label"
    else
        fail "fixture: $label" "want: $want" "got:  $got"
    fi
}

AT=".github/workflows/ci.yml job c"
ok="$(printf 'OK\t%s' "$AT")"
bad() { printf 'BAD\t%s\t%s' "$AT" "$1"; }

expect "a job with no block fails" "$(bad "no job-level permissions block")"
expect "a string form is not a block" "$(bad "no job-level permissions block")" \
    '    permissions: write-all'
expect "a correct job passes" "$ok" \
    '    permissions: {contents: write, checks: read, issues: read}'
expect "a higher level than asked passes" "$ok" \
    '    permissions: {contents: write, checks: write, issues: write}'
expect "a missing scope fails" "$(bad "checks: asks read, grants none")" \
    '    permissions: {contents: write, issues: read}'
expect "read where write is asked fails" "$(bad "contents: asks write, grants read")" \
    '    permissions: {contents: read, checks: read, issues: read}'
expect "a top-level scope of the called workflow counts" \
    "$(bad "issues: asks read, grants none")" \
    '    permissions: {contents: write, checks: read}'
expect "an unknown level fails" "$(bad "permissions block has an unknown level")" \
    '    permissions: {contents: wrte, checks: read, issues: read}'

# A block at the top of the caller file is not a job-level block.
cat > "$FIX/tpl/.github/workflows/ci.yml" <<'YAML'
permissions: {contents: write, checks: read, issues: read}
jobs:
  c:
    uses: unibrain1/ci/.github/workflows/called.yml@abc
YAML
got="$(check_callers "$FIX/tpl" "$FIX/wf")"
if [ "$got" = "$(bad "no job-level permissions block")" ]; then
    pass "fixture: a top-level block does not count"
else
    fail "fixture: a top-level block does not count" "got: $got"
fi

# A file that the check cannot read must not be skipped in silence.
printf 'jobs: [\n' > "$FIX/tpl/.github/workflows/ci.yml"
got="$(check_callers "$FIX/tpl" "$FIX/wf")"
if [ "$got" = "$(printf 'BAD\t%s\t%s' .github/workflows/ci.yml "does not parse as YAML")" ]; then
    pass "fixture: a file that does not parse fails"
else
    fail "fixture: a file that does not parse fails" "got: $got"
fi

mv "$FIX/wf/called.yml" "$FIX/wf/other.yml"
expect "a missing called workflow fails" "$(bad "called workflow called.yml is missing")" \
    '    permissions: {contents: write}'

# --- The real callers -------------------------------------------------
results="$(check_callers "$WORKFLOWS" "$WORKFLOWS")"
callers=0
while IFS=$'\t' read -r status label reason; do
    case "$status" in
        OK) pass "permissions cover the called workflow: $label" ;;
        BAD) fail "permissions cover the called workflow: $label" "$reason" ;;
        *) continue ;;
    esac
    case "$label" in *" job "*) callers=$((callers + 1)) ;; esac
done <<< "$results"

if [ "$callers" -ge "$MIN_CALLERS" ]; then
    pass "the scan finds at least $MIN_CALLERS caller jobs"
else
    fail "the scan finds at least $MIN_CALLERS caller jobs" "found: $callers"
fi

# --- The caller examples in the docs ------------------------------------
# A repo can copy an example, so an example must pass the same check.

# extract <markdown> <folder>: writes each yaml block to its own file.
extract() {
    rm -rf "$2"
    mkdir -p "$2" || return 1
    awk -v dir="$2" '
        /^```yaml$/ { n++; file = sprintf("%s/block%02d.yml", dir, n); on = 1; next }
        /^```$/ { on = 0 }
        on { print > file }
    ' "$1"
}

# check_keys <examples-dir> <workflows-dir>
# Prints one line for each caller job that passes a wrong `with:` or
# `secrets:` set to a workflow of this repo.
check_keys() {
    ruby -ryaml -e '
        dir, wf = ARGV
        Dir.glob(File.join(dir, "*.yml")).sort.each do |file|
          doc = YAML.safe_load(File.read(file))
          next unless doc.is_a?(Hash) && doc["jobs"].is_a?(Hash)
          doc["jobs"].each do |id, job|
            name = job["uses"].to_s[%r{\A(?:\./|unibrain1/ci/)\.github/workflows/([^@/]+)(?:@|\z)}, 1]
            next unless name && File.file?(File.join(wf, name))
            called = YAML.safe_load(File.read(File.join(wf, name)))
            # YAML 1.1 reads the key "on" as the boolean true.
            on = called.key?("on") ? called["on"] : called[true]
            call = (on.is_a?(Hash) && on["workflow_call"]) || {}
            inputs = call["inputs"] || {}
            secrets = call["secrets"] || {}
            given = job["secrets"] || {}
            bad = []
            (job["with"] || {}).each_key { |k| bad << "with: #{k} is not an input of #{name}" unless inputs.key?(k) }
            if given.is_a?(Hash)
              given.each_key { |k| bad << "secrets: #{k} is not a secret of #{name}" unless secrets.key?(k) }
              secrets.each { |k, v| bad << "required secret #{k} is not passed" if (v || {})["required"] && !given.key?(k) }
            else
              bad << "secrets: #{given} is not a map"
            end
            bad.each { |b| puts "#{File.basename(file)} job #{id}: #{b}" }
          end
        end
    ' "$1" "$2" 2>&1
}

# check_doc <label> <markdown> <min-examples>
check_doc() {
    local label="$1" dir="$TMPROOT/examples" examples=0 status job reason keys
    extract "$2" "$dir" || { fail "$label: extract the examples"; return; }
    while IFS=$'\t' read -r status job reason; do
        case "$status" in
            OK) pass "$label example grants what the called workflow asks for: $job" ;;
            BAD) fail "$label example grants what the called workflow asks for: $job" "$reason" ;;
            *) continue ;;
        esac
        case "$job" in *" job "*) examples=$((examples + 1)) ;; esac
    done <<< "$(check_callers "$dir" "$WORKFLOWS")"
    if keys="$(check_keys "$dir" "$WORKFLOWS")" && [ -z "$keys" ]; then
        pass "$label examples pass only declared inputs and secrets, and each required secret"
    else
        fail "$label examples pass only declared inputs and secrets, and each required secret" "$keys"
    fi
    if [ "$examples" -ge "$3" ]; then
        pass "$label holds caller examples to check"
    else
        fail "$label holds caller examples to check" "found: $examples"
    fi
}

# Two of the examples in docs/ci-workflows.md are the node-site callers.
check_doc "docs/ci-workflows.md" "$REAL_REPO/docs/ci-workflows.md" 2
check_doc "README.md" "$REAL_REPO/README.md" 1

# --- Controls: a broken copy of the README example must fail -------------
# control <label> <check> <sed expression> <wanted reason>
control() {
    local dir="$TMPROOT/control" out
    sed "$3" "$REAL_REPO/README.md" > "$TMPROOT/README.md"
    if cmp -s "$REAL_REPO/README.md" "$TMPROOT/README.md"; then
        fail "control $1: the edit changed nothing"
        return
    fi
    extract "$TMPROOT/README.md" "$dir"
    out="$("$2" "$dir" "$WORKFLOWS")"
    if [[ "$out" == *"$4"* ]]; then
        pass "control $1: the check fails"
    else
        fail "control $1: the check does not give the reason" "wanted: $4" "got: $out"
    fi
}

control "README example with a missing scope" check_callers '/^      actions: read$/d' \
    "actions: asks read, grants none"
control "an undeclared input" check_keys 's/^    secrets:$/    with:\
      no_such_input: x\
    secrets:/' "with: no_such_input is not an input"
control "an undeclared secret" check_keys 's/^\(      \)CLAUDE_CODE_OAUTH_TOKEN: .*/&\
\1OTHER_TOKEN: x/' "secrets: OTHER_TOKEN is not a secret"
control "a missing required secret" check_keys '/^      CLAUDE_CODE_OAUTH_TOKEN: /d;/^    secrets:$/d' \
    "required secret CLAUDE_CODE_OAUTH_TOKEN is not passed"

harness_report
