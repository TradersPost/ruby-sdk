# frozen_string_literal: true

# Runs every test file in a process of its own, side by side; the two that use the mock of the API one after another.
# contract_test needs CONTRACT_BASE_URL. With --strict the load test runs too, and neither it nor the stream test may print
# a warning from outside the installed gems. The output of a file that fails is printed last: `bin/dev sdk:build` shows the end of it.
require 'open3'
require 'rbconfig'

strict = ARGV.include?('--strict')
in_turn = ENV.fetch('CONTRACT_BASE_URL', '').empty? ? [] : %w[contract_test]
in_turn << 'oauth_contract_test'
alone = %w[oauth_test stream_test]
alone << 'load_test' if strict
quiet = strict ? %w[stream_test load_test] : []

run = lambda do |name|
  out, err, status = Open3.capture3(RbConfig.ruby, '-w', '-I', 'lib', '-I', 'contract_tests', "contract_tests/#{name}.rb",
                                    chdir: File.dirname(__dir__))
  passed = status.success? && out.match?(/^[1-9][0-9]* runs,/)
  passed &&= err.each_line.none? { |line| line.include?('warning:') && !line.include?('/gems/') } if quiet.include?(name)
  output = "== contract_tests/#{name}.rb: #{passed ? 'passed' : 'FAILED'}\n#{out}#{err}\n"
  $stdout.write(output) if passed
  $stdout.flush
  passed ? nil : output
end

serial = Thread.new { in_turn.map(&run) }
failures = (alone.map { |name| Thread.new { run.call(name) } }.map(&:value) + serial.value).compact
puts failures
exit(failures.empty?)
