# frozen_string_literal: true

# Compares a full-suite Windows run (windows_full_suite.rb) with the committed
# list of known failures and reports what changed.
#
#   ruby .github/scripts/windows_full_suite_report.rb
#
# The list (spec/support/windows_known_failures.txt) holds one failing example per
# line, as "spec file :: full description". Line numbers move; descriptions
# do not. A change that fixes examples deletes their lines, and this report
# says whether the run agrees.
#
# Before it compares anything, the report checks that the run is a complete
# measurement: every spec file in the checkout ran, every process ended the way
# its results say, the counts agree with each other, and no two examples share
# one "spec file :: full description". A run that fails one of those checks is
# reported as incomplete. Its numbers are printed, and they prove nothing.
#
# Environment:
#   FULL_SUITE_OUT        results directory (default tmp/windows-full)
#   WINDOWS_KNOWN_LIST    the list (default spec/support/windows_known_failures.txt)
#   WINDOWS_SUITE_MODE    report   never fails (measurement)
#                         ratchet  fails on an incomplete or partial run, a
#                                  failure that is not on the list, or too many
#                                  skips
#                         required fails on an incomplete or partial run, any
#                                  failure, or too many skips
#   WINDOWS_SKIP_LIMIT    highest allowed count of Windows skips (default 0)

require 'json'

# Reads the results and the list, and builds the report.
class WindowsFullSuiteReport
  SEPARATOR = ' :: '
  # windows_skip (spec/support/windows_skip.rb) starts every reason with this.
  SKIP_MARK = '[windows]'
  MODES = %w[report ratchet required].freeze
  STATUSES = %w[passed failed pending].freeze
  LISTED = 25
  SPEC_GLOB = 'spec/**/*_spec.rb'
  # A list entry: a spec file, the separator, and a description.
  ENTRY = /\A\S+_spec\.rb#{Regexp.escape(SEPARATOR)}\S/
  TOTAL_FIELDS = %w[units spec_files examples failures pending].freeze

  attr_reader :rows, :units, :known, :run

  # @param rows [Array<Hash>] one per example: 'f' file, 'd' description, 's' status, 'p' pending
  #   message, 'id' RSpec ID, 'l' line, 'u' the unit that ran it, 'r' its rerun alone
  # @param units [Array<Hash>] one per RSpec process, from summary.json
  # @param known [Array<String>] list entries, repeats included
  # @param mode [String] one of MODES
  # @param skip_limit [Integer] highest allowed count of Windows skips
  # @param run [Hash] summary.json's 'run' section: seed, grouping, partial and so on
  # @param totals [Hash, nil] summary.json's 'totals' section
  # @param expected_files [Array<String>, nil] spec files a full run must cover; nil skips the check
  # @param problems [Array<String>] what went wrong reading the results or the list
  def initialize(rows:, units:, known:, mode: 'report', skip_limit: 0, run: {}, totals: nil,
                 expected_files: nil, problems: [])
    raise ArgumentError, "unknown mode #{mode.inspect}" unless MODES.include?(mode)

    @malformed = []
    @rows = well_formed(rows, 'example row') { |row| row_shape?(row) }
    @units = well_formed(units, 'unit record') { |unit| unit_shape?(unit) }
    @list = known
    @known = known.uniq
    @mode = mode
    @skip_limit = skip_limit
    @run = run.is_a?(Hash) ? run : {}
    @totals = totals
    @expected_files = expected_files
    @problems = problems
  end

  # @param text [String] the list file's content
  # @return [Array<String>] its entries, without comments and blank lines
  def self.parse_list(text)
    text.lines.map(&:strip).reject { |line| line.empty? || line.start_with?('#') }
  end

  # @param row [Hash] an example row
  # @return [String] the example's list entry
  def self.key(row)
    "#{row['f']}#{SEPARATOR}#{row['d']}"
  end

  # @return [Hash{String => Array<Hash>}] every example row, by list entry
  def by_key
    @by_key ||= rows.group_by { |row| self.class.key(row) }
  end

  # @return [Array<Hash>] every failed example, one per row (two examples that share a key count twice)
  def failed_rows
    @failed_rows ||= rows.select { |row| row['s'] == 'failed' }
  end

  # @return [Array<String>] the list entries of the failed examples, each once
  def failed
    @failed ||= failed_rows.map { |row| self.class.key(row) }.uniq.sort
  end

  # @return [Array<String>] failures that are not on the list
  def new_failures
    failed - known
  end

  # @return [Array<String>] list entries whose every example passed. Pending and
  #   skipped examples are never here: neither shows a repair.
  def fixed
    known.select { |entry| statuses(entry) == ['passed'] }
  end

  # @return [Array<String>] list entries whose example failed again
  def still_failing
    known & failed
  end

  # @return [Array<String>] list entries whose example is now skipped through windows_skip
  def known_skipped
    known.select do |entry|
      !failed.include?(entry) && by_key.fetch(entry, []).any? { |row| windows_skip?(row) }
    end
  end

  # @return [Array<String>] list entries whose example is pending for another reason
  def known_pending
    known.select { |entry| statuses(entry).include?('pending') } - failed - known_skipped
  end

  # @return [Array<String>] list entries no example in the run matches. In a
  #   partial run only the files that ran are judged.
  def stale
    absent = known.reject { |entry| by_key.key?(entry) }
    return absent unless partial?

    absent.select { |entry| files_run.include?(entry.split(SEPARATOR, 2).first) }
  end

  # @return [Array<String>] list entries a partial run did not measure
  def not_measured
    return [] unless partial?

    known.reject { |entry| by_key.key?(entry) } - stale
  end

  # @return [Array<Hash>] examples skipped on Windows through windows_skip
  def windows_skips
    rows.select { |row| windows_skip?(row) }
  end

  # @return [Array<String>] list entries written more than once
  def repeated_entries
    @list.tally.select { |_entry, count| count > 1 }.keys
  end

  # Two examples with one key cannot be told apart by the list, whatever their
  # status: one entry would cover both, and one failure would hide the other.
  # @return [Array<String>] one line per shared key, naming each example
  def collisions
    by_key.select { |_key, group| group.size > 1 }.sort.map do |key, group|
      places = group.map { |row| "#{row['id'] || "#{row['f']}:#{row['l']}"} #{row['s']}" }
      "#{key} (#{places.join('; ')})"
    end
  end

  # @return [Array<String>] spec files the run covered
  def files_run
    @files_run ||= units.flat_map { |unit| unit['files'] }
  end

  # @return [Array<String>] the units that timed out, wrote no results or failed to load
  def unfinished_units
    units.select { |unit| unit['timed_out'] || !unit['json'] || unit['load_errors'].to_i.positive? }
         .map { |unit| unit_name(unit) }
  end

  # @return [Boolean] whether this run covered part of the suite on purpose
  def partial?
    run['partial'] ? true : false
  end

  # @return [Array<String>] every reason the run is not a complete measurement
  def incomplete_reasons
    @incomplete_reasons ||= @problems + @malformed + list_reasons + coverage_reasons + row_reasons +
                            units.flat_map { |unit| unit_reasons(unit) } + total_reasons + collision_reasons
  end

  # @return [Boolean] whether the run measured what it claims to
  def complete?
    incomplete_reasons.empty?
  end

  # @return [Boolean] whether the run passes in this mode. A partial or
  #   incomplete run passes only in report mode, which never fails.
  def ok?
    return true if @mode == 'report'
    return false if partial? || !complete? || windows_skips.size > @skip_limit

    @mode == 'ratchet' ? new_failures.empty? : failed_rows.empty?
  end

  # @return [String] one sentence on how far the numbers can be trusted
  def measurement
    if !complete? then 'INCOMPLETE: the numbers below are not evidence of anything'
    elsif partial? then "partial (#{run['partial_reason'] || 'a chosen part of the suite'}): not a full-suite verdict"
    else 'complete'
    end
  end

  # @return [String] the report as Markdown
  def to_markdown
    lines = ["## Full Ruby suite on Windows (#{@mode})", '', "- measurement: **#{measurement}**"]
    lines << "- run: #{run_line}" unless run.empty?
    lines << "- examples: #{rows.size}, passed: #{count('passed')}, failed: #{failed_rows.size}, " \
             "pending: #{count('pending')}"
    lines << "- failed examples: #{failed_rows.size}, as list entries: #{failed.size}"
    lines << "- known failures on the list: #{known.size}"
    lines << "- **failures not on the list: #{new_failures.size}**"
    lines << "- list entries that failed again: #{still_failing.size}"
    lines << "- list entries that passed: #{fixed.size}"
    lines << "- list entries now skipped on Windows (not fixed): #{known_skipped.size}"
    lines << "- list entries pending for another reason (not fixed): #{known_pending.size}"
    lines << "- list entries matching no example: #{stale.size}"
    lines << "- list entries this partial run did not measure: #{not_measured.size}" if partial?
    lines << "- units that did not finish or load: #{unfinished_units.size}"
    lines << "- Windows skips: #{windows_skips.size} (limit #{@skip_limit})"
    sections(lines)
    lines << '' << result_line
    lines.join("\n")
  end

  # @return [Array<String>] one line per failed example: RSpec ID, seed, list entry, and how its rerun went
  def failure_lines
    seeds = units.to_h { |unit| [unit['unit'], unit['seed']] }
    failed_rows.map do |row|
      seed = seeds[row['u']] || run['seed']
      line = "#{row['id'] || "#{row['f']}:#{row['l']}"} --seed #{seed || 'unknown'} # #{self.class.key(row)}"
      row['r'] ? "#{line} # alone: #{row['r']['s']}" : line
    end
  end

  # Reads a results directory and the list from disk. Nothing here raises for
  # a missing or unreadable file: each one becomes a reason the run is incomplete.
  # @param out_dir [String] results directory
  # @param list_path [String] path of the list
  # @param mode [String]
  # @param skip_limit [Integer]
  # @param root [String] the checkout, searched for the spec files a full run must cover
  # @return [WindowsFullSuiteReport]
  def self.load(out_dir:, list_path:, mode:, skip_limit:, root: '.')
    problems = []
    rows = read(File.join(out_dir, 'examples.jsonl'), problems) do |text|
      text.lines.reject { |line| line.strip.empty? }.map { |line| JSON.parse(line) }
    end
    summary = read(File.join(out_dir, 'summary.json'), problems) { |text| JSON.parse(text) }
    summary = {} unless summary.is_a?(Hash)
    problems << 'summary.json has no "units" list' unless summary['units'].is_a?(Array)
    problems << 'summary.json has no "totals" object' unless summary['totals'].is_a?(Hash)
    known = read(list_path, problems, 'the known-failures list') { |text| parse_list(text) }
    expected = Dir.glob(SPEC_GLOB, base: root).reject { |path| path.include?('node_modules') }.sort
    new(rows: rows || [], units: summary['units'].is_a?(Array) ? summary['units'] : [], known: known || [],
        mode: mode, skip_limit: skip_limit, run: summary['run'] || {}, totals: summary['totals'],
        expected_files: expected, problems: problems)
  end

  # @param path [String] file to read
  # @param problems [Array<String>] receives a line when the file is missing or unreadable
  # @param name [String] what to call the file
  # @return [Object, nil] what the block made of the file's text
  def self.read(path, problems, name = File.basename(path))
    unless File.file?(path)
      problems << "#{name} is missing (#{path})"
      return nil
    end
    yield File.read(path, encoding: 'UTF-8')
  rescue JSON::ParserError, ArgumentError, SystemCallError => e
    problems << "#{name} could not be read: #{e.class}: #{e.message.to_s[0, 120]}"
    nil
  end

  private

  def well_formed(items, name)
    unless items.is_a?(Array)
      @malformed << "the #{name}s are not a list"
      return []
    end
    good, bad = items.partition { |item| yield item }
    @malformed << "#{bad.size} malformed #{name}#{'s' unless bad.size == 1}" unless bad.empty?
    good
  end

  def row_shape?(row)
    row.is_a?(Hash) && row['f'].is_a?(String) && row['d'].is_a?(String) && STATUSES.include?(row['s'])
  end

  def unit_shape?(unit)
    unit.is_a?(Hash) && unit['files'].is_a?(Array) && unit['files'].all?(String) &&
      %w[examples failures pending load_errors].all? { |field| unit[field].is_a?(Integer) && unit[field] >= 0 }
  end

  def statuses(entry)
    by_key.fetch(entry, []).map { |row| row['s'] }.uniq
  end

  def windows_skip?(row)
    row['s'] == 'pending' && row['p'].to_s.start_with?(SKIP_MARK)
  end

  def count(status)
    rows.count { |row| row['s'] == status }
  end

  def unit_name(unit)
    files = unit['files']
    label = files.size == 1 ? files.first : "#{files.size} files from #{files.first}"
    unit['unit'] ? "#{unit['unit']} (#{label})" : label
  end

  def unit_rows(unit)
    if unit['unit'] && rows.any? { |row| row.key?('u') }
      rows.select { |row| row['u'] == unit['unit'] }
    else
      rows.select { |row| unit['files'].include?(row['f']) }
    end
  end

  # A line of the list that is not "file :: description" can match no example,
  # so a list of such lines would call every failure new, or none known.
  def list_reasons
    bad = @list.reject { |entry| entry.is_a?(String) && entry.match?(ENTRY) }
    return [] if bad.empty?

    ["#{bad.size} lines of the list are not \"spec file#{SEPARATOR}description\": #{bad.first(3).map(&:inspect).join(', ')}"]
  end

  # A row must come from a file of the unit it names, and its RSpec ID must
  # name that same file. A unit with no rows at all is allowed: a spec file
  # may hold nothing for this platform.
  def row_reasons
    files_of = units.to_h { |unit| [unit['unit'], unit['files']] }
    reasons = []
    foreign = rows.select { |row| row.key?('u') && !Array(files_of[row['u']]).include?(row['f']) }
    unless foreign.empty?
      reasons << "#{foreign.size} example rows are from a file their unit did not run: " \
                 "#{foreign.first(3).map { |row| "#{row['f']} in unit #{row['u']}" }.join(', ')}"
    end
    mismatched = rows.select { |row| row['id'] && row['id'].to_s[/\A(.+?)\[/, 1].to_s.delete_prefix('./') != row['f'] }
    unless mismatched.empty?
      reasons << "#{mismatched.size} example rows have an RSpec ID from another file: " \
                 "#{mismatched.first(3).map { |row| "#{row['id']} filed under #{row['f']}" }.join(', ')}"
    end
    reasons
  end

  # A run that covers nothing, misses a spec file or runs one twice.
  def coverage_reasons
    reasons = []
    reasons << 'no spec file ran' if units.empty?
    reasons << 'no example ran' if !units.empty? && rows.empty?
    twice = files_run.tally.select { |_file, times| times > 1 }.keys
    reasons << "#{twice.size} spec files ran in more than one unit: #{twice.first(3).join(', ')}" unless twice.empty?
    strays = rows.map { |row| row['f'] }.uniq - files_run
    reasons << "examples from #{strays.size} files no unit ran: #{strays.first(3).join(', ')}" unless strays.empty?
    return reasons if partial? || @expected_files.nil?

    missing = @expected_files - files_run
    reasons << "#{missing.size} spec files did not run: #{missing.first(3).join(', ')}" unless missing.empty?
    extra = files_run.uniq - @expected_files
    reasons << "#{extra.size} files ran that are not in the checkout: #{extra.first(3).join(', ')}" unless extra.empty?
    reasons
  end

  # A process whose results and ending disagree. RSpec exits 0 when every
  # example passed and 1 when one failed; anything else is unexplained.
  def unit_reasons(unit)
    name = unit_name(unit)
    return ["#{name}: timed out"] if unit['timed_out']
    return ["#{name}: wrote no results#{" (#{unit['json_error']})" if unit['json_error']}"] unless unit['json']

    reasons = []
    reasons << "#{name}: #{unit['load_errors']} errors outside examples" if unit['load_errors'].positive?
    mine = unit_rows(unit)
    { 'examples' => mine.size, 'failures' => mine.count { |row| row['s'] == 'failed' },
      'pending' => mine.count { |row| row['s'] == 'pending' } }.each do |field, found|
      reasons << "#{name}: RSpec counted #{unit[field]} #{field}, the rows hold #{found}" unless unit[field] == found
    end
    expected_exit = unit['failures'].positive? || unit['load_errors'].positive? ? 1 : 0
    unless unit['exit'] == expected_exit
      reasons << "#{name}: exit status #{unit['exit'].inspect} with #{unit['failures']} failures"
    end
    reasons
  end

  # nil means the caller has no totals to check (a report built in memory);
  # results read from disk always have them, or say why not.
  def total_reasons
    return [] if @totals.nil?
    return ['summary.json "totals" is not an object'] unless @totals.is_a?(Hash)

    found = { 'units' => units.size, 'spec_files' => files_run.size, 'examples' => rows.size,
              'failures' => failed_rows.size, 'pending' => count('pending') }
    TOTAL_FIELDS.filter_map do |field|
      next "summary.json totals have no whole number for #{field}" unless @totals[field].is_a?(Integer)

      "summary.json totals #{@totals[field]} #{field}, the results hold #{found[field]}" unless @totals[field] == found[field]
    end
  end

  def collision_reasons
    reasons = []
    unless collisions.empty?
      reasons << "#{collisions.size} list entries are shared by more than one example, so the comparison is void"
    end
    reasons << "#{repeated_entries.size} list entries are written more than once" unless repeated_entries.empty?
    reasons
  end

  def run_line
    parts = %w[grouping seed workers revision ruby image].filter_map { |field| "#{field} #{run[field]}" if run[field] }
    parts.join(', ')
  end

  def sections(lines)
    section(lines, 'Why the measurement is incomplete', incomplete_reasons, code: false)
    section(lines, 'Examples sharing one list entry', collisions)
    section(lines, 'List entries written more than once', repeated_entries)
    section(lines, 'Failures not on the list', new_failures)
    section(lines, 'List entries that passed (delete them, or look for a flake)', fixed)
    section(lines, 'List entries now skipped on Windows (a skip is not a fix)', known_skipped)
    section(lines, 'List entries pending for another reason (not a fix)', known_pending)
    section(lines, 'List entries matching no example (renamed or removed)', stale)
    section(lines, 'Units that did not finish or load', unfinished_units)
    section(lines, 'Windows skips', windows_skips.map { |row| "#{self.class.key(row)} #{row['p']}" })
    section(lines, 'Every failure, by RSpec ID and seed', failure_lines)
  end

  def result_line
    return "Result: #{ok? ? 'pass' : 'FAIL'}." unless @mode == 'report'

    note = if !complete? then 'This measurement is incomplete.'
           elsif partial? then 'This is a partial run.'
           else 'The measurement is complete.'
           end
    "Result: report only, this job never fails a pull request. #{note}"
  end

  def section(lines, title, items, code: true)
    return if items.empty?

    lines << '' << "### #{title}" << ''
    items.first(LISTED).each { |item| lines << (code ? "- `#{item}`" : "- #{item}") }
    lines << "- and #{items.size - LISTED} more (see the artifact)" if items.size > LISTED
  end
end

if $PROGRAM_NAME == __FILE__
  out_dir = ENV.fetch('FULL_SUITE_OUT', 'tmp/windows-full')
  report = WindowsFullSuiteReport.load(
    out_dir: out_dir,
    list_path: ENV.fetch('WINDOWS_KNOWN_LIST', 'spec/support/windows_known_failures.txt'),
    mode: ENV.fetch('WINDOWS_SUITE_MODE', 'report'),
    skip_limit: Integer(ENV.fetch('WINDOWS_SKIP_LIMIT', '0'))
  )
  text = report.to_markdown
  puts text
  if File.directory?(out_dir)
    File.write(File.join(out_dir, 'failed.txt'), "#{report.failed.join("\n")}\n")
    File.write(File.join(out_dir, 'failed_ids.txt'), "#{report.failure_lines.join("\n")}\n")
    File.write(File.join(out_dir, 'report.md'), "#{text}\n")
  end
  summary = ENV.fetch('GITHUB_STEP_SUMMARY', nil)
  File.write(summary, "#{text}\n", mode: 'a') if summary
  exit(report.ok? ? 0 : 1)
end
