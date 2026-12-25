#!/usr/bin/env bash
#
# Tests the file reach of @claude in claude.yml. Tag mode always
# adds bare Read, Grep, Glob and LS, so only the settings: input limits the
# reach. A gh command can print the environment (--jq) or post a file (-F),
# so the test also holds the exact tool list. allowed_bots keeps the token out
# of .git/config, and the header step does the same for the checkout token. See
# docs/ci-workflows.md, "File reach of `@claude`". The test also holds the
# comment filter of the action step.
#
# The test checks the workflow text, and it runs the script of the header step
# on a scratch repo. It cannot check what Claude Code or the action does.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-claude-file-reach.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"
CLAUDE="$WORKFLOW_DIR/claude.yml"

# The settings: input, with its lines joined by a space. Only this value
# passes, because another key can widen the reach.
WANT_SETTINGS='settings: | { "permissions": { "blockReadsOutsideWorkingDirectories": true, "deny": ["Read(./.git/**)", "Bash(gh pr view:*)", "Bash(gh issue view:*)"] } }'
# With this input, the action writes no token to .git/config.
WANT_BOTS='allowed_bots: "github-actions[bot]"'
# The comment filter. The first part is the author whose role the job if:
# checks. claude[bot] keeps the list from being empty.
# shellcheck disable=SC2016 # the expression is literal workflow text
WANT_ACTORS='include_comments_by_actor: "${{ github.event.comment.user.login || github.event.review.user.login || github.event.issue.user.login }},claude[bot]"'
# The only --add-dir lines. Each more folder is more reach.
# shellcheck disable=SC2016 # the expression is literal workflow text
WANT_LOGDIR='--add-dir ${{ runner.temp }}/github-ci-logs'
WANT_IMGDIR='--add-dir /tmp/github-images'
# The only other claude_args lines. Another flag can add tools or turn the
# permission checks off.
WANT_MODE='--permission-mode default'
# The action also denies its git-push.sh wrapper for this rule.
WANT_DENY='--disallowedTools "Bash(git push:*)"'
# shellcheck disable=SC2016 # the expression is literal workflow text
WANT_MODEL='--model ${{ inputs.model }}'
# shellcheck disable=SC2016 # the expression is literal workflow text
WANT_TOOLS='"Bash(gh pr diff:*)${{ inputs.extra_allowed_tools != '"''"' && format('"',{0}'"', inputs.extra_allowed_tools) || '"''"' }}"'
# shellcheck disable=SC2016 # the variable is literal workflow text
WANT_MKDIR='run: mkdir -p "${RUNNER_TEMP}/github-ci-logs" /tmp/github-images'
# The header step, from its "- name:" line to the end of its script. It must be
# the next step after the checkout.
HEADER_NAME='      - name: Move the checkout token to .git/config'
WANT_HEADER="$(cat << 'EOF'
        if: steps.fork.outputs.fork == 'false'
        run: |
          set -euo pipefail
          key='http.https://github.com/.extraheader'
          header="$(git config --get "$key")" || {
            echo "::error::No checkout token is in the git config, so @claude does not run."
            exit 1
          }
          { git config --local --get-regexp '^includeif\..*\.path$' || true; } | cut -d' ' -f2- | while IFS= read -r file; do
            if [ -f "$file" ]; then git config --file "$file" --unset-all "$key" || true; fi
          done
          git config --local "$key" "$header"
          if [ "$(git config --show-origin --get-all "$key" | cut -f1)" != "file:.git/config" ]; then
            echo "::error::The checkout token is still in a file other than .git/config, so @claude does not run."
            exit 1
          fi
EOF
)"

# The checkout step, from its "- name:" line. The action SHA can change, so it
# is cut off. Another input, such as submodules: or token:, can change where
# the token goes, so the test holds the whole step.
CHECKOUT_NAME='      - name: Checkout repository'
WANT_CHECKOUT="$(cat << 'EOF'
        if: steps.fork.outputs.fork == 'false'
        uses: actions/checkout@
        with:
          fetch-depth: 1
EOF
)"

# checkout_step <file>
# Prints the lines below the name of the checkout step, with no comment, empty
# line or SHA.
checkout_step() {
    awk -v name="$CHECKOUT_NAME" '
        /^      - / || /^  [^ #]/ { on = ($0 == name); if (on) next }
        on && !/^ *(#|$)/ { sub(/actions\/checkout@.*/, "actions/checkout@"); print }
    ' "$1"
}

# header_step <file>
# Prints the lines below the name of the header step, with no comment or empty
# line. It prints them only when the step before it is the checkout step.
header_step() {
    awk -v name="$HEADER_NAME" '
        /^      - / || /^  [^ #]/ { on = ($0 == name && checkout); checkout = 0; if (on) next }
        /^        uses: actions\/checkout@/ { checkout = 1 }
        on && !/^ *(#|$)/
    ' "$1"
}

# check_file <file>
# Prints "<file> <reason>" for each problem. A step ends at the next step
# ("      - ") or the next job. In claude_args, each line must be a known
# line. A bare value line is unknown, because --add-dir takes more than one
# value.
check_file() {
    if [ "$(checkout_step "$1")" != "$WANT_CHECKOUT" ]; then
        echo "$1 the checkout step is not the expected step"
    fi
    if [ "$(grep -v '^ *#' "$1" | grep -ci 'actions/checkout@')" -ne 1 ]; then
        echo "$1 needs 1 checkout step"
    fi
    if [ "$(header_step "$1")" != "$WANT_HEADER" ]; then
        echo "$1 the step after the checkout is not the expected header step"
    fi
    awk -v wantdeny="$WANT_DENY" -v file="$1" -v wantset="$WANT_SETTINGS" -v logdir="$WANT_LOGDIR" \
        -v imgdir="$WANT_IMGDIR" -v wantmkdir="$WANT_MKDIR" \
        -v wantmode="$WANT_MODE" -v wantmodel="$WANT_MODEL" \
        -v wanttools="$WANT_TOOLS" -v wantbots="$WANT_BOTS" \
        -v wantactors="$WANT_ACTORS" '
        function bad(what) { print file " " what }
        function close_step() {
            if (isclaude) { claudeif = stepif; madeif = mkif; made = hasmk }
            else if (mk && !n) { hasmk = 1; mkif = stepif }
            if (isclaude && stepenv) actenv = 1
            isclaude = 0; mk = 0; stepif = ""; block = ""; stepenv = 0
        }
        /^  [^ #][^:]*:[ ]*$/ { close_step(); if (!n) hasmk = 0 }
        /^      - / { close_step() }
        /^        if: / { stepif = $0 }
        { line = $0; sub(/^ +/, "", line) }
        /^(    )?["\x27]?env["\x27]?[ ]*:/ { wideenv = 1 }
        /^(      - |        )["\x27]?env["\x27]?[ ]*:/ { stepenv = 1 }
        line == wantmkdir && /^        run:/ { mk = 1 }
        !/^ *#/ && index($0, "anthropics/claude-code-action") { isclaude = 1; n++ }
        /^      [^ #]/ { input = line }
        input == "extra_allowed_tools:" && /^        default:/ { extradef = line }
        isclaude && /^          [^ #]/ {
            block = line; sub(/:.*/, "", block)
            if (block !~ /^(claude_code_oauth_token|additional_permissions|allowed_bots|include_comments_by_actor|settings|claude_args)$/) badkey = badkey " " block
            if (block == "settings") settings = settings line
            if (block == "allowed_bots") bots = bots line
            if (block == "include_comments_by_actor") actors = actors line
            if (block == "claude_args") argskey = argskey line
            next
        }
        isclaude && /^            / && block == "settings" { settings = settings " " line }
        isclaude && /^            / && block == "claude_args" {
            if (line ~ /(^|[,"\x27 ])(Read|Grep|Glob)($|[,"\x27 ($])/) read_entry = 1
            if (line == logdir) nlog++
            else if (line == imgdir) nimg++
            else if (index(line, "--add-dir")) other_dir = 1
            if (line == "--allowedTools") { ntools++; value_next = 1; next }
            if (value_next) tools = line
            else if (line == wantmode) nmode++
            else if (line == wantmodel) nmodel++
            else if (line == wantdeny) ndeny++
            else if (!index(line, "--add-dir")) other = other " " line
            value_next = 0
        }
        END {
            close_step()
            if (n != 1 || ntools != 1) bad("needs 1 claude-code-action step with 1 --allowedTools, found " n + 0 " and " ntools + 0)
            if (read_entry) bad("claude_args has a Read, Grep or Glob entry")
            if (nmode != 1 || nmodel != 1) bad("--permission-mode or --model is not the expected line")
            if (ndeny != 1) bad("the git push deny line is not there once")
            if (argskey != "claude_args: >-") bad("the claude_args key line is not the expected line: " argskey)
            if (other != "") bad("claude_args has an unknown line:" other)
            if (tools != wanttools) bad("--allowedTools is not the expected list: " tools)
            if (wideenv) bad("the workflow or the job has an env:")
            if (actenv) bad("the action step has an env:")
            if (badkey != "") bad("the action step has an unknown input:" badkey)
            if (bots != wantbots) bad("allowed_bots is not the expected value: " (bots == "" ? "(none)" : bots))
            if (actors != wantactors) bad("include_comments_by_actor is not the expected value: " (actors == "" ? "(none)" : actors))
            if (extradef != "default: \"\"") bad("extra_allowed_tools does not have an empty default")
            if (settings != wantset) bad("settings is not the expected value: " (settings == "" ? "(none)" : settings))
            if (nlog != 1 || nimg != 1 || other_dir) bad("--add-dir lines are not exactly the 2 folders")
            if (!made) bad("no step before the action makes both folders")
            else if (madeif != claudeif) bad("the folder step and the action step have a different if:")
        }
    ' "$1"
}

TMPROOT="$(mktemp -d)"

# Positive scenario: the real workflow.
if ! out="$(check_file "$CLAUDE" 2>&1)"; then
    fail "claude.yml limits the file reach" "check_file failed: $out"
elif [ -n "$out" ]; then
    fail "claude.yml limits the file reach" "$out"
else
    pass "claude.yml limits the file reach"
fi

# mutant <label> <reason> <awk program>
# Changes a copy of claude.yml with the awk program. The check must then
# report <reason>. An unchanged copy is a failure of the case itself.
mutant() {
    local out copy="$TMPROOT/mutant.yml"
    if ! awk "$3" "$CLAUDE" > "$copy"; then
        fail "$1" "awk failed"
        return
    fi
    if cmp -s "$CLAUDE" "$copy"; then
        fail "$1" "the change did not apply"
        return
    fi
    out="$(check_file "$copy" 2>&1)"
    case "$out" in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "expected: $2" "got: ${out:-no problem}" ;;
    esac
}

mutant "a second Claude step fails" "needs 1 claude-code-action step" \
    '{ print } END { print "      - uses: anthropics/claude-code-action@0" }'
# shellcheck disable=SC2016 # awk code, not shell: $0 is the awk line
mutant "a second Claude step with a quoted uses: fails" "needs 1 claude-code-action step" \
    '{ print } END { print "      - \"uses\": \"anthropics/claude-code-action@0\"" }'
mutant "a flag on the claude_args key line fails" "the claude_args key line is not" \
    '{ sub(/claude_args: >-$/, "claude_args: --allowedTools Bash") } { print }'
mutant "no git push deny line fails" "the git push deny line is not there" \
    '!/--disallowedTools "Bash/'
mutant "another deny rule fails" "the git push deny line is not there" \
    '{ sub(/Bash\(git push:/, "Bash(git pull:") } { print }'
HEADER_MSG="the step after the checkout is not the expected header step"
mutant "no header step fails" "$HEADER_MSG" \
    '/name: Move the checkout token/ { skip = 1; next } skip && /^      [^ ]/ { skip = 0 } !skip'
mutant "a header step with another if: fails" "$HEADER_MSG" \
    '/name: Move the checkout token/ { print; getline; sub(/false/, "true") } { print }'
mutant "a header step with no check at its end fails" "$HEADER_MSG" \
    '!/^            exit 1$/ || !seen++ { print }'
mutant "a step between the checkout and the header step fails" "$HEADER_MSG" \
    '/name: Move the checkout token/ { print "      - run: echo x" } { print }'
mutant "a header step that continues on an error fails" "$HEADER_MSG" \
    '{ print } /name: Move the checkout token/ { print "        continue-on-error: true" }'
CHECKOUT_MSG="the checkout step is not the expected step"
for input in 'persist-credentials: false' 'submodules: true' 'token: x' 'path: sub'; do
    mutant "a checkout with $input fails" "$CHECKOUT_MSG" \
        '{ print } /^          fetch-depth: 1$/ { print "          '"$input"'" }'
done
mutant "a checkout with another depth fails" "$CHECKOUT_MSG" \
    '{ sub(/fetch-depth: 1$/, "fetch-depth: 0") } { print }'
mutant "a second checkout fails" "needs 1 checkout step" \
    '{ print } END { print "      - uses: actions/checkout@0" }'
mutant "a second checkout in other letter case fails" "needs 1 checkout step" \
    '{ print } END { print "      - uses: Actions/Checkout@0" }'
mutant "a step with no --allowedTools fails" "needs 1 claude-code-action step" \
    '{ sub(/--allowedTools$/, "--disallowedTools") } { print }'
for tool in Read Grep Glob 'Read(./**)'; do
    mutant "a $tool entry fails" "a Read, Grep or Glob entry" \
        '{ sub(/Bash\(gh pr diff:\*\)/, "&,'"${tool//\*/\\*}"'") } { print }'
done
mutant "--settings in claude_args fails" "claude_args has an unknown line" \
    '{ sub(/--permission-mode default$/, "& --settings x.json") } { print }'
mutant "--dangerously-skip-permissions fails" "claude_args has an unknown line" \
    '{ sub(/--permission-mode default$/, "& --dangerously-skip-permissions") } { print }'
for rule in 'Bash(gh pr view:*)' 'Bash(gh issue view:*)' 'Bash(gh pr comment:*)' \
    'Bash(gh issue comment:*)' 'Bash(cat:*)' 'Bash'; do
    mutant "a $rule entry fails" "--allowedTools is not the expected list" \
        '{ sub(/Bash\(gh pr diff:\*\)/, "&,'"$rule"'") } { print }'
done
for mode in acceptEdits bypassPermissions auto; do
    mutant "--permission-mode $mode fails" "--permission-mode or --model" \
        '{ sub(/--permission-mode default$/, "--permission-mode '"$mode"'") } { print }'
done
for flag in '--allowed-tools=Bash' '--mcp-config x.json'; do
    mutant "a $flag line fails" "claude_args has an unknown line" \
        '/--permission-mode default$/ { print "            '"$flag"'" } { print }'
done
mutant "another input of the action fails" "an unknown input: github_token" \
    '{ print } /^          additional_permissions:/ { getline; print; print "          github_token: x" }'
mutant "no allowed_bots fails" "allowed_bots is not the expected value: (none)" \
    '!/^          allowed_bots:/'
# shellcheck disable=SC2016 # awk code, not shell: $0 is the awk line
for bots in '"*"' '"github-actions[bot],renovate[bot]"' '""'; do
    mutant "allowed_bots $bots fails" "allowed_bots is not the expected value" \
        '/^          allowed_bots:/ { $0 = "          allowed_bots: '"${bots//\"/\\\"}"'" } { print }'
done
mutant "no include_comments_by_actor fails" "include_comments_by_actor is not the expected value: (none)" \
    '!/^          include_comments_by_actor:/'
mutant "a default for extra_allowed_tools fails" "does not have an empty default" \
    '/^      extra_allowed_tools:/ { hit = 1 } hit && /default:/ { sub(/""/, "\"Bash\""); hit = 0 } { print }'
mutant "no settings: input fails" "settings is not the expected value: (none)" \
    '/^          settings:/ { skip = 1; next } skip && /^            / { next } { skip = 0; print }'
mutant "a block that is off fails" "settings is not the expected value" \
    '{ sub(/Directories": true/, "Directories\": false") } { print }'
mutant "no .git deny fails" "settings is not the expected value" \
    '{ sub(/"Read\(\.\/\.git\/\*\*\)", /, "") } { print }'
mutant "no view deny fails" "settings is not the expected value" \
    '{ sub(/, "Bash\(gh issue view:\*\)"\]/, "]") } { print }'
mutant "a workflow env: fails" "the workflow or the job has an env:" \
    '/^jobs:/ { print "env:"; print "  X: y" } { print }'
mutant "a job env: fails" "the workflow or the job has an env:" \
    '/^    timeout-minutes:/ { print "    env:"; print "      X: y" } { print }'
mutant "an env: above uses: of the action fails" "the action step has an env:" \
    '/^        id: claude$/ { print "        env:"; print "          X: y" } { print }'
mutant "an env: below with: of the action fails" "the action step has an env:" \
    '{ print } END { print "        env:"; print "          X: y" }'
mutant "an allow rule in settings fails" "settings is not the expected value" \
    '{ sub(/"deny":/, "\"allow\": [\"Read\"], &") } { print }'
mutant "a third --add-dir fails" "not exactly the 2 folders" \
    '{ print } /--add-dir \/tmp\/github-images$/ { print "            --add-dir /" }'
mutant "a missing --add-dir fails" "not exactly the 2 folders" \
    '!/--add-dir \/tmp\/github-images$/'
mutant "a second value of --add-dir fails" "claude_args has an unknown line" \
    '{ print } /--add-dir \/tmp\/github-images$/ { print "            /" }'
mutant "no folder step fails" "no step before the action makes both folders" \
    '!/run: mkdir -p/'
mutant "a folder step with one folder fails" "no step before the action makes both folders" \
    '/run: mkdir -p/ { sub(/ \/tmp\/github-images$/, "") } { print }'
mutant "a folder step with another if: fails" "a different if:" \
    '/name: Make the folders/ { print; getline; sub(/false/, "true") } { print }'

# Run the script of the header step on a scratch repo. The checkout puts the
# header in a file that .git/config includes with includeIf.
step="$TMPROOT/header.sh"
header_step "$CLAUDE" | sed -n '/^          /s/^          //p' > "$step"
KEY='http.https://github.com/.extraheader'
# scratch <name>: makes a repo with one dummy header in an included file. The
# second includeIf names a container path that is not on the runner. The
# checkout adds such an entry also in a job with no container.
scratch() {
    local dir="$TMPROOT/$1"
    git init -q "$dir"
    dir="$(cd "$dir" && pwd -P)"
    git config --file "$dir.creds" "$KEY" "AUTHORIZATION: basic DUMMY"
    git -C "$dir" config --local "includeIf.gitdir:$dir/.git.path" "$dir.creds"
    git -C "$dir" config --local "includeIf.gitdir:/github/workspace/.git.path" "/github/runner_temp/none.config"
}
# run_step <name>: runs the script in the repo, with no user git config.
run_step() {
    (cd "$TMPROOT/$1" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash "$step") 2>&1
}
scratch moved
got="$(git -C "$TMPROOT/moved" config --get "$KEY")"
if [ "$got" != "AUTHORIZATION: basic DUMMY" ] || [ -n "$(git -C "$TMPROOT/moved" config --local --no-includes --get "$KEY")" ]; then
    fail "the header step moves the header to .git/config" "the scratch repo is wrong: $got"
elif ! out="$(run_step moved)"; then
    fail "the header step moves the header to .git/config" "the step failed: $out"
elif [ "$(git config --file "$TMPROOT/moved/.git/config" --no-includes --get "$KEY")" != "AUTHORIZATION: basic DUMMY" ]; then
    fail "the header step moves the header to .git/config" "the header is not in .git/config"
elif grep -q DUMMY "$TMPROOT/moved.creds"; then
    fail "the header step moves the header to .git/config" "the header is still in the included file"
elif [ -n "$out" ]; then
    fail "the header step moves the header to .git/config" "the step printed: $out"
else
    pass "the header step moves the header to .git/config"
fi

# A second copy in a file that the step does not clean must stop the job.
scratch left
git config --file "$TMPROOT/left.more" "$KEY" "AUTHORIZATION: basic DUMMY"
git -C "$TMPROOT/left" config --local include.path "$TMPROOT/left.more"
if out="$(run_step left)"; then
    fail "the header step fails when a copy stays in another file" "exit 0: $out"
elif [[ $out != *"still in a file other than"* || $out == *DUMMY* ]]; then
    fail "the header step fails when a copy stays in another file" "got: $out"
else
    pass "the header step fails when a copy stays in another file"
fi

# No header at all: the step fails, so a checkout change shows in the run.
git init -q "$TMPROOT/none"
if out="$(run_step none)"; then
    fail "the header step fails with no header" "exit 0: $out"
elif [[ $out != *"No checkout token"* ]]; then
    fail "the header step fails with no header" "got: $out"
else
    pass "the header step fails with no header"
fi

# A header that is already in .git/config, with no includeIf, is in place.
git init -q "$TMPROOT/local"
git -C "$TMPROOT/local" config --local "$KEY" "AUTHORIZATION: basic DUMMY"
if out="$(run_step local)" && [ -z "$out" ]; then
    pass "the header step passes with the header only in .git/config"
else
    fail "the header step passes with the header only in .git/config" "got: $out"
fi

# A comment that names the tools is not an entry.
awk '/^          claude_args:/ { print "          # Read,Grep,Glob are not listed." } { print }' \
    "$CLAUDE" > "$TMPROOT/comment.yml"
if ! cmp -s "$CLAUDE" "$TMPROOT/comment.yml" && [ -z "$(check_file "$TMPROOT/comment.yml" 2>&1)" ]; then
    pass "a comment that names the tools passes"
else
    fail "a comment that names the tools passes" "$(check_file "$TMPROOT/comment.yml" 2>&1)"
fi

harness_report
