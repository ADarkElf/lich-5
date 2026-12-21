# frozen_string_literal: true

# Decides whether a change needs the full-suite Windows job, and says so in
# the job summary either way.
#
#   ruby .github/scripts/windows_full_suite_select.rb CHANGED_FILES
#
# CHANGED_FILES is a text file with one changed path per line. Without it, or
# when it is empty, the answer is yes: a change that cannot be listed is tested.
#
# The decision is the one the Linux suite makes. Its ignore set is read from
# the preflight step in .github/workflows/ci.yml, not copied here, so the two
# cannot drift apart. A change the Linux suite skips is skipped here too, with
# these exceptions, which the Linux suite does not depend on and this job does:
#
#   .github/workflows/windows_full_suite.yaml   this job's own definition
#   .gitattributes                              decides the line ends of the
#                                               Windows checkout, which specs
#                                               and the known-failures list read
#
# The runner scripts (.github/scripts/**) and the list (spec/support/**) are
# outside the Linux ignore set already, so they select both suites.
#
# Runs on the runner's own Ruby, before any setup: standard library only.

# Reads the Linux preflight's ignore set and applies it to a list of paths.
module WindowsFullSuiteSelect
  CI_WORKFLOW = '.github/workflows/ci.yml'
  ALWAYS = ['.github/workflows/windows_full_suite.yaml', '.gitattributes'].freeze

  module_function

  # @param workflow [String] the text of ci.yml
  # @return [Array<String>] the patterns of its preflight IGNORES array
  def ignores(workflow)
    body = workflow[/const IGNORES = \[(.*?)\];/m, 1]
    raise 'ci.yml has no IGNORES array in its preflight step' unless body

    patterns = body.scan(/'([^']+)'/).flatten
    raise 'the IGNORES array in ci.yml is empty' if patterns.empty?

    patterns
  end

  # The three forms the preflight step understands, read the same way.
  # @param path [String]
  # @param patterns [Array<String>]
  # @return [Boolean] whether the Linux suite ignores a change to the path
  def ignored?(path, patterns)
    patterns.any? do |pattern|
      if pattern.start_with?('**/*.') then path.end_with?(pattern[4..])
      elsif pattern.end_with?('/**') then path.start_with?(pattern[0...-3])
      else path == pattern
      end
    end
  end

  # @param paths [Array<String>] changed paths; empty when they could not be listed
  # @param patterns [Array<String>] the Linux ignore set
  # @return [Hash] :run, the :reason, and the :paths that decided it
  def decide(paths, patterns)
    return { run: true, reason: 'the changed files could not be listed, so the suite runs', paths: [] } if paths.empty?

    own = paths & ALWAYS
    tested = paths.reject { |path| ignored?(path, patterns) }
    if !tested.empty?
      { run: true, reason: "#{tested.size} of #{paths.size} changed files can affect the specs", paths: tested }
    elsif !own.empty?
      { run: true, reason: 'the change touches what this job itself depends on', paths: own }
    else
      { run: false, reason: "all #{paths.size} changed files are ones the Linux suite also skips", paths: [] }
    end
  end

  # @param decision [Hash] from decide
  # @return [String] the summary as Markdown
  def to_markdown(decision)
    lines = ['## Full Ruby suite on Windows: selection', '']
    lines << (decision[:run] ? '- **The suite runs.**' : '- **No tests were selected. The Windows suite did not run for this change.**')
    lines << "- Why: #{decision[:reason]}."
    decision[:paths].first(10).each { |path| lines << "  - `#{path}`" }
    lines << "  - and #{decision[:paths].size - 10} more" if decision[:paths].size > 10
    lines.join("\n")
  end
end

if $PROGRAM_NAME == __FILE__
  listing = ARGV[0]
  paths = listing && File.file?(listing) ? File.readlines(listing, chomp: true).map(&:strip).reject(&:empty?).uniq : []
  decision = WindowsFullSuiteSelect.decide(paths, WindowsFullSuiteSelect.ignores(File.read(WindowsFullSuiteSelect::CI_WORKFLOW)))
  text = WindowsFullSuiteSelect.to_markdown(decision)
  puts text
  summary = ENV.fetch('GITHUB_STEP_SUMMARY', nil)
  File.write(summary, "#{text}\n", mode: 'a') if summary
  output = ENV.fetch('GITHUB_OUTPUT', nil)
  File.write(output, "run=#{decision[:run]}\n", mode: 'a') if output
end
