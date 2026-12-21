# frozen_string_literal: true

require 'rspec'
require 'json'
require 'stringio'
require 'tmpdir'
require 'fileutils'
require_relative '../../.github/scripts/windows_full_suite'

RSpec.describe WindowsFullSuite do
  # A small checkout with a spec file in three of the four process families.
  def checkout
    Dir.mktmpdir('windows-full-suite') do |root|
      write(root, 'spec/support/shared.rb', <<~RUBY)
        RSpec.shared_examples 'a shared pass' do
          it('passes from the shared file') { expect(1).to eq(1) }
        end
      RUBY
      write(root, 'spec/lib/plain_spec.rb', <<~RUBY)
        require_relative '../support/shared'
        RSpec.describe 'plain' do
          it('passes') { expect(1).to eq(1) }
          it('fails every time') { expect(1).to eq(2) }
          it('waits') { skip '[windows] needs the execute bit' }
          it_behaves_like 'a shared pass'
        end
      RUBY
      # Fails the first time it runs in a checkout and passes after that.
      write(root, 'spec/lib/once_spec.rb', <<~RUBY)
        RSpec.describe 'once' do
          it 'fails only the first time' do
            mark = File.join(__dir__, 'ran.mark')
            first = !File.exist?(mark)
            File.write(mark, '')
            expect(first).to be(false)
          end
        end
      RUBY
      write(root, 'spec/lib/webui/native_spec.rb', "RSpec.describe('native') { it('passes') { expect(1).to eq(1) } }\n")
      write(root, 'spec/lib/common/script_scope_a_spec.rb', "RSpec.describe('scope') { it('passes') { expect(1).to eq(1) } }\n")
      write(root, 'spec/support/windows_known_failures.txt', "# known\nspec/lib/plain_spec.rb :: plain fails every time\n")
      yield root
    end
  end

  def write(root, path, text)
    FileUtils.mkdir_p(File.dirname(File.join(root, path)))
    File.binwrite(File.join(root, path), text)
  end

  def run_suite(root, **env)
    out = File.join(root, 'out')
    io = StringIO.new
    summary = described_class.run({ 'FULL_SUITE_OUT' => out, 'FULL_SUITE_SEED' => '321' }.merge(env.transform_keys(&:to_s)),
                                  root: root, io: io)
    rows = File.readlines(File.join(out, 'examples.jsonl')).map { |line| JSON.parse(line) }
    [summary, rows, io.string, out]
  end

  def report_for(root, out, mode: 'ratchet')
    WindowsFullSuiteReport.load(out_dir: out, list_path: File.join(root, 'spec/support/windows_known_failures.txt'),
                                mode: mode, skip_limit: 1, root: root)
  end

  let(:files) do
    %w[spec/lib/a_spec.rb spec/lib/b_spec.rb spec/lib/c_spec.rb spec/lib/d_spec.rb spec/lib/e_spec.rb
       spec/lib/webui/n_spec.rb spec/lib/common/webui_launcher/l_spec.rb spec/lib/common/script_scope_s_spec.rb]
  end

  def with_files(lines_by_file)
    Dir.mktmpdir('windows-full-plan') do |root|
      lines_by_file.each { |path, lines| write(root, path, "x\n" * lines) }
      yield root
    end
  end

  describe '.units_for' do
    it 'makes one unit per spec file, in order, when the grouping is file' do
      units = described_class.units_for(files, grouping: 'file', workers: 4)
      expect(units.map { |unit| unit['files'] }).to eq(files.map { |path| [path] })
      expect(units.map { |unit| unit['unit'] }).to eq(%w[0000 0001 0002 0003 0004 0005 0006 0007])
      expect(units.map { |unit| unit['family'] }.uniq).to eq(%w[legacy native launcher compatibility])
      expect(units).to all(satisfy { |unit| !unit.key?('worker') })
    end

    it 'cuts each CI process family into groups that hold every file once' do
      with_files(files.to_h { |path| [path, 10] }) do |root|
        units = described_class.units_for(files, grouping: 'grouped', workers: 2, root: root)
        expect(units.flat_map { |unit| unit['files'] }.sort).to eq(files.sort)
        expect(units.map { |unit| unit['unit'] }).to eq(%w[legacy-1 legacy-2 native-1 launcher-1 compatibility-1])
        expect(units.map { |unit| unit['worker'] }).to eq([0, 1, 0, 0, 0])
        units.each do |unit|
          expect(WebUITransitionSuites.partition(unit['files']).keys).to eq([unit['family'].to_sym])
          expect(unit['files']).to eq(unit['files'].sort)
        end
      end
    end

    it 'balances a family by line count, largest file first' do
      weights = { 'spec/lib/a_spec.rb' => 100, 'spec/lib/b_spec.rb' => 60, 'spec/lib/c_spec.rb' => 50, 'spec/lib/d_spec.rb' => 5 }
      with_files(weights) do |root|
        units = described_class.units_for(weights.keys, grouping: 'grouped', workers: 2, root: root)
        expect(units.map { |unit| unit['files'] })
          .to eq([%w[spec/lib/a_spec.rb spec/lib/d_spec.rb], %w[spec/lib/b_spec.rb spec/lib/c_spec.rb]])
      end
    end

    # Ten short lines weigh more than three long ones, though they are fewer
    # bytes. By bytes the order of these files would also change between an LF
    # checkout and a CRLF one, and the groups with it.
    it 'weighs a file by its lines, so LF and CRLF checkouts cut the same groups' do
      content = { 'spec/lib/a_spec.rb' => ['x'] * 10, 'spec/lib/b_spec.rb' => ['x' * 12] * 2, 'spec/lib/c_spec.rb' => ['x' * 12] * 3 }
      groups = ["\n", "\r\n"].map do |line_end|
        Dir.mktmpdir('windows-full-plan') do |root|
          content.each { |path, lines| write(root, path, lines.map { |line| line + line_end }.join) }
          described_class.units_for(content.keys, grouping: 'grouped', workers: 2, root: root).map { |unit| unit['files'] }
        end
      end
      expect(groups.first).to eq([['spec/lib/a_spec.rb'], %w[spec/lib/b_spec.rb spec/lib/c_spec.rb]])
      expect(groups.last).to eq(groups.first)
    end

    it 'refuses a grouping it does not know' do
      expect { described_class.units_for(files, grouping: 'random', workers: 4) }.to raise_error(ArgumentError, /unknown grouping/)
    end
  end

  describe '.build_plan' do
    it 'plans the whole checkout with the given seed' do
      checkout do |root|
        plan = described_class.build_plan({ 'FULL_SUITE_SEED' => '99', 'FULL_SUITE_GROUPING' => 'grouped' }, root: root)
        expect(plan.values_at('seed', 'grouping', 'workers')).to eq([99, 'grouped', 4])
        expect(plan['units'].flat_map { |unit| unit['files'] }.sort).to eq(described_class.discover(root))
        expect(plan).not_to have_key('partial')
      end
    end

    it 'picks a seed when none is given' do
      checkout { |root| expect(described_class.build_plan({}, root: root)['seed']).to be_between(0, 65_535) }
    end

    it 'marks a run of chosen spec files as partial' do
      checkout do |root|
        plan = described_class.build_plan({ 'FULL_SUITE_SPECS' => 'spec/lib/plain_spec.rb', 'FULL_SUITE_GROUPING' => 'grouped' }, root: root)
        expect(plan['units'].map { |unit| unit['files'] }).to eq([['spec/lib/plain_spec.rb']])
        expect(plan.values_at('partial', 'partial_reason')).to eq([true, 'FULL_SUITE_SPECS named 1 of 4 spec files'])
      end
    end

    it 'takes units, seed and grouping from a stored plan, and marks a choice of units as partial' do
      checkout do |root|
        stored = described_class.build_plan({ 'FULL_SUITE_SEED' => '99', 'FULL_SUITE_GROUPING' => 'grouped' }, root: root)
        path = File.join(root, 'plan.json')
        File.write(path, JSON.generate(stored))

        whole = described_class.build_plan({ 'FULL_SUITE_PLAN' => path, 'FULL_SUITE_SEED' => '5' }, root: root)
        expect(whole.slice('seed', 'grouping', 'units')).to eq(stored.slice('seed', 'grouping', 'units'))
        expect(whole).not_to have_key('partial')

        part = described_class.build_plan({ 'FULL_SUITE_PLAN' => path, 'FULL_SUITE_UNITS' => 'native-1' }, root: root)
        expect(part['units']).to eq(stored['units'].select { |unit| unit['unit'] == 'native-1' })
        expect(part.values_at('seed', 'partial', 'partial_reason')).to eq([99, true, 'units native-1 of 4'])

        expect { described_class.build_plan({ 'FULL_SUITE_PLAN' => path, 'FULL_SUITE_UNITS' => 'nope-9' }, root: root) }
          .to raise_error(ArgumentError, /no unit named nope-9/)
      end
    end
  end

  it 'gives each worker the environment parallel_tests gives it' do
    expect(described_class.worker_env(0, 4)).to eq('TEST_ENV_NUMBER' => '', 'PARALLEL_TEST_GROUPS' => '4')
    expect(described_class.worker_env(2, 4)).to eq('TEST_ENV_NUMBER' => '3', 'PARALLEL_TEST_GROUPS' => '4')
  end

  describe '.run, one process per spec file' do
    it 'records every example with its RSpec ID, the seed, and the exit status of each unit' do
      checkout do |root|
        summary, rows, = run_suite(root)

        expect(summary['run']).to include('seed' => 321, 'grouping' => 'file', 'workers' => 4, 'ruby' => RUBY_DESCRIPTION)
        expect(summary['totals']).to include('units' => 4, 'spec_files' => 4, 'examples' => 7, 'failures' => 2, 'pending' => 1)
        plain = summary['units'].find { |unit| unit['files'] == ['spec/lib/plain_spec.rb'] }
        expect(plain).to include('exit' => 1, 'examples' => 4, 'failures' => 1, 'pending' => 1, 'seed' => 321,
                                 'timed_out' => false, 'json' => true)
        expect(summary['units'].map { |unit| unit['seed'] }.uniq).to eq([321])

        failure = rows.find { |row| row['d'] == 'plain fails every time' }
        expect(failure).to include('f' => 'spec/lib/plain_spec.rb', 's' => 'failed', 'u' => plain['unit'])
        expect(failure['id']).to match(%r{\A\./spec/lib/plain_spec\.rb\[1:\d+\]\z})
        expect(failure['b']).to be_an(Array).and(satisfy { |trace| !trace.empty? })
        expect(rows.find { |row| row['d'] == 'plain waits' }).to include('s' => 'pending', 'p' => '[windows] needs the execute bit')
      end
    end

    it 'files an example from a shared group under the spec file that ran it' do
      checkout do |root|
        _summary, rows, = run_suite(root)
        shared = rows.find { |row| row['d'].include?('passes from the shared file') }
        expect(shared).to include('f' => 'spec/lib/plain_spec.rb', 's' => 'passed')
      end
    end

    it 'writes the plan before it runs and the replay commands after' do
      checkout do |root|
        _summary, rows, output, out = run_suite(root)
        plan = JSON.parse(File.read(File.join(out, 'plan.json')))
        expect(plan['units'].map { |unit| unit['files'] }).to eq(described_class.discover(root).map { |path| [path] })
        expect(plan['run']).to include('seed' => 321)

        failure = rows.find { |row| row['d'] == 'plain fails every time' }
        replay = File.read(File.join(out, 'replay.txt'))
        expect(replay).to include("ruby -S rspec '#{failure['id']}' --seed 321")
        expect(replay).to match(/unit \d{4}: set TEST_ENV_NUMBER="\d?" PARALLEL_TEST_GROUPS="4", then: ruby -S rspec --seed 321 spec\/lib\/plain_spec\.rb/)
        expect(output).to include('Seed 321, grouping file, 4 units, 4 workers', "ruby -S rspec '#{failure['id']}' --seed 321")
      end
    end

    it 'runs a failure the list does not know again alone, and keeps the first failure when that passes' do
      checkout do |root|
        _summary, rows, _output, out = run_suite(root)
        flaky = rows.find { |row| row['d'] == 'once fails only the first time' }
        expect(flaky['s']).to eq('failed')
        expect(flaky['r']).to include('s' => 'passed', 'exit' => 0)
        expect(File).to exist(File.join(out, flaky['r']['json']))
        expect(rows.find { |row| row['d'] == 'plain fails every time' }).not_to have_key('r')

        report = report_for(root, out)
        expect(report.incomplete_reasons).to be_empty
        expect(report.new_failures).to eq(['spec/lib/once_spec.rb :: once fails only the first time'])
        expect(report.failure_lines.join("\n")).to include('# alone: passed')
        expect(report.ok?).to be(false)
      end
    end

    it 'runs every failure again when asked, none when asked, and no more than the limit' do
      checkout do |root|
        _summary, rows, = run_suite(root, FULL_SUITE_RETRY: 'all')
        expect(rows.find { |row| row['d'] == 'plain fails every time' }['r']).to include('s' => 'failed', 'exit' => 1)
      end
      checkout do |root|
        _summary, rows, = run_suite(root, FULL_SUITE_RETRY: 'none')
        expect(rows.count { |row| row.key?('r') }).to eq(0)
      end
      checkout do |root|
        summary, rows, = run_suite(root, FULL_SUITE_RETRY: 'all', FULL_SUITE_RETRY_LIMIT: '1')
        expect(rows.count { |row| row.key?('r') }).to eq(1)
        expect(summary['run']['retries_left_out']).to eq(1)
      end
    end

    it 'kills a unit that passes its time limit and reports the run as incomplete' do
      checkout do |root|
        write(root, 'spec/lib/hang_spec.rb', "RSpec.describe('hang') { it('sleeps') { sleep 60 } }\n")
        summary, _rows, output, out = run_suite(root, FULL_SUITE_SPECS: 'spec/lib/hang_spec.rb', FULL_SUITE_FILE_SECONDS: '2')
        expect(summary['units'].first).to include('timed_out' => true, 'json' => false, 'examples' => 0)
        expect(output).to include('TIMEOUT')
        expect(report_for(root, out).incomplete_reasons.join("\n")).to include('(spec/lib/hang_spec.rb): timed out')
      end
    end

    it 'marks a run of chosen files as partial, which the report never takes for a verdict' do
      checkout do |root|
        summary, _rows, _output, out = run_suite(root, FULL_SUITE_SPECS: 'spec/lib/webui/native_spec.rb')
        expect(summary['run']).to include('partial' => true)
        report = report_for(root, out)
        expect(report.incomplete_reasons).to be_empty
        expect(report.ok?).to be(false)
        expect(report.to_markdown).to include('not a full-suite verdict')
      end
    end
  end

  describe '.run, grouped as the Linux job groups' do
    it 'runs each family in its own processes and gives a complete measurement' do
      checkout do |root|
        summary, rows, _output, out = run_suite(root, FULL_SUITE_GROUPING: 'grouped', FULL_SUITE_RETRY: 'none')
        expect(summary['units'].map { |unit| unit['unit'] }).to eq(%w[compatibility-1 legacy-1 legacy-2 native-1])
        expect(summary['totals']).to include('spec_files' => 4, 'examples' => 7, 'failures' => 2)
        expect(rows.map { |row| row['u'] }.uniq.sort).to eq(%w[compatibility-1 legacy-1 legacy-2 native-1])
        expect(report_for(root, out).incomplete_reasons).to be_empty
      end
    end

    it 'names a failed group in the stored plan, not by a command line of all its files' do
      checkout do |root|
        _summary, _rows, output, out = run_suite(root, FULL_SUITE_GROUPING: 'grouped', FULL_SUITE_RETRY: 'none', FULL_SUITE_WORKERS: '1')
        line = File.read(File.join(out, 'replay.txt')).lines.grep(/\Aunit legacy-1/).first
        expect(line).to include('unit legacy-1 (2 files, worker TEST_ENV_NUMBER="" PARALLEL_TEST_GROUPS="1"): set FULL_SUITE_PLAN=',
                                'plan.json FULL_SUITE_UNITS=legacy-1, then: ruby .github/scripts/windows_full_suite.rb')
        expect(line).not_to include('plain_spec.rb')
        expect(output).to include('FULL_SUITE_UNITS=legacy-1')
      end
    end

    it 'runs a stored group again with the same files, seed and worker' do
      checkout do |root|
        first, _rows, _output, out = run_suite(root, FULL_SUITE_GROUPING: 'grouped', FULL_SUITE_RETRY: 'none')
        stored = File.join(root, 'stored-plan.json')
        FileUtils.cp(File.join(out, 'plan.json'), stored)
        # A new spec file would change a freshly cut plan. The stored one must not notice.
        write(root, 'spec/lib/late_spec.rb', "RSpec.describe('late') { it('passes') { expect(1).to eq(1) } }\n")

        again, rows, = run_suite(root, FULL_SUITE_PLAN: stored, FULL_SUITE_UNITS: 'legacy-2', FULL_SUITE_SEED: '', FULL_SUITE_RETRY: 'none')
        original = first['units'].find { |unit| unit['unit'] == 'legacy-2' }
        expect(again['units'].size).to eq(1)
        expect(again['units'].first.slice('unit', 'files', 'worker', 'seed')).to eq(original.slice('unit', 'files', 'worker', 'seed'))
        expect(again['run']).to include('seed' => 321, 'partial' => true, 'partial_reason' => 'units legacy-2 of 4', 'replay_of' => stored)
        expect(rows.map { |row| row['f'] }.uniq).to eq(original['files'])
      end
    end
  end
end
