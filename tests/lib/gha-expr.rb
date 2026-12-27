# frozen_string_literal: true

# Evaluates the text of a GitHub Actions expression against a JSON context,
# so a test can check what an if: or env: line does, not only how it reads.
# It knows only the parts that the workflows here use: && || ! == != ( ),
# startsWith, contains, format, context lookups, strings, numbers, true,
# false, and null. An unknown token or function stops it, so a new construct
# cannot pass a test by accident.
#
# Usage: ruby gha-expr.rb <context.json> <expression>
# Prints the value as Actions writes it to env: true, false, a string, or an
# empty line for null. The expression can be bare or in ${{ }}.

require "json"

def die(message)
  warn "gha-expr: #{message}"
  exit 2
end

TOKEN = /\s*(?:(&&|\|\||==|!=|!|\(|\)|,)|'((?:[^']|'')*)'|(\d+)|([A-Za-z_][A-Za-z0-9_.-]*))/

def tokenize(text)
  tokens = []
  pos = 0
  while text[pos..].match?(/\S/)
    m = TOKEN.match(text, pos)
    die("unknown token at: #{text[pos..]}") unless m && m.begin(0) == pos
    tokens << if m[1] then [:op, m[1]]
              elsif m[2] then [:lit, m[2].gsub("''", "'")]
              elsif m[3] then [:lit, m[3].to_i]
              else [:name, m[4]]
              end
    pos = m.end(0)
  end
  tokens
end

# Actions compares strings with no regard to case. A missing value equals an
# empty string.
def norm(value)
  value.nil? ? "" : value.to_s.downcase
end

def truthy(value)
  ![nil, false, "", 0].include?(value)
end

class Parser
  def initialize(tokens, context)
    @tokens = tokens
    @context = context
  end

  def parse
    value = either
    die("text after the expression: #{@tokens.first.last}") unless @tokens.empty?
    value
  end

  private

  def take(op)
    return false unless @tokens.first == [:op, op]

    @tokens.shift
    true
  end

  def expect(op)
    take(op) || die("expected #{op}")
  end

  # && and || give one of their operands, as in Actions.
  def either
    value = both
    while take("||")
      right = both
      value = truthy(value) ? value : right
    end
    value
  end

  def both
    value = compare
    while take("&&")
      right = compare
      value = truthy(value) ? right : value
    end
    value
  end

  def compare
    value = unary
    loop do
      if take("==") then value = norm(value) == norm(unary)
      elsif take("!=") then value = norm(value) != norm(unary)
      else return value
      end
    end
  end

  def unary
    return !truthy(unary) if take("!")

    primary
  end

  def primary
    if take("(")
      value = either
      expect(")")
      return value
    end
    kind, text = @tokens.shift
    return text if kind == :lit
    die("expected a value, got #{text.inspect}") unless kind == :name
    return call(text) if take("(")
    return { "true" => true, "false" => false }[text] if %w[true false null].include?(text)

    text.split(".").reduce(@context) { |node, key| node.is_a?(Hash) ? node[key] : nil }
  end

  def call(name)
    args = [either]
    args << either while take(",")
    expect(")")
    case name
    when "startsWith" then norm(args[0]).start_with?(norm(args[1]))
    when "contains" then norm(args[0]).include?(norm(args[1]))
    when "format" then args[0].gsub(/\{(\d+)\}/) { args[Regexp.last_match(1).to_i + 1].to_s }
    else die("unknown function: #{name}")
    end
  end
end

die("usage: gha-expr.rb <context.json> <expression>") unless ARGV.length == 2
expression = ARGV[1].strip.sub(/\A\$\{\{(.*)\}\}\z/m, '\1')
die("empty expression") unless expression.match?(/\S/)
puts Parser.new(tokenize(expression), JSON.parse(File.read(ARGV[0]))).parse.to_s
