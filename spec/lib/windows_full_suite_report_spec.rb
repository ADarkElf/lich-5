# frozen_string_literal: true

require 'rspec'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'fileutils'
require_relative '../../.github/scripts/windows_full_suite_report'

RSpec.describe WindowsFullSuiteReport do
  def row(file, description, status, pending: nil, **extra)
    { 'f' => file, 'd' => description, 's' => status, 'p' => pending }.merge(extra.transform_keys(&:to_s)).compact
  end

  # A unit record whose counts and exit status agree with the rows given for it.
  def unit(path, rows = self.rows, **extra)
    mine = rows.select { |example| example['f'] == path }
    failures = mine.count { |example| example['s'] == 'failed' }
    { 'unit' => path[/\w+(?=_spec)/], 'files' => [path], 'timed_out' => false, 'json' => true, 'load_errors' => 0,
      'examples' => mine.size, 'failures' => failures, 'pending' => mine.count { |example| example['s'] == 'pending' },
      'exit' => failures.zero? ? 0 : 1, 'seed' => 4242 }.merge(extra.transform_keys(&:to_s))
  end

  let(:rows) do
    [
      row('spec/a_spec.rb', 'A passes', 'passed'),
      row('spec/a_spec.rb', 'A known failure', 'failed', id: './spec/a_spec.rb[1:2]'),
      row('spec/a_spec.rb', 'A fixed since the list was written', 'passed'),
      row('spec/b_spec.rb', 'B new failure', 'failed', id: './spec/b_spec.rb[1:1]'),
      row('spec/b_spec.rb', 'B skipped on Windows', 'pending', pending: '[windows] needs the symlink privilege'),
      row('spec/b_spec.rb', 'B pending for another reason', 'pending', pending: 'not written yet')
    ]
  end
  let(:units) { [unit('spec/a_spec.rb'), unit('spec/b_spec.rb')] }
  let(:known) do
    ['spec/a_spec.rb :: A known failure', 'spec/a_spec.rb :: A fixed since the list was written',
     'spec/gone_spec.rb :: renamed away']
  end

  def report(mode: 'report', skip_limit: 0, rows: self.rows, units: nil, known: self.known, **rest)
    units ||= rows.map { |example| example['f'] }.uniq.map { |path| unit(path, rows) }
    described_class.new(rows: rows, units: units, known: known, mode: mode, skip_limit: skip_limit, **rest)
  end

  it 'reads a list, leaving out comments and blank lines' do
    text = "# header\n\nspec/a_spec.rb :: one\n  spec/b_spec.rb :: two  \r\n# trailing\n"
    expect(described_class.parse_list(text)).to eq(['spec/a_spec.rb :: one', 'spec/b_spec.rb :: two'])
  end

  it 'sorts each example into new, fixed and stale against the list' do
    subject = report
    expect(subject.failed).to eq(['spec/a_spec.rb :: A known failure', 'spec/b_spec.rb :: B new failure'])
    expect(subject.new_failures).to eq(['spec/b_spec.rb :: B new failure'])
    expect(subject.still_failing).to eq(['spec/a_spec.rb :: A known failure'])
    expect(subject.fixed).to eq(['spec/a_spec.rb :: A fixed since the list was written'])
    expect(subject.stale).to eq(['spec/gone_spec.rb :: renamed away'])
    expect(subject).to be_complete
  end

  it 'counts only skips made through windows_skip' do
    expect(report.windows_skips.map { |skip| skip['d'] }).to eq(['B skipped on Windows'])
  end

  describe 'what counts as fixed' do
    let(:entry) { 'spec/a_spec.rb :: A known failure' }

    def with_status(status, pending: nil)
      [row('spec/a_spec.rb', 'A known failure', status, pending: pending)]
    end

    it 'counts a list entry whose one example passed (the positive control)' do
      subject = report(rows: with_status('passed'), known: [entry])
      expect(subject.fixed).to eq([entry])
      expect(subject.known_skipped + subject.known_pending + subject.stale + subject.failed).to be_empty
    end

    it 'does not count a known failure that is now skipped on Windows, even inside the skip limit' do
      subject = report(rows: with_status('pending', pending: '[windows] needs the execute bit'), known: [entry], skip_limit: 1)
      expect(subject.fixed).to be_empty
      expect(subject.known_skipped).to eq([entry])
      expect(subject.windows_skips.size).to eq(1)
      expect(subject.to_markdown).to include('list entries that passed: 0', 'now skipped on Windows (not fixed): 1')
    end

    it 'does not count a known failure that is now pending for another reason' do
      subject = report(rows: with_status('pending', pending: 'not written yet'), known: [entry])
      expect(subject.fixed).to be_empty
      expect(subject.known_pending).to eq([entry])
      expect(subject.known_skipped).to be_empty
    end

    it 'does not count an entry no example matches' do
      subject = report(rows: [row('spec/a_spec.rb', 'another', 'passed')], known: [entry])
      expect(subject.fixed).to be_empty
      expect(subject.stale).to eq([entry])
    end

    it 'does not count an entry whose example failed' do
      subject = report(rows: with_status('failed'), known: [entry])
      expect(subject.fixed).to be_empty
      expect(subject.still_failing).to eq([entry])
    end

    it 'counts skips against the limit whether or not the list knew them' do
      skipped = with_status('pending', pending: '[windows] needs the execute bit')
      expect(report(mode: 'ratchet', rows: skipped, known: [entry], skip_limit: 0).ok?).to be(false)
      expect(report(mode: 'ratchet', rows: skipped, known: [entry], skip_limit: 1).ok?).to be(true)
    end
  end

  describe 'examples that share one list entry' do
    def twins(first, second)
      [row('spec/a_spec.rb', 'same words', first, id: './spec/a_spec.rb[1:1]', l: 10, pending: ('later' if first == 'pending')),
       row('spec/a_spec.rb', 'same words', second, id: './spec/a_spec.rb[1:2]', l: 20, pending: ('later' if second == 'pending'))]
    end

    let(:entry) { 'spec/a_spec.rb :: same words' }

    it 'counts two failures with one key as two failures and voids the comparison' do
      subject = report(mode: 'ratchet', rows: twins('failed', 'failed'), known: [entry])
      expect(subject.failed_rows.size).to eq(2)
      expect(subject.failed).to eq([entry])
      expect(subject.collisions.size).to eq(1)
      expect(subject.collisions.first).to include('./spec/a_spec.rb[1:1] failed', './spec/a_spec.rb[1:2] failed')
      expect(subject).not_to be_complete
      expect(subject.ok?).to be(false)
      expect(subject.to_markdown).to include('failed examples: 2, as list entries: 1', 'the comparison is void')
    end

    it 'voids the comparison when one of the two passed' do
      subject = report(mode: 'ratchet', rows: twins('failed', 'passed'), known: [entry])
      expect(subject.collisions.first).to include('[1:1] failed', '[1:2] passed')
      expect(subject.fixed).to be_empty
      expect(subject.ok?).to be(false)
    end

    it 'voids the comparison when one of the two is pending' do
      subject = report(mode: 'ratchet', rows: twins('failed', 'pending'), known: [entry])
      expect(subject.collisions.first).to include('[1:1] failed', '[1:2] pending')
      expect(subject.ok?).to be(false)
    end

    it 'voids the comparison when both passed, since a later failure of either would hide behind the other' do
      subject = report(mode: 'required', rows: twins('passed', 'passed'), known: [])
      expect(subject.collisions.size).to eq(1)
      expect(subject.ok?).to be(false)
    end

    it 'names the two places by file and line when the rows carry no RSpec ID' do
      rows = twins('failed', 'failed').map { |example| example.except('id') }
      expect(report(rows: rows).collisions.first).to include('spec/a_spec.rb:10 failed', 'spec/a_spec.rb:20 failed')
    end

    it 'voids the comparison for a list entry written twice' do
      passing = [row('spec/a_spec.rb', 'same words', 'passed')]
      subject = report(mode: 'ratchet', rows: passing, known: [entry, entry])
      expect(subject.repeated_entries).to eq([entry])
      expect(subject.known).to eq([entry])
      expect(subject.ok?).to be(false)
      expect(subject.to_markdown).to include('### List entries written more than once')
    end
  end

  describe 'an incomplete measurement' do
    let(:passing) { [row('spec/a_spec.rb', 'A passes', 'passed')] }

    def reasons(**arguments)
      report(**arguments).incomplete_reasons.join("\n")
    end

    it 'accepts a run whose every unit ended as its results say (the control)' do
      subject = report(mode: 'required', rows: passing, known: [], expected_files: ['spec/a_spec.rb'])
      expect(subject.incomplete_reasons).to be_empty
      expect(subject.ok?).to be(true)
    end

    it 'accepts an exit status of 1 from a unit with failed examples' do
      expect(report(known: []).incomplete_reasons).to be_empty
    end

    it 'rejects a run with no units and no rows' do
      subject = report(mode: 'required', rows: [], units: [], known: [])
      expect(subject.incomplete_reasons).to include('no spec file ran')
      expect(subject.ok?).to be(false)
      expect(report(mode: 'ratchet', rows: [], units: [], known: []).ok?).to be(false)
    end

    it 'rejects a unit that claims an example the rows do not hold' do
      claimed = [unit('spec/a_spec.rb', [], examples: 1)]
      subject = report(mode: 'required', rows: [], units: claimed, known: [])
      expect(subject.incomplete_reasons.join("\n")).to include('RSpec counted 1 examples, the rows hold 0', 'no example ran')
      expect(subject.ok?).to be(false)
    end

    it 'rejects a unit whose every example passed and whose process still ended badly' do
      odd = [unit('spec/a_spec.rb', passing, exit: 2)]
      subject = report(mode: 'required', rows: passing, units: odd, known: [])
      expect(subject.incomplete_reasons.join("\n")).to include('exit status 2 with 0 failures')
      expect(subject.ok?).to be(false)
      expect(report(mode: 'ratchet', rows: passing, units: odd, known: []).ok?).to be(false)
    end

    it 'rejects a unit that exited 0 with failed examples, and one with no exit status' do
      expect(reasons(units: [unit('spec/a_spec.rb', exit: 0), unit('spec/b_spec.rb')])).to include('exit status 0 with 1 failures')
      expect(reasons(rows: passing, units: [unit('spec/a_spec.rb', passing, exit: nil)])).to include('exit status nil')
    end

    it 'rejects a unit whose failure or pending count disagrees with its rows' do
      expect(reasons(units: [unit('spec/a_spec.rb', failures: 3), unit('spec/b_spec.rb')]))
        .to include('RSpec counted 3 failures, the rows hold 1')
      expect(reasons(units: [unit('spec/a_spec.rb'), unit('spec/b_spec.rb', pending: 0)]))
        .to include('RSpec counted 0 pending, the rows hold 2')
    end

    it 'rejects a unit that timed out, wrote no results or failed to load, and names it' do
      units = [unit('spec/a_spec.rb', timed_out: true), unit('spec/b_spec.rb', json: false, json_error: 'JSON::ParserError'),
               unit('spec/c_spec.rb', [], load_errors: 1, exit: 1)]
      subject = report(units: units)
      expect(subject.unfinished_units).to eq(['a (spec/a_spec.rb)', 'b (spec/b_spec.rb)', 'c (spec/c_spec.rb)'])
      expect(subject.incomplete_reasons.join("\n"))
        .to include('a (spec/a_spec.rb): timed out', 'wrote no results (JSON::ParserError)', '1 errors outside examples')
    end

    it 'rejects a full run that left out a spec file the checkout has' do
      subject = report(mode: 'ratchet', rows: passing, known: [], expected_files: %w[spec/a_spec.rb spec/z_spec.rb])
      expect(subject.incomplete_reasons).to eq(['1 spec files did not run: spec/z_spec.rb'])
      expect(subject.ok?).to be(false)
    end

    it 'rejects a file that ran in two units, and rows from a file no unit ran' do
      twice = [unit('spec/a_spec.rb', passing), unit('spec/a_spec.rb', passing, unit: 'again')]
      expect(reasons(rows: passing, units: twice)).to include('1 spec files ran in more than one unit')
      expect(reasons(rows: passing + [row('spec/q_spec.rb', 'stray', 'passed')], units: [unit('spec/a_spec.rb', passing)]))
        .to include('examples from 1 files no unit ran: spec/q_spec.rb')
    end

    it 'rejects totals that disagree with the rows' do
      totals = { 'units' => 1, 'spec_files' => 1, 'examples' => 9, 'failures' => 0, 'pending' => 0 }
      expect(reasons(rows: passing, totals: totals)).to eq('summary.json totals 9 examples, the results hold 1')
      expect(reasons(rows: passing, totals: totals.merge('examples' => 1))).to eq('')
    end

    it 'rejects totals that are not an object, or lack a count' do
      expect(reasons(rows: passing, totals: [])).to eq('summary.json "totals" is not an object')
      expect(reasons(rows: passing, totals: { 'units' => 1, 'spec_files' => 1, 'examples' => 1, 'failures' => 0 }))
        .to eq('summary.json totals have no whole number for pending')
      expect(reasons(rows: passing, totals: { 'units' => 2, 'spec_files' => 3, 'examples' => 1, 'failures' => 0, 'pending' => 0 }))
        .to include('totals 2 units, the results hold 1', 'totals 3 spec_files, the results hold 1')
    end

    it 'rejects a list line that is not a spec file, the separator and a description' do
      ['spec/a_spec.rb A known failure', 'spec/a_spec.rb :: ', ' :: A known failure', 'spec/a.rb :: A known failure'].each do |line|
        subject = report(mode: 'required', rows: passing, known: [line])
        expect(subject.incomplete_reasons.join("\n")).to include('1 lines of the list are not', line.inspect), line
        expect(subject.ok?).to be(false), line
      end
    end

    it 'rejects a row from a file its unit did not run, or with an RSpec ID from another file' do
      two = [row('spec/a_spec.rb', 'A passes', 'passed', u: 'a', id: './spec/a_spec.rb[1:1]'),
             row('spec/b_spec.rb', 'B passes', 'passed', u: 'b', id: './spec/b_spec.rb[1:1]')]
      units = [unit('spec/a_spec.rb', two), unit('spec/b_spec.rb', two)]
      expect(reasons(rows: two, units: units)).to eq('')

      moved = [two.first, two.last.merge('f' => 'spec/a_spec.rb', 'id' => './spec/a_spec.rb[1:9]', 'd' => 'A unique')]
      expect(reasons(rows: moved, units: units))
        .to include('1 example rows are from a file their unit did not run: spec/a_spec.rb in unit b')

      relabelled = [two.first, two.last.merge('id' => './spec/a_spec.rb[1:9]')]
      expect(reasons(rows: relabelled, units: units))
        .to include('1 example rows have an RSpec ID from another file: ./spec/a_spec.rb[1:9] filed under spec/b_spec.rb')
    end

    it 'accepts a spec file that holds no example for this platform' do
      empty = unit('spec/only_linux_spec.rb', passing)
      subject = report(mode: 'required', rows: passing, units: [unit('spec/a_spec.rb', passing), empty], known: [],
                       totals: { 'units' => 2, 'spec_files' => 2, 'examples' => 1, 'failures' => 0, 'pending' => 0 })
      expect(subject.incomplete_reasons).to be_empty
      expect(subject.ok?).to be(true)
    end

    it 'rejects malformed rows and unit records without raising' do
      subject = report(rows: passing + [{ 'f' => 'spec/a_spec.rb' }, 'text'],
                       units: [unit('spec/a_spec.rb', passing), { 'files' => 'spec/a_spec.rb' }], known: [])
      expect(subject.incomplete_reasons).to include('2 malformed example rows', '1 malformed unit record')
      expect(subject.rows.size).to eq(1)
    end

    it 'says so in report mode, which still never fails' do
      subject = report(mode: 'report', rows: [], units: [], known: [])
      expect(subject.ok?).to be(true)
      expect(subject.to_markdown).to include('measurement: **INCOMPLETE', '### Why the measurement is incomplete',
                                             '- no spec file ran', 'This measurement is incomplete.')
    end

    it 'says a clean run is complete in report mode' do
      text = report(rows: passing, known: []).to_markdown
      expect(text).to include('measurement: **complete**')
      expect(text).to end_with('The measurement is complete.')
    end
  end

  describe 'a partial run' do
    let(:partial) { { 'partial' => true, 'partial_reason' => 'FULL_SUITE_SPECS named 1 of 500 spec files', 'seed' => 7 } }
    let(:passing) { [row('spec/a_spec.rb', 'A passes', 'passed')] }

    it 'is never a full-suite verdict in ratchet or required mode, however clean' do
      %w[ratchet required].each do |mode|
        subject = report(mode: mode, rows: passing, known: [], run: partial, expected_files: %w[spec/a_spec.rb spec/z_spec.rb])
        expect(subject).to be_complete
        expect(subject.ok?).to be(false)
        expect(subject.to_markdown).to include('partial (FULL_SUITE_SPECS named 1 of 500 spec files): not a full-suite verdict')
      end
    end

    it 'does not call unmeasured list entries stale' do
      known = ['spec/a_spec.rb :: gone from this file', 'spec/z_spec.rb :: in a file that did not run']
      subject = report(rows: passing, known: known, run: partial)
      expect(subject.stale).to eq(['spec/a_spec.rb :: gone from this file'])
      expect(subject.not_measured).to eq(['spec/z_spec.rb :: in a file that did not run'])
    end
  end

  describe 'the verdict' do
    let(:listed) { known + ['spec/b_spec.rb :: B new failure'] }

    it 'never fails in report mode' do
      expect(report(mode: 'report', units: [unit('spec/a_spec.rb', timed_out: true)]).ok?).to be(true)
    end

    it 'fails the ratchet on a failure that is not on the list' do
      expect(report(mode: 'ratchet', skip_limit: 1).ok?).to be(false)
    end

    it 'passes the ratchet when every failure is on the list, even with a fixed entry still listed' do
      expect(report(mode: 'ratchet', skip_limit: 1, known: listed).ok?).to be(true)
    end

    it 'fails the ratchet when Windows skips pass the limit' do
      expect(report(mode: 'ratchet', skip_limit: 0, known: listed).ok?).to be(false)
    end

    it 'fails the ratchet on a unit that did not finish, with no unlisted failure' do
      unfinished = [unit('spec/a_spec.rb'), unit('spec/b_spec.rb', timed_out: true)]
      expect(report(mode: 'ratchet', skip_limit: 1, known: listed, units: unfinished).ok?).to be(false)
    end

    it 'fails required mode on a failure the list knows about' do
      expect(report(mode: 'required', skip_limit: 1, known: listed).ok?).to be(false)
    end

    it 'passes required mode when nothing fails' do
      clean = rows.reject { |example| example['s'] == 'failed' }
      expect(report(mode: 'required', skip_limit: 1, rows: clean, known: []).ok?).to be(true)
    end

    it 'refuses a mode it does not know' do
      expect { report(mode: 'strict') }.to raise_error(ArgumentError, /unknown mode/)
    end
  end

  it 'prints the counts, each changed example, and every failure by RSpec ID and seed' do
    text = report(run: { 'seed' => 4242, 'grouping' => 'file' }).to_markdown
    expect(text).to include('- run: grouping file, seed 4242')
    expect(text).to include('examples: 6, passed: 2, failed: 2, pending: 2')
    expect(text).to include('**failures not on the list: 1**')
    expect(text).to include('- `spec/b_spec.rb :: B new failure`')
    expect(text).to include('- `spec/a_spec.rb :: A fixed since the list was written`')
    expect(text).to include('Windows skips: 1 (limit 0)')
    expect(text).to include('- `./spec/b_spec.rb[1:1] --seed 4242 # spec/b_spec.rb :: B new failure`')
    expect(text).to end_with('The measurement is complete.')
  end

  it 'keeps a first failure that passed when run again alone, and says how the second run went' do
    retried = rows.map { |example| example['d'] == 'B new failure' ? example.merge('r' => { 's' => 'passed' }) : example }
    subject = report(rows: retried)
    expect(subject.new_failures).to eq(['spec/b_spec.rb :: B new failure'])
    expect(subject.failure_lines.last).to end_with('# spec/b_spec.rb :: B new failure # alone: passed')
  end

  describe 'from a results directory' do
    let(:script) { File.expand_path('../../.github/scripts/windows_full_suite_report.rb', __dir__) }

    def totals_of(rows, units)
      { 'units' => units.size, 'spec_files' => units.sum { |record| record['files'].size }, 'examples' => rows.size,
        'failures' => rows.count { |example| example['s'] == 'failed' },
        'pending' => rows.count { |example| example['s'] == 'pending' } }
    end

    def write_results(directory, rows: self.rows, units: self.units, list: known, totals: totals_of(rows, units))
      File.write(File.join(directory, 'examples.jsonl'), rows.map { |example| JSON.generate(example) }.join("\n"))
      File.write(File.join(directory, 'summary.json'),
                 JSON.generate({ 'run' => { 'seed' => 4242 }, 'totals' => totals, 'units' => units }.compact))
      FileUtils.mkdir_p(File.join(directory, 'spec'))
      units.flat_map { |record| record['files'] }.each { |path| File.write(File.join(directory, path), '') }
      File.write(File.join(directory, 'known.txt'), "#{list.join("\n")}\n") if list
    end

    def load_from(directory, mode: 'ratchet', list: 'known.txt')
      described_class.load(out_dir: directory, list_path: File.join(directory, list), mode: mode, skip_limit: 1,
                           root: directory)
    end

    it 'runs as a script and exits by the verdict' do
      Dir.mktmpdir('windows-full-report') do |directory|
        write_results(directory)
        env = { 'FULL_SUITE_OUT' => directory, 'WINDOWS_KNOWN_LIST' => File.join(directory, 'known.txt'),
                'WINDOWS_SKIP_LIMIT' => '1', 'GITHUB_STEP_SUMMARY' => nil }

        stdout, _stderr, status = Open3.capture3(env.merge('WINDOWS_SUITE_MODE' => 'report'), RbConfig.ruby, script,
                                                 chdir: directory)
        expect(status.exitstatus).to eq(0)
        expect(stdout).to include('measurement: **complete**', 'failures not on the list: 1')
        expect(File.read(File.join(directory, 'failed.txt')).lines.map(&:chomp))
          .to eq(['spec/a_spec.rb :: A known failure', 'spec/b_spec.rb :: B new failure'])
        expect(File.read(File.join(directory, 'failed_ids.txt'))).to include('./spec/b_spec.rb[1:1] --seed 4242')

        _stdout, _stderr, status = Open3.capture3(env.merge('WINDOWS_SUITE_MODE' => 'ratchet'), RbConfig.ruby, script,
                                                  chdir: directory)
        expect(status.exitstatus).to eq(1)
      end
    end

    it 'finds a spec file in the checkout that the run left out' do
      Dir.mktmpdir('windows-full-report') do |directory|
        write_results(directory, list: known + ['spec/b_spec.rb :: B new failure'])
        expect(load_from(directory).ok?).to be(true)

        File.write(File.join(directory, 'spec', 'left_out_spec.rb'), '')
        subject = load_from(directory)
        expect(subject.incomplete_reasons).to eq(['1 spec files did not run: spec/left_out_spec.rb'])
        expect(subject.ok?).to be(false)
      end
    end

    describe 'that disagrees with itself' do
      let(:two) do
        [row('spec/a_spec.rb', 'A passes', 'passed', u: 'a', id: './spec/a_spec.rb[1:1]'),
         row('spec/b_spec.rb', 'B passes', 'passed', u: 'b', id: './spec/b_spec.rb[1:1]')]
      end
      let(:two_units) { [unit('spec/a_spec.rb', two), unit('spec/b_spec.rb', two)] }

      def verdicts(directory)
        %w[report ratchet required].to_h { |mode| [mode, load_from(directory, mode: mode)] }
      end

      def expect_refused(directory, reason)
        verdicts(directory).each do |mode, subject|
          expect(subject.incomplete_reasons.join("\n")).to include(reason), mode
          expect(subject.ok?).to be(mode == 'report'), mode
        end
        expect(load_from(directory, mode: 'report').to_markdown).to include('INCOMPLETE', reason)
      end

      it 'passes two clean one-file units in every mode' do
        Dir.mktmpdir('windows-full-report') do |directory|
          write_results(directory, rows: two, units: two_units, list: ['spec/gone_spec.rb :: renamed away'])
          verdicts(directory).each do |mode, subject|
            expect(subject.incomplete_reasons).to be_empty, mode
            expect(subject.ok?).to be(true), mode
          end
        end
      end

      it 'is incomplete without the totals' do
        Dir.mktmpdir('windows-full-report') do |directory|
          write_results(directory, rows: two, units: two_units, list: [], totals: nil)
          expect_refused(directory, 'summary.json has no "totals" object')
        end
      end

      it 'is incomplete when a row belongs to another unit\'s file' do
        Dir.mktmpdir('windows-full-report') do |directory|
          moved = [two.first, two.last.merge('f' => 'spec/a_spec.rb', 'id' => './spec/a_spec.rb[1:2]', 'd' => 'A unique')]
          write_results(directory, rows: moved, units: two_units, list: [])
          expect_refused(directory, '1 example rows are from a file their unit did not run: spec/a_spec.rb in unit b')
        end
      end

      it 'is incomplete when a list line has no separator' do
        Dir.mktmpdir('windows-full-report') do |directory|
          write_results(directory, rows: two, units: two_units, list: ['spec/a_spec.rb A passes'])
          expect_refused(directory, '1 lines of the list are not "spec file :: description": "spec/a_spec.rb A passes"')
        end
      end
    end

    it 'reports a missing configured list in place of comparing with an empty one' do
      Dir.mktmpdir('windows-full-report') do |directory|
        write_results(directory, list: nil)
        subject = load_from(directory, mode: 'required')
        expect(subject.incomplete_reasons.join("\n")).to include('the known-failures list is missing')
        expect(subject.ok?).to be(false)
      end
    end

    it 'reports missing or malformed result files without raising' do
      Dir.mktmpdir('windows-full-report') do |directory|
        File.write(File.join(directory, 'known.txt'), '')
        expect(load_from(directory).incomplete_reasons.join("\n"))
          .to include('examples.jsonl is missing', 'summary.json is missing', 'no spec file ran')

        File.write(File.join(directory, 'examples.jsonl'), "{not json\n")
        File.write(File.join(directory, 'summary.json'), '[]')
        subject = load_from(directory)
        expect(subject.incomplete_reasons.join("\n"))
          .to include('examples.jsonl could not be read: JSON::ParserError', 'summary.json has no "units" list')
        expect(subject.ok?).to be(false)
        expect(load_from(directory, mode: 'report').to_markdown).to include('INCOMPLETE')
      end
    end
  end
end
