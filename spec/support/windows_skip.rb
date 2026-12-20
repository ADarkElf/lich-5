# frozen_string_literal: true

# One way to skip an example on Windows, so every such skip is counted.
#
# The Windows full-suite job (.github/workflows/windows_full_suite.yaml) counts
# the skips whose reason starts with MARK and fails when there are more than
# WINDOWS_SKIP_LIMIT allows. Adding a skip therefore means raising that number
# in the same change, where a reviewer sees it. Use this only for an example
# that cannot mean anything on Windows (it needs the POSIX execute bit, or
# symlinks without a privilege); fix the spec or the product otherwise.
module WindowsSkip
  MARK = '[windows]'

  # @param reason [String] what the example needs that Windows does not have
  # @return [void]
  def windows_skip(reason)
    skip "#{MARK} #{reason}" if Gem.win_platform?
  end
end

RSpec.configure { |config| config.include WindowsSkip }
