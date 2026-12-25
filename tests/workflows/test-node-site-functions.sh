#!/bin/bash
#
# Tests the functions_directories input and the "Compile Pages Functions"
# step of node-site.yml. The run: block runs with a stub npx.
#
# NODE_SITE_YML points the test at another copy of the workflow.
#
# Usage: bash tests/workflows/test-node-site-functions.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# The single quotes hold literal ${{ }} and $( ) on purpose.
# shellcheck disable=SC2016

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
NODE_SITE_YML="${NODE_SITE_YML:-$REAL_REPO/.github/workflows/node-site.yml}"

TMPROOT="$(mktemp -d)"
mkdir -p "$TMPROOT/bin" "$TMPROOT/repo/sites/one" "$TMPROOT/repo/sites/two"
REPO="$(cd "$TMPROOT/repo" && pwd -P)"
CALLS="$TMPROOT/calls"

# The stub reads stdin, as a real tool can.
cat > "$TMPROOT/bin/npx" <<STUB
#!/bin/bash
cat > /dev/null
echo "\$(pwd -P) \$*" >> "$CALLS"
exit "\${NPX_EXIT:-0}"
STUB
chmod +x "$TMPROOT/bin/npx"

# yaml <ruby-expression>: prints one fact of the workflow.
yaml() {
    ruby -ryaml -e 'd = YAML.safe_load(File.read(ARGV[0])); puts eval(ARGV[1])' "$NODE_SITE_YML" "$1"
}
STEP='d["jobs"]["functions"]["steps"].find { |s| s["name"] == "Compile Pages Functions" }'
INPUT='(d["on"] || d[true])["workflow_call"]["inputs"]["functions_directories"]'

yaml "${STEP}[\"run\"]" > "$TMPROOT/step.sh"

# run_step <value> [npx exit]: sets OUT and RC.
run_step() {
    rm -f "$CALLS"
    OUT="$(cd "$REPO" && PATH="$TMPROOT/bin:$PATH" RUNNER_TEMP=/rt NPX_EXIT="${2:-0}" \
        FUNCTIONS_DIRECTORIES="$1" bash -e "$TMPROOT/step.sh" 2>&1)"
    RC=$?
}

# The step must pin Wrangler to an exact X.Y.Z version. The test reads the
# version from the step, so a pin update needs no test change.
WRANGLER="$(grep -oE '&& npx --yes wrangler[^[:space:]]*' "$TMPROOT/step.sh" | head -n 1 | sed 's/^&& npx --yes //')"
if [[ "$WRANGLER" =~ ^wrangler@[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    pass "wrangler is pinned to an exact version"
else
    fail "wrangler is pinned to an exact version" "got: ${WRANGLER:-no wrangler call}"
fi

# line <folder> <n>: the call that the stub records.
line() { echo "$1 --yes $WRANGLER pages functions build --outdir /rt/functions/$2"; }

# expect <label> <wanted exit> <wanted calls>
expect() {
    local got
    got="$(cat "$CALLS" 2>/dev/null)"
    if [ "$RC" -eq "$2" ] && [ "$got" = "$3" ]; then
        pass "$1"
    else
        fail "$1" "exit $RC, wanted $2" "calls: $got" "output: $OUT"
    fi
}

got="$(yaml "$INPUT.values_at(\"type\", \"required\", \"default\").join(\",\")")"
if [ "$got" = "string,false,." ]; then pass "input: string, optional, default ."; else fail "input: string, optional, default ." "got: $got"; fi

got="$(yaml "${STEP}[\"env\"][\"FUNCTIONS_DIRECTORIES\"]")"
if [ "$got" = '${{ inputs.functions_directories }}' ] && ! grep -q '\${{' "$TMPROOT/step.sh"; then
    pass "env: the value reaches the step through env only"
else
    fail "env: the value reaches the step through env only" "env: $got"
fi

run_step "."
expect "default compiles at the repo root" 0 "$(line "$REPO" 1)"

run_step $'sites/one\n\nsites/two\n'
expect "two folders compile once each, with separate outdirs" 0 \
    "$(line "$REPO/sites/one" 1; line "$REPO/sites/two" 2)"

run_step $'sites/one\nsites/two' 3
expect "a compile failure stops the step" 3 "$(line "$REPO/sites/one" 1)"

run_step $'sites/none\nsites/two'
expect "a missing folder fails the step" 1 ""

run_step ""
expect "an empty list fails the step" 1 ""

for name in /etc .. sites/../.. sites/.. -x 'a b' '$(id)' 'x;id'; do
    run_step "$name"
    expect "bad folder name '$name' is refused" 1 ""
done

harness_report
