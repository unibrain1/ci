#!/bin/bash
#
# Tests who pays for a Claude run. The reusable Claude workflows hold no
# token: the calling repo gives its own, by name. So:
#   - claude.yml and claude-review.yml declare CLAUDE_CODE_OAUTH_TOKEN as a
#     required secret, and they read no other secret than it and GITHUB_TOKEN.
#   - Each caller of them in this repo passes that one secret by name.
#   - No workflow has `secrets: inherit` or a pull_request_target trigger.
#     Each one can give a secret to code that a stranger wrote.
#   - Each claude_code_oauth_token value in a reusable workflow is that
#     secret. A literal token or another source would pay with another account.
#   - No workflow holds a literal Claude token.
#   - No workflow sets allowed_non_write_users, which lets a user with no
#     write access start a Claude run.
#
# WORKFLOW_DIR points the test at a copy of .github/workflows.
#
# Usage: bash tests/workflows/test-claude-token.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

# The single quotes hold literal ${{ }} on purpose.
# shellcheck disable=SC2016

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW_DIR="${WORKFLOW_DIR:-$REAL_REPO/.github/workflows}"

TMPROOT="$(mktemp -d)" || exit 1

# check <rule> <workflow folder>: prints one reason for each broken rule.
check() {
    ruby -ryaml -e '
        rule, dir = ARGV
        token = "CLAUDE_CODE_OAUTH_TOKEN"
        reusable = ["claude.yml", "claude-review.yml"]
        docs = Dir.glob(File.join(dir, "*.{yml,yaml}")).sort.to_h { |f| [File.basename(f), [File.read(f), YAML.safe_load(File.read(f), aliases: true)]] }
        # YAML 1.1 reads the key "on" as the boolean true.
        on = ->(d) { d.key?("on") ? d["on"] : d[true] }
        bad = []
        # Each value of the key, at any depth.
        values = lambda do |node, key|
          case node
          when Hash then node.flat_map { |k, v| (k == key ? [v] : []) + values.(v, key) }
          when Array then node.flat_map { |v| values.(v, key) }
          else []
          end
        end
        case rule
        when "value"
          n = 0
          docs.each do |name, (_, d)|
            triggers = on.(d)
            next unless triggers.is_a?(Hash) && triggers.key?("workflow_call")
            values.(d, "claude_code_oauth_token").each do |v|
              n += 1
              bad << "#{name} sets claude_code_oauth_token to another value" unless v == "${{ secrets.#{token} }}"
            end
          end
          bad << "no claude_code_oauth_token in a reusable workflow" if n.zero?
        when "literal"
          bad << "no workflow files" if docs.empty?
          docs.each do |name, (text, _)|
            bad << "#{name} holds a literal Claude token" if text =~ /sk-ant-[A-Za-z0-9_-]{20,}/
          end
        when "nonwrite"
          bad << "no workflow files" if docs.empty?
          docs.each do |name, (_, d)|
            bad << "#{name} sets allowed_non_write_users" unless values.(d, "allowed_non_write_users").empty?
          end
        when "declare"
          reusable.each do |name|
            text, d = docs.fetch(name)
            secrets = ((on.(d) || {})["workflow_call"] || {})["secrets"] || {}
            bad << "#{name} declares #{secrets.keys}" unless secrets.keys == [token]
            bad << "#{name}: #{token} is not required" unless (secrets[token] || {})["required"] == true
            # Comments are dropped, so only a real read counts.
            code = text.lines.reject { |l| l =~ /^\s*#/ }.join
            reads = code.scan(/\$\{\{[^}]*?\}\}/m).join.scan(/\bsecrets\b(?:\.(\w+))?/).flatten
            other = reads.uniq - [token, "GITHUB_TOKEN"]
            bad << "#{name} reads another secret: #{other.map { |s| s || "(whole context)" }}" unless other.empty?
          end
        when "callers"
          n = 0
          docs.each do |name, (_, d)|
            (d["jobs"] || {}).each do |id, job|
              next unless reusable.any? { |r| job["uses"].to_s.end_with?("/.github/workflows/#{r}") || job["uses"].to_s.include?("/.github/workflows/#{r}@") }
              n += 1
              want = { token => "${{ secrets.#{token} }}" }
              bad << "#{name} job #{id} passes #{job["secrets"].inspect}" unless job["secrets"] == want
            end
          end
          bad << "no caller of a Claude workflow" if n.zero?
        when "reach"
          bad << "no workflow files" if docs.empty?
          docs.each do |name, (_, d)|
            triggers = on.(d)
            names = triggers.is_a?(Hash) ? triggers.keys : Array(triggers)
            bad << "#{name} has pull_request_target" if names.include?("pull_request_target")
            (d["jobs"] || {}).each do |id, job|
              bad << "#{name} job #{id} has secrets: inherit" if job["secrets"] == "inherit"
            end
          end
        end
        puts bad
        exit(bad.empty? ? 0 : 1)
    ' "$1" "$2" 2>&1
}

# expect_ok <label> <rule>
expect_ok() {
    local out
    if out="$(check "$2" "$WORKFLOW_DIR")"; then pass "$1"; else fail "$1" "$out"; fi
}

expect_ok "each Claude workflow requires the token and reads no other token secret" declare
expect_ok "each caller passes the token by name" callers
expect_ok "no workflow has secrets: inherit or pull_request_target" reach
expect_ok "each reusable workflow takes the Claude token from the secret" value
expect_ok "no workflow holds a literal Claude token" literal
expect_ok "no workflow sets allowed_non_write_users" nonwrite

# control <label> <rule> <file> <sed expression> <wanted reason>
control() {
    local dir="$TMPROOT/copy" out
    rm -rf "$dir"
    cp -R "$WORKFLOW_DIR" "$dir"
    sed "$4" "$WORKFLOW_DIR/$3" > "$dir/$3"
    if cmp -s "$WORKFLOW_DIR/$3" "$dir/$3"; then
        fail "control $1: the edit changed nothing"
    elif out="$(check "$2" "$dir")"; then
        fail "control $1: the check passed on the broken copy"
    elif [[ "$out" != *"$5"* ]]; then
        fail "control $1: the check failed for another reason" "wanted: $5" "got: $out"
    else
        pass "control $1: the check fails"
    fi
}

control "token is optional" declare claude.yml '/^      CLAUDE_CODE_OAUTH_TOKEN:$/,/required:/s/required: true/required: false/' \
    "is not required"
control "another secret is read" declare claude-review.yml \
    's/claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}/claude_code_oauth_token: ${{ secrets.OTHER_TOKEN }}/' \
    "reads another secret"
control "caller passes no token" callers claude-code-review.yml '/^      CLAUDE_CODE_OAUTH_TOKEN:/d' "passes"
control "caller inherits secrets" reach claude-code-review.yml \
    '/^      CLAUDE_CODE_OAUTH_TOKEN:/d;s/^    secrets:$/    secrets: inherit/' "has secrets: inherit"
control "pull_request_target trigger" reach claude-code-review.yml \
    's/^  pull_request:$/  pull_request_target:/' "has pull_request_target"
control "token value is another source" value claude.yml \
    's/claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}/claude_code_oauth_token: ${{ vars.CLAUDE_TOKEN }}/' \
    "to another value"
# The fake token is built from parts, so that no secret scan flags this file.
FAKE_TOKEN="sk-$(printf 'ant')-oat01-$(printf 'x%.0s' {1..40})"
control "literal token" literal claude.yml \
    "s/claude_code_oauth_token: .*/claude_code_oauth_token: $FAKE_TOKEN/" "holds a literal Claude token"
control "non-write users allowed" nonwrite claude.yml \
    's/^\( *\)claude_code_oauth_token: .*/&\
\1allowed_non_write_users: "*"/' "sets allowed_non_write_users"

harness_report
