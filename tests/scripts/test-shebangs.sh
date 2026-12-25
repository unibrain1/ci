#!/bin/bash
#
# Tests that each shipped script starts with "#!/usr/bin/env bash". The repo
# needs bash 5 on the Mac. A "#!/bin/bash" line runs bash 3.2 on
# macOS, so a test run under bash 5 would not test the script as it runs.
#
# Usage: bash tests/scripts/test-shebangs.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.
#
# SHEBANG_ROOT overrides the repo root. The proof-of-failure step uses it.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMPROOT="$(mktemp -d)" || exit 1

# shipped <root>: the shipped scripts under <root>, one on each line.
shipped() {
    (cd "$1" && for f in .github/scripts/*.sh; do
        [ -f "$f" ] && echo "$f"
    done)
}

# bad_shebangs <root>: each shipped script whose first line is wrong.
bad_shebangs() {
    local f
    shipped "$1" | while IFS= read -r f; do
        [ "$(head -n 1 "$1/$f")" = '#!/usr/bin/env bash' ] || echo "$f"
    done
}

# 1. The glob finds the scripts. An empty list would pass the next check.
# The count uses the same root as check 2.
ROOT="${SHEBANG_ROOT:-$REAL_REPO}"
count="$(shipped "$ROOT" | wc -l | tr -d ' ')"
if [ "$count" -ge 1 ]; then
    pass "the glob finds the shipped scripts ($count)"
else
    fail "the glob finds the shipped scripts" "found: $count (want 1 or more)"
fi

# 2. Each shipped script has the env bash shebang.
bad="$(bad_shebangs "$ROOT")"
if [ -z "$bad" ]; then
    pass "each shipped script starts with #!/usr/bin/env bash"
else
    # shellcheck disable=SC2086 # one detail line for each file name
    fail "each shipped script starts with #!/usr/bin/env bash" $bad
fi

# 3. The check fails on a copy with one #!/bin/bash line.
copy="$TMPROOT/repo"
mkdir -p "$copy/.github/scripts"
{ echo '#!/bin/bash'; tail -n +2 "$REAL_REPO/.github/scripts/check-action-pins.sh"; } \
    > "$copy/.github/scripts/check-action-pins.sh"
if [ "$(bad_shebangs "$copy")" = ".github/scripts/check-action-pins.sh" ]; then
    pass "a #!/bin/bash copy fails the check"
else
    fail "a #!/bin/bash copy fails the check" "got: [$(bad_shebangs "$copy")]"
fi

# 4. The docs name the parallel runner and the bash 5 rule.
# The pattern holds a literal $PATH on purpose.
# shellcheck disable=SC2016
for doc in CLAUDE.md README.md; do
    if grep -q 'TESTS_JOBS' "$REAL_REPO/$doc"; then
        pass "$doc describes TESTS_JOBS"
    else
        fail "$doc describes TESTS_JOBS"
    fi
    if grep -q 'bash 5' "$REAL_REPO/$doc" && ! grep -qF 'PATH="/bin:$PATH" bash tests/run.sh' "$REAL_REPO/$doc"; then
        pass "$doc requires bash 5 and has no bash 3.2 run"
    else
        fail "$doc requires bash 5 and has no bash 3.2 run"
    fi
done

harness_report
