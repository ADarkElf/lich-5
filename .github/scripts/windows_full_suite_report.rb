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
# Environment:
#   FULL_SUITE_OUT        results directory (default tmp/windows-full)
#   WINDOWS_KNOWN_LIST    the list (default spec/support/windows_known_failures.txt)
#   WINDOWS_SUITE_MODE    report   never fails (measurement)
#                         ratchet  fails on a failure that is not on the list,
#                                  a file that did not finish, or too many skips
#                         required fails on any failure
#   WINDOWS_SKIP_LIMIT    highest allowed count of Windows skips (default 0)

require 'json'

# Reads the results and the list, and builds the report.
class WindowsFullSuiteReport
  SEPARATOR = ' :: '
  # windows_skip (spec/support/windows_skip.rb) starts every reason with this.
  SKIP_MARK = '[windows]'
  MODES = %w[report ratchet required].freeze
  LISTED = 25

  attr_reader :rows, :files, :known

  # @param rows [Array<Hash>] one per example: 'f' file, 'd' description, 's' status, 'p' pending message
  # @param files [Array<Hash>] one per spec file, from summary.json
  # @param known [Array<String>] list entries
  # @param mode [String] one of MODES
  # @param skip_limit [Integer] highest allowed count of Windows skips
  def initialize(rows:, files:, known:, mode: 'report', skip_limit: 0)
    raise ArgumentError, "unknown mode #{mode.inspect}" unless MODES.include?(mode)

    @rows = rows
    @files = files
    @known = known.uniq
    @mode = mode
    @skip_limit = skip_limit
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

  # @return [Array<String>] every failing example, as list entries
  def failed
    @failed ||= rows.select { |row| row['s'] == 'failed' }.map { |row| self.class.key(row) }.uniq.sort
  end

  # @return [Array<String>] failures that are not on the list
  def new_failures
    failed - known
  end

  # @return [Array<String>] list entries whose example ran and did not fail
  def fixed
    ran = rows.reject { |row| row['s'] == 'failed' }.map { |row| self.class.key(row) }
    (known & ran) - failed
  end

  # @return [Array<String>] list entries no example in the run matches
  def stale
    known - rows.map { |row| self.class.key(row) }
  end

  # @return [Array<String>] spec files that timed out, wrote no results or failed to load
  def unfinished_files
    files.select { |file| file['timed_out'] || !file['json'] || file['load_errors'].to_i.positive? }
         .map { |file| file['file'] }
  end

  # @return [Array<Hash>] examples skipped on Windows through windows_skip
  def windows_skips
    rows.select { |row| row['s'] == 'pending' && row['p'].to_s.start_with?(SKIP_MARK) }
  end

  # @return [Boolean] whether the run passes in this mode
  def ok?
    case @mode
    when 'report' then true
    when 'ratchet' then new_failures.empty? && unfinished_files.empty? && windows_skips.size <= @skip_limit
    else failed.empty? && unfinished_files.empty? && windows_skips.size <= @skip_limit
    end
  end

  # @return [String] the report as Markdown
  def to_markdown
    lines = ["## Full Ruby suite on Windows (#{@mode})", '']
    lines << "- examples: #{rows.size}, failed: #{failed.size}, pending: #{rows.count { |row| row['s'] == 'pending' }}"
    lines << "- known failures on the list: #{known.size}"
    lines << "- **failures not on the list: #{new_failures.size}**"
    lines << "- list entries that passed: #{fixed.size}"
    lines << "- list entries matching no example: #{stale.size}"
    lines << "- spec files that did not finish or load: #{unfinished_files.size}"
    lines << "- Windows skips: #{windows_skips.size} (limit #{@skip_limit})"
    section(lines, 'Failures not on the list', new_failures)
    section(lines, 'List entries that passed (delete them, or look for a flake)', fixed)
    section(lines, 'List entries matching no example (renamed or removed)', stale)
    section(lines, 'Spec files that did not finish or load', unfinished_files)
    section(lines, 'Windows skips', windows_skips.map { |row| "#{self.class.key(row)} #{row['p']}" })
    lines << '' << (ok? ? 'Result: pass.' : 'Result: FAIL.')
    lines.join("\n")
  end

  # Reads a results directory and the list from disk.
  # @param out_dir [String] results directory
  # @param list_path [String] path of the list
  # @param mode [String]
  # @param skip_limit [Integer]
  # @return [WindowsFullSuiteReport]
  def self.load(out_dir:, list_path:, mode:, skip_limit:)
    rows = File.readlines(File.join(out_dir, 'examples.jsonl'), encoding: 'UTF-8').map { |line| JSON.parse(line) }
    files = JSON.parse(File.read(File.join(out_dir, 'summary.json'), encoding: 'UTF-8')).fetch('files')
    known = File.file?(list_path) ? parse_list(File.read(list_path, encoding: 'UTF-8')) : []
    new(rows: rows, files: files, known: known, mode: mode, skip_limit: skip_limit)
  end

  private

  def section(lines, title, items)
    return if items.empty?

    lines << '' << "### #{title}" << ''
    items.first(LISTED).each { |item| lines << "- `#{item}`" }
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
  File.write(File.join(out_dir, 'failed.txt'), "#{report.failed.join("\n")}\n")
  summary = ENV.fetch('GITHUB_STEP_SUMMARY', nil)
  File.write(summary, "#{text}\n", mode: 'a') if summary
  exit(report.ok? ? 0 : 1)
end
