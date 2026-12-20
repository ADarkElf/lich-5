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
  # @param script [String] Ruby source for the child to run
  # @return [String] what the child printed to standard output
  def self.capture(script)
    stdout, _status = Open3.capture2(RbConfig.ruby, '-', stdin_data: script)
    stdout
  end
end
