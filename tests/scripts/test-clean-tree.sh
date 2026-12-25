#!/bin/bash
#
# Tests that no file of this public repo holds text that belongs to a private
# place: a reference to an issue of another tracker, the ID of a vault
# document (a UUID), or a path in a home folder of a Mac. A public push cannot
# be fully undone.
#
# "Registry #N" stays: it names an issue of a public repo.
#
# The fixtures build each bad text at run time, so that this file is clean.
#
# Usage: bash tests/scripts/test-clean-tree.sh
# Exit code: 0 if all scenarios pass, 1 otherwise.

set -u

# shellcheck source=/dev/null
. "$(dirname "$0")/../lib/harness.sh"

REAL_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMPROOT="$(mktemp -d)" || exit 1

# The scan. It reads file names, NUL-separated, on stdin, and prints
# "<file>:<line>: <kind>: <match>" for each hit.
#   - A number sign and digits is an issue reference, unless "Registry" comes
#     before it, also across a comment line break. It is not one after $ or {
#     (shell), inside a URL, before a letter or "-" (an anchor or a hex
#     color), with 6 or 8 digits (a hex color), or as a color value.
cat > "$TMPROOT/scan.rb" <<'RUBY'
ref = /#\d+(?![0-9A-Za-z_-])/
uuid = /\b\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\b/
home = Regexp.new(["", "Users", ""].join("/"))
$stdin.read.split("\0").each do |name|
  next unless File.file?(name)
  text = File.binread(name).force_encoding("UTF-8").scrub
  [["issue reference", ref], ["vault document ID", uuid], ["home path", home]].each do |kind, re|
    text.scan(re) do
      m = Regexp.last_match
      pre = text[[m.begin(0) - 200, 0].max...m.begin(0)]
      if kind == "issue reference"
        next if pre =~ /Registry[ \t]*(?:\n[ \t]*#?[ \t]*)?\z/
        next if pre =~ /[${]\z/ || pre =~ %r{://\S*\z}
        next if [7, 9].include?(m[0].length) || pre =~ /(?:color|fill|stroke|background)\s*[:=]\s*["']?\z/
      end
      puts "#{name}:#{text[0...m.begin(0)].count("\n") + 1}: #{kind}: #{m[0]}"
    end
  end
end
RUBY

# tracked: each file that git can track, NUL-separated.
tracked() { git -C "$REAL_REPO" ls-files -z --cached --others --exclude-standard -- . ':!node_modules'; }

count="$(tracked | tr -cd '\0' | wc -c | tr -d ' ')"
if [ "$count" -ge 10 ]; then
    pass "git lists the files to scan ($count)"
else
    fail "git lists the files to scan" "found: $count"
fi

if hits="$(cd "$REAL_REPO" && tracked | ruby "$TMPROOT/scan.rb" 2>&1)" && [ -z "$hits" ]; then
    pass "no file holds an issue reference, a vault document ID, or a home path"
else
    fail "no file holds an issue reference, a vault document ID, or a home path" "$hits"
fi

# --- Controls: the scan finds each kind, and leaves the look-alikes --------
H='#'
# scan_line <text>: scans one fixture file.
scan_line() {
    printf '%s\n' "$1" > "$TMPROOT/f"
    printf '%s\0' "$TMPROOT/f" | ruby "$TMPROOT/scan.rb"
}

# expect_hit <label> <kind> <text>
expect_hit() {
    case "$(scan_line "$3")" in
        *": $2: "*) pass "control: $1 is found" ;;
        *) fail "control: $1 is found" "text: $3" ;;
    esac
}

expect_hit "an issue reference" "issue reference" "see issue ${H}269."
expect_hit "a vault document ID" "vault document ID" "docId $(printf '%s-%s-%s-%s-%s' 0a1b2c3d 0a1b 0a1b 0a1b 0a1b2c3d4e5f)"
expect_hit "a home path" "home path" "cd $(printf '/%s/' Users)name/repo"

clean="$(printf '%s\n' "Registry ${H}1919, and (Registry" "${H} ${H}1937)." "echo \$${H} \${${H}x}" \
    "https://example.com/page${H}12" "[a](${H}1-setup)" "color: ${H}333" "${H}000000")"
if got="$(scan_line "$clean")" && [ -z "$got" ]; then
    pass "control: a public reference, shell, an anchor, and a color are not hits"
else
    fail "control: a public reference, shell, an anchor, and a color are not hits" "$got"
fi

harness_report
