#!/bin/bash
#
# Tests that the shellcheck step in .github/workflows/self-test.yml is
# pinned: SHELLCHECK_VERSION equals the version that README.md names for a
# local install, SHELLCHECK_SHA256 is a 64-digit hex value, the step checks
# the download with `sha256sum -c`, the step sets `shellcheck=` one time
# to the extracted binary under $RUNNER_TEMP, and the step runs no binary
# from PATH. A shellcheck from PATH can differ from the pinned version, and
# then local lint and CI lint give different findings.
#
# It also tests that the actionlint step comes after the shellcheck step and
# runs with -shellcheck "$SHELLCHECK_BIN", the pinned binary. These repo rules
# apply to the shell files: each `shellcheck disable=SC2016` has a reason
# (on the same line after #, or in a plain comment line directly above, not a
# directive line of shellcheck), and the files in PIPEFAIL_FILES have no
# `printf ... | grep -q` (or -m, -L) or `echo ... | grep -q` pipe (SC2337).
# CLAUDE.md names the pinned version too.
#
# Usage: bash tests/workflows/test-self-test-shellcheck.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="$REAL_REPO/.github/workflows/self-test.yml"
README="$REAL_REPO/README.md"

TMPROOT="$(mktemp -d)" || exit 1

# step_fields <workflow> <out-dir>
# Writes the env values and the run text of the step named shellcheck to
# <out-dir>/version, <out-dir>/sha and <out-dir>/run. A missing value gives
# an empty file. Returns 1 when the step is absent or the file is not YAML.
step_fields() {
    mkdir -p "$2" || return 1
    ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        step = (doc["jobs"] || {}).values.flat_map { |j| j["steps"] || [] }
                                  .find { |s| s["name"] == "shellcheck" }
        exit 1 if step.nil?
        env = step["env"] || {}
        File.write(File.join(ARGV[1], "version"), env["SHELLCHECK_VERSION"].to_s)
        File.write(File.join(ARGV[1], "sha"), env["SHELLCHECK_SHA256"].to_s)
        File.write(File.join(ARGV[1], "run"), step["run"].to_s)
    ' "$1" "$2"
}

# check_pin <workflow> <readme> <work-dir>
# Prints one reason for each broken rule. Returns 1 when any rule is broken.
check_pin() {
    local wf="$1" rd="$2" dir="$3" bad=0 version sha readme_versions assigns
    if ! step_fields "$wf" "$dir"; then
        echo "no step named shellcheck in $wf"
        return 1
    fi
    version="$(cat "$dir/version")"
    sha="$(cat "$dir/sha")"
    readme_versions="$(grep -oE 'shellcheck [0-9]+\.[0-9]+\.[0-9]+' "$rd" | sed 's/^shellcheck //' | sort -u)"
    if ! printf '%s' "$version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        echo "SHELLCHECK_VERSION is not X.Y.Z: [$version]"
        bad=1
    elif [ "$readme_versions" != "$version" ]; then
        echo "README names [$(printf '%s' "$readme_versions" | tr '\n' ' ')], the workflow pins [$version]"
        bad=1
    fi
    if ! printf '%s' "$sha" | grep -qE '^[0-9a-f]{64}$'; then
        echo "SHELLCHECK_SHA256 is not 64 hex digits: [$sha]"
        bad=1
    fi
    if ! grep -qE 'sha256sum -c' "$dir/run"; then
        echo "the step does not run sha256sum -c"
        bad=1
    fi
    if grep -qE '(^|[[:space:];&|(])shellcheck([[:space:]]|$)' "$dir/run"; then
        echo "the step calls shellcheck from PATH"
        bad=1
    fi
    # A `shellcheck=$(command -v shellcheck)` passes the check above but
    # still runs the shellcheck from PATH. So the one assignment must name
    # the binary that the tarball extracts.
    assigns="$(grep -cE '^[[:space:]]*shellcheck=' "$dir/run")"
    # shellcheck disable=SC2016 # the pattern holds a literal $
    if [ "$assigns" -ne 1 ] \
        || ! grep -qE '^[[:space:]]*shellcheck="\$RUNNER_TEMP/[^"$]*\$\{SHELLCHECK_VERSION\}[^"$]*/shellcheck"$' "$dir/run"; then
        echo "the step does not set shellcheck= one time to \$RUNNER_TEMP/...\${SHELLCHECK_VERSION}.../shellcheck"
        bad=1
    fi
    return "$bad"
}

# --- The real files -------------------------------------------------------
if [ ! -f "$WORKFLOW" ] || [ ! -f "$README" ]; then
    fail "workflow and README exist" "$WORKFLOW" "$README"
    harness_report
fi

if WHY="$(check_pin "$WORKFLOW" "$README" "$TMPROOT/real")"; then
    pass "shellcheck step is pinned, checked, and matches README.md"
else
    fail "shellcheck step is pinned, checked, and matches README.md" "$WHY"
fi

# check_actionlint <workflow>
# Prints one reason for each broken rule. Returns 1 when any rule is broken.
check_actionlint() {
    # shellcheck disable=SC2016 # the single-quoted Ruby program holds $ that the shell must not expand
    ruby -ryaml -e '
        doc = YAML.safe_load(File.read(ARGV[0]))
        steps = (doc["jobs"] || {}).values.flat_map { |j| j["steps"] || [] }
        sc = steps.index { |s| s["name"] == "shellcheck" }
        al = steps.index { |s| s["name"] == "actionlint" }
        bad = []
        if sc.nil? || al.nil?
          bad << "no step named shellcheck or actionlint"
        else
          bad << "the actionlint step comes before the shellcheck step" if al < sc
          sc_run = steps[sc]["run"].to_s
          al_run = steps[al]["run"].to_s
          unless sc_run.include?(%q(echo "SHELLCHECK_BIN=$shellcheck" >> "$GITHUB_ENV"))
            bad << "the shellcheck step does not write SHELLCHECK_BIN to GITHUB_ENV"
          end
          unless al_run =~ /actionlint" .*-shellcheck "\$SHELLCHECK_BIN"/
            bad << "actionlint does not run with -shellcheck \"$SHELLCHECK_BIN\""
          end
          unless al_run.include?(%q(: "${SHELLCHECK_BIN:?))
            bad << "the actionlint step does not stop on an empty SHELLCHECK_BIN"
          end
        end
        puts bad
        exit(bad.empty? ? 0 : 1)
    ' "$1"
}

# sc2016_without_reason <file>...
# Prints each `shellcheck disable=SC2016` line that has no reason: no text
# after a # on the same line, and no plain comment line directly above it. A
# directive line of shellcheck above does not count as a reason.
sc2016_without_reason() {
    awk '
        FNR == 1 { prev = "" }
        /^[[:space:]]*#[[:space:]]*shellcheck disable=SC2016/ {
            if ($0 !~ /SC2016[[:space:]]*#[[:space:]]*[^[:space:]]/ &&
                (prev !~ /^[[:space:]]*#/ || prev ~ /shellcheck /))
                print FILENAME ":" FNR
        }
        { prev = $0 }
    ' "$@"
}

# grep_q_pipes <file>...
# Prints each line that pipes printf or echo into grep -q, -m or -L.
# In pipefail mode, shellcheck reports it as SC2337.
grep_q_pipes() {
    grep -nE '(printf|echo)[^|]*\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*[qmL]' "$@"
}

if WHY="$(check_actionlint "$WORKFLOW")"; then
    pass "actionlint runs after shellcheck, with the pinned binary"
else
    fail "actionlint runs after shellcheck, with the pinned binary" "$WHY"
fi

# The files that the lint key and the workflows check. git ls-files keeps
# out node_modules and the files that .gitignore names.
LINT_FILES=()
while IFS= read -r f; do
    LINT_FILES+=("$REAL_REPO/$f")
done < <(git -C "$REAL_REPO" ls-files --cached --others --exclude-standard -- \
    'tests/*.sh' '.github/scripts/*.sh' '.github/workflows/*.yml')

# The files where shellcheck found SC2337 (pipefail mode). actionlint checks each
# workflow run block as a pipefail script, also when the block sets no shell.
PIPEFAIL_FILES=()
for f in .github/scripts/check-action-pins.sh .github/workflows/claude-review.yml \
    .github/workflows/claude.yml .github/workflows/dependabot-automerge.yml; do
    PIPEFAIL_FILES+=("$REAL_REPO/$f")
done

if [ "${#LINT_FILES[@]}" -eq 0 ]; then
    fail "git ls-files lists the lint files"
else
    WHY="$(sc2016_without_reason "${LINT_FILES[@]}")"
    if [ -z "$WHY" ]; then
        pass "each shellcheck disable=SC2016 has a reason"
    else
        fail "each shellcheck disable=SC2016 has a reason" "$WHY"
    fi
    WHY="$(grep_q_pipes "${PIPEFAIL_FILES[@]}")"
    for f in "${PIPEFAIL_FILES[@]}"; do
        [ -f "$f" ] || WHY="${WHY}${WHY:+$'\n'}missing file: $f"
    done
    if [ -z "$WHY" ]; then
        pass "no printf or echo pipe into grep -q (SC2337)"
    else
        fail "no printf or echo pipe into grep -q (SC2337)" "$WHY"
    fi
fi

# CLAUDE.md names the pinned version in its Lint rule.
CLAUDE_MD="$REAL_REPO/CLAUDE.md"
PIN="$(cat "$TMPROOT/real/version" 2>/dev/null)"
if [ -n "$PIN" ] && tr -s '[:space:]' ' ' < "$CLAUDE_MD" | grep -qF "Use shellcheck $PIN,"; then
    pass "CLAUDE.md names shellcheck $PIN"
else
    fail "CLAUDE.md names shellcheck $PIN" "$(grep -n 'Use shellcheck' "$CLAUDE_MD")"
fi

# --- Negative controls: each changed copy must fail -----------------------
# expect_broken <label> <workflow> <readme>
expect_broken() {
    local label="$1" out
    if out="$(check_pin "$2" "$3" "$TMPROOT/ctl")"; then
        fail "control: $label fails the check"
    else
        pass "control: $label fails the check ($out)"
    fi
}

CTL="$TMPROOT/copies"
mkdir -p "$CTL"

sed -E 's/shellcheck [0-9]+\.[0-9]+\.[0-9]+/shellcheck 0.10.0/' "$README" > "$CTL/readme-old.md"
expect_broken "README names another version" "$WORKFLOW" "$CTL/readme-old.md"

sed -E 's/SHELLCHECK_VERSION: [0-9]+\.[0-9]+\.[0-9]+/SHELLCHECK_VERSION: 0.10.0/' "$WORKFLOW" > "$CTL/wf-version.yml"
expect_broken "workflow pins another version" "$CTL/wf-version.yml" "$README"

sed 's/\(SHELLCHECK_SHA256: \).*/\1abc123/' "$WORKFLOW" > "$CTL/wf-sha.yml"
expect_broken "short SHELLCHECK_SHA256" "$CTL/wf-sha.yml" "$README"

sed 's/sha256sum -c -/cat/' "$WORKFLOW" > "$CTL/wf-nosum.yml"
expect_broken "no sha256sum -c" "$CTL/wf-nosum.yml" "$README"

# shellcheck disable=SC2016 # the sed pattern holds a literal $
sed 's/^\( *\)"\$shellcheck" tests/\1shellcheck tests/' "$WORKFLOW" > "$CTL/wf-path.yml"
expect_broken "bare shellcheck from PATH" "$CTL/wf-path.yml" "$README"

# shellcheck disable=SC2016 # the sed text holds a literal $
sed 's#^\( *\)shellcheck=.*#\1shellcheck="$(command -v shellcheck)"#' "$WORKFLOW" > "$CTL/wf-lookup.yml"
expect_broken "shellcheck= from a PATH lookup" "$CTL/wf-lookup.yml" "$README"

# expect_actionlint_broken <label> <workflow>
expect_actionlint_broken() {
    local out
    if out="$(check_actionlint "$2")"; then
        fail "control: $1 fails the actionlint check"
    else
        pass "control: $1 fails the actionlint check ($out)"
    fi
}

# shellcheck disable=SC2016 # the sed pattern holds a literal $
sed 's/ -shellcheck "\$SHELLCHECK_BIN"//' "$WORKFLOW" > "$CTL/wf-al-path.yml"
expect_actionlint_broken "actionlint with no -shellcheck" "$CTL/wf-al-path.yml"

sed '/SHELLCHECK_BIN:?/d' "$WORKFLOW" > "$CTL/wf-al-guard.yml"
expect_actionlint_broken "no empty-value guard" "$CTL/wf-al-guard.yml"

# shellcheck disable=SC2016 # the sed pattern holds a literal $
sed '/SHELLCHECK_BIN=\$shellcheck/d' "$WORKFLOW" > "$CTL/wf-al-env.yml"
expect_actionlint_broken "no SHELLCHECK_BIN in GITHUB_ENV" "$CTL/wf-al-env.yml"

ruby -ryaml -e '
    doc = YAML.safe_load(File.read(ARGV[0]))
    doc["jobs"].each_value do |j|
      st = j["steps"] || []
      sc = st.index { |s| s["name"] == "shellcheck" }
      al = st.index { |s| s["name"] == "actionlint" }
      st[sc], st[al] = st[al], st[sc] if sc && al
    end
    File.write(ARGV[1], doc.to_yaml)
' "$WORKFLOW" "$CTL/wf-al-order.yml"
expect_actionlint_broken "actionlint before shellcheck" "$CTL/wf-al-order.yml"

# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' '# shellcheck disable=SC2016' 'echo '"'"'$x'"'"'' > "$CTL/no-reason.sh"
# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' 'x=1' '# shellcheck disable=SC2016 #' 'echo '"'"'$x'"'"'' > "$CTL/empty-reason.sh"
# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' '# shellcheck disable=SC2034' '# shellcheck disable=SC2016' 'echo '"'"'$x'"'"'' > "$CTL/directive-above.sh"
for f in no-reason.sh empty-reason.sh directive-above.sh; do
    if [ -n "$(sc2016_without_reason "$CTL/$f")" ]; then
        pass "control: $f fails the SC2016 reason check"
    else
        fail "control: $f fails the SC2016 reason check"
    fi
done
# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' '# the awk program is literal' '# shellcheck disable=SC2016' 'echo '"'"'$x'"'"'' \
    '# shellcheck disable=SC2016 # the jq program is literal' 'echo '"'"'$y'"'"'' > "$CTL/with-reason.sh"
if [ -z "$(sc2016_without_reason "$CTL/with-reason.sh")" ]; then
    pass "control: with-reason.sh passes the SC2016 reason check"
else
    fail "control: with-reason.sh passes the SC2016 reason check"
fi

# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' 'if printf '"'"'%s'"'"' "$x" | grep -qE '"'"'^a$'"'"'; then :; fi' \
    'echo "$y" | grep -q b || true' > "$CTL/pipes.sh"
if [ "$(grep_q_pipes "$CTL/pipes.sh" | wc -l | tr -d ' ')" = "2" ]; then
    pass "control: pipes.sh has 2 pipes into grep -q"
else
    fail "control: pipes.sh has 2 pipes into grep -q" "$(grep_q_pipes "$CTL/pipes.sh")"
fi
# shellcheck disable=SC2016 # the fixture text is literal shell
printf '%s\n' 'if grep -qE '"'"'^a$'"'"' <<< "$x"; then :; fi' > "$CTL/herestring.sh"
if [ -z "$(grep_q_pipes "$CTL/herestring.sh")" ]; then
    pass "control: herestring.sh has no pipe into grep -q"
else
    fail "control: herestring.sh has no pipe into grep -q"
fi

# A control that changed nothing would prove nothing: the sed edits must differ.
for f in wf-version.yml wf-sha.yml wf-nosum.yml wf-path.yml wf-lookup.yml \
    wf-al-path.yml wf-al-guard.yml wf-al-env.yml wf-al-order.yml; do
    if cmp -s "$WORKFLOW" "$CTL/$f"; then
        fail "control copy $f differs from the workflow"
    fi
done
if cmp -s "$README" "$CTL/readme-old.md"; then
    fail "control copy readme-old.md differs from README.md"
fi

harness_report
