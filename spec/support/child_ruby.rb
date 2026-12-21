# frozen_string_literal: true

require 'open3'
require 'rbconfig'

# Runs a Ruby snippet in a fresh interpreter, the same one running the suite.
#
# The snippet goes to the child on standard input, not on the command line.
# Backticks with Shellwords.escape build a POSIX shell command, which cmd.exe
# on Windows does not read the same way: the child ran nothing and the specs
# saw an empty string. Standard input needs no quoting on any platform.
module ChildRuby
  # Raised when the child does not exit with status 0.
  class Failed < StandardError; end

  # A child that printed what the spec expects and then failed has not done
  # what the spec says it did, so its output is not returned: the status is
  # checked first, and the error carries what the child wrote to both streams.
  #
  # @param script [String] Ruby source for the child to run
  # @return [String] what the child printed to standard output
  # @raise [Failed] when the child exits with any status but 0, or is killed
  def self.capture(script)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-', stdin_data: script)
    return stdout if status.success?

    ending = status.exitstatus ? "exit status #{status.exitstatus}" : "no exit status (#{status.inspect})"
    raise Failed, "child Ruby ended with #{ending}\nstderr:\n#{stderr}\nstdout:\n#{stdout}"
  end
end
