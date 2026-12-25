#!/usr/bin/env bash
#
# Tests the "Run unit tests" step of node-site.yml.
#
# Checks: the step is once in the build job, after "Build site". Only a
# lint_script of test skips it. A stub npm and, when npm is installed, the
# real npm run the run: text. A failed test fails the step and the job. The
# node-site section of docs/ci-workflows.md names the step.
#
# Break-it controls: each check also runs against a broken scratch copy, and it
# must fail there with the reason of that check.
#
# NODE_SITE_YML and CI_DOC point the test at other copies of the two files.
#
# Usage: bash tests/workflows/test-node-site-unit-tests.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# The single quotes hold literal backticks and Ruby code on purpose.
# shellcheck disable=SC2016

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
NODE_SITE_YML="${NODE_SITE_YML:-$REAL_REPO/.github/workflows/node-site.yml}"
CI_DOC="${CI_DOC:-$REAL_REPO/docs/ci-workflows.md}"

TMPROOT="$(mktemp -d)"
mkdir -p "$TMPROOT/stubbin"

if [ ! -f "$NODE_SITE_YML" ] || [ ! -f "$CI_DOC" ]; then
    fail "input files exist" "workflow: $NODE_SITE_YML" "doc: $CI_DOC"
    harness_report
fi

cat > "$TMPROOT/facts.rb" <<'RUBY'
require "yaml"
require "json"
job = YAML.safe_load(File.read(ARGV[0]))["jobs"]["build"]
names = job["steps"].map { |s| s["name"] }
puts JSON.generate(
  "names" => names,
  "count" => names.count("Run unit tests"),
  "job_keys" => job.keys,
  "step" => job["steps"].find { |s| s["name"] == "Run unit tests" }
)
RUBY

# fact <yml> <jq-filter>
fact() { ruby "$TMPROOT/facts.rb" "$1" 2>/dev/null | jq -r "$2"; }

# Each check_* function prints the reason and returns 1 when the check fails.

check_position() {
    local build unit
    [ "$(fact "$1" '.count')" = "1" ] || { echo "build job needs exactly one Run unit tests step"; return 1; }
    build="$(fact "$1" '.names | index("Build site")')"
    unit="$(fact "$1" '.names | index("Run unit tests")')"
    [ "$build" != "null" ] && [ "$unit" -gt "$build" ] \
        || { echo "Run unit tests is not after Build site"; return 1; }
}

check_condition() {
    local cond
    cond="$(fact "$1" '.step.if')"
    [ "$cond" = "inputs.lint_script != 'test'" ] || { echo "if: is $cond"; return 1; }
    [ "$(fact "$1" '.job_keys | index("if") or index("needs")')" = "false" ] \
        || { echo "build job is conditional"; return 1; }
}

check_no_continue() {
    [ "$(fact "$1" '.step | has("continue-on-error")')" = "false" ] \
        || { echo "step has continue-on-error"; return 1; }
    [ "$(fact "$1" '.job_keys | index("continue-on-error")')" = "null" ] \
        || { echo "build job has continue-on-error"; return 1; }
}

# run_step <yml> <dir>: runs the run: text in <dir> as the runner does. npm
# gets an empty HOME and cache, and no network.
run_step() {
    fact "$1" '.step.run // ""' > "$TMPROOT/step.sh"
    [ -s "$TMPROOT/step.sh" ] || { echo "no run: text"; return 99; }
    (cd "$2" && HOME="$TMPROOT/home" npm_config_cache="$TMPROOT/cache" \
        npm_config_offline=true npm_config_update_notifier=false \
        bash -e "$TMPROOT/step.sh" 2>&1)
}

check_stub() {
    local calls="$TMPROOT/npm-calls" want out rc
    cat > "$TMPROOT/stubbin/npm" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$calls"
exit "\${NPM_EXIT:-0}"
STUB
    chmod +x "$TMPROOT/stubbin/npm"
    for want in 0 3; do
        rm -f "$calls"
        out="$(PATH="$TMPROOT/stubbin:$PATH" NPM_EXIT="$want" run_step "$1" "$TMPROOT")"; rc=$?
        [ "$rc" -eq "$want" ] || { echo "npm exit $want: step exit $rc: $out"; return 1; }
        [ "$(cat "$calls" 2>/dev/null)" = "run --if-present test" ] \
            || { echo "npm got '$(cat "$calls" 2>/dev/null)'"; return 1; }
    done
}

# site <name> <package.json>: makes a fresh site folder and prints its path.
site() {
    rm -rf "${TMPROOT:?}/$1"
    mkdir -p "$TMPROOT/$1"
    echo "$2" > "$TMPROOT/$1/package.json"
    echo "$TMPROOT/$1"
}

check_real_npm() {
    local dir out rc
    dir="$(site none '{"name":"s","version":"1.0.0"}')"
    out="$(run_step "$1" "$dir")"; rc=$?
    [ "$rc" -eq 0 ] || { echo "no test script: exit $rc: $out"; return 1; }
    dir="$(site good '{"name":"s","version":"1.0.0","scripts":{"test":"echo ran > ran"}}')"
    out="$(run_step "$1" "$dir")"; rc=$?
    [ "$rc" -eq 0 ] || { echo "passing test: exit $rc: $out"; return 1; }
    [ -f "$dir/ran" ] || { echo "passing test: the test script did not run"; return 1; }
    dir="$(site bad '{"name":"s","version":"1.0.0","scripts":{"test":"exit 3"}}')"
    out="$(run_step "$1" "$dir")"; rc=$?
    [ "$rc" -eq 3 ] || { echo "failing test: exit $rc, wanted 3: $out"; return 1; }
}

# The step name must be in the node-site section, not only somewhere in the doc.
check_doc() {
    awk '/^## /{in_section = ($0 == "## `node-site.yml`")} in_section' "$1" \
        | grep -F '`Run unit tests`' > /dev/null \
        || { echo "node-site section does not name the Run unit tests step"; return 1; }
}

# real <label> <function> <file>
real() {
    local out
    if out="$("$2" "$3")"; then pass "$1"; else fail "$1" "$out"; fi
}

# control <label> <function> <source> <reason> <ruby-code>: the code edits the
# string t. The check must then fail for <reason>. A no-op edit fails.
control() {
    local broken="$TMPROOT/broken" out
    rm -f "$broken"
    if ! out="$(ruby -e 't = File.read(ARGV[0]); old = t.dup' -e "$5" \
        -e 'abort "no-op edit" if t == old; File.write(ARGV[1], t)' "$3" "$broken" 2>&1)"; then
        fail "control $1: the edit did not apply" "$out"
        return
    fi
    if out="$("$2" "$broken")"; then
        fail "control $1: check passed on the broken copy"
        return
    fi
    case "$out" in
        *"$4"*) pass "control $1: check failed as expected" ;;
        *) fail "control $1: check failed for another reason" "wanted: $4" "got: $out" ;;
    esac
}

real "step: once in build, after Build site" check_position "$NODE_SITE_YML"
real "step: only lint_script test skips it" check_condition "$NODE_SITE_YML"
real "continue: no continue-on-error on the step or the job" check_no_continue "$NODE_SITE_YML"
real "stub npm: run --if-present test, same exit code" check_stub "$NODE_SITE_YML"
real "doc: node-site section names the step" check_doc "$CI_DOC"

control "remove the step" check_position "$NODE_SITE_YML" "exactly one" \
    't.sub!("- name: Run unit tests", "- name: Other")'
control "step before Build site" check_position "$NODE_SITE_YML" "not after Build site" \
    'b = t.slice!(/^      - name: Run unit tests\n.*?--if-present test\n/m); t.sub!("      - name: Build site\n") { b + $& } if b'
control "other if:" check_condition "$NODE_SITE_YML" "if: is" \
    't.sub!(%q(!= '\''test'\''), %q(== '\''test'\''))'
control "conditional job" check_condition "$NODE_SITE_YML" "job is conditional" \
    't.sub!("  build:\n", "  build:\n    if: false\n")'
control "step continues on error" check_no_continue "$NODE_SITE_YML" "step has" \
    't.sub!("- name: Run unit tests\n", "\\0        continue-on-error: true\n")'
control "job continues on error" check_no_continue "$NODE_SITE_YML" "build job has" \
    't.sub!("  build:\n", "  build:\n    continue-on-error: true\n")'
control "exit code lost" check_stub "$NODE_SITE_YML" "npm exit 3" \
    't.sub!("--if-present test\n", "--if-present test || true\n")'
control "doc does not name the step" check_doc "$CI_DOC" "does not name" \
    't.gsub!("`Run unit tests`", "`Tests`")'

if command -v npm > /dev/null 2>&1; then
    real "real npm: no script and passing pass, failing fails" check_real_npm "$NODE_SITE_YML"
    control "no --if-present" check_real_npm "$NODE_SITE_YML" "no test script" \
        't.sub!("npm run --if-present test", "npm run test")'
    control "test script not run" check_real_npm "$NODE_SITE_YML" "did not run" \
        't.sub!("npm run --if-present test", "npm run --if-present tset")'
else
    echo "SKIP: real npm cases (npm is not installed)"
fi

harness_report
