# frozen_string_literal: true

require 'rspec'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative '../../.github/scripts/windows_full_suite_report'

RSpec.describe WindowsFullSuiteReport do
  def row(file, description, status, pending: nil)
    { 'f' => file, 'd' => description, 's' => status, 'p' => pending }.compact
  end

  def file(path, **extra)
    { 'file' => path, 'timed_out' => false, 'json' => true, 'load_errors' => 0 }.merge(extra.transform_keys(&:to_s))
  end

  let(:rows) do
    [
      row('spec/a_spec.rb', 'A passes', 'passed'),
      row('spec/a_spec.rb', 'A known failure', 'failed'),
      row('spec/a_spec.rb', 'A fixed since the list was written', 'passed'),
      row('spec/b_spec.rb', 'B new failure', 'failed'),
      row('spec/b_spec.rb', 'B skipped on Windows', 'pending', pending: '[windows] needs the symlink privilege'),
      row('spec/b_spec.rb', 'B pending for another reason', 'pending', pending: 'not written yet')
    ]
  end
  let(:files) { [file('spec/a_spec.rb'), file('spec/b_spec.rb')] }
  let(:known) do
    ['spec/a_spec.rb :: A known failure', 'spec/a_spec.rb :: A fixed since the list was written',
     'spec/gone_spec.rb :: renamed away']
  end

  def report(mode: 'report', skip_limit: 0, rows: self.rows, files: self.files, known: self.known)
    described_class.new(rows: rows, files: files, known: known, mode: mode, skip_limit: skip_limit)
  end

  it 'reads a list, leaving out comments and blank lines' do
    text = "# header\n\nspec/a_spec.rb :: one\n  spec/b_spec.rb :: two  \r\n# trailing\n"
    expect(described_class.parse_list(text)).to eq(['spec/a_spec.rb :: one', 'spec/b_spec.rb :: two'])
  end

  it 'sorts each example into new, fixed and stale against the list' do
    subject = report
    expect(subject.failed).to eq(['spec/a_spec.rb :: A known failure', 'spec/b_spec.rb :: B new failure'])
    expect(subject.new_failures).to eq(['spec/b_spec.rb :: B new failure'])
    expect(subject.fixed).to eq(['spec/a_spec.rb :: A fixed since the list was written'])
    expect(subject.stale).to eq(['spec/gone_spec.rb :: renamed away'])
  end

  it 'counts only skips made through windows_skip' do
    expect(report.windows_skips.map { |skip| skip['d'] }).to eq(['B skipped on Windows'])
  end

  it 'names a spec file that timed out, wrote no results or failed to load' do
    files = [file('spec/a_spec.rb', timed_out: true), file('spec/b_spec.rb', json: false),
             file('spec/c_spec.rb', load_errors: 1), file('spec/d_spec.rb')]
    expect(report(files: files).unfinished_files).to eq(%w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb])
  end

  describe 'the verdict' do
    it 'never fails in report mode' do
      expect(report(mode: 'report', files: [file('spec/a_spec.rb', timed_out: true)]).ok?).to be(true)
    end

    it 'fails the ratchet on a failure that is not on the list' do
      expect(report(mode: 'ratchet', skip_limit: 1).ok?).to be(false)
    end

    it 'passes the ratchet when every failure is on the list, even with a fixed entry still listed' do
      listed = known + ['spec/b_spec.rb :: B new failure']
      expect(report(mode: 'ratchet', skip_limit: 1, known: listed).ok?).to be(true)
    end

    it 'fails the ratchet when Windows skips pass the limit' do
      listed = known + ['spec/b_spec.rb :: B new failure']
      expect(report(mode: 'ratchet', skip_limit: 0, known: listed).ok?).to be(false)
    end

    it 'fails the ratchet on a spec file that did not finish' do
      listed = known + ['spec/b_spec.rb :: B new failure']
      unfinished = [file('spec/a_spec.rb'), file('spec/b_spec.rb', timed_out: true)]
      expect(report(mode: 'ratchet', skip_limit: 1, known: listed, files: unfinished).ok?).to be(false)
    end

    it 'fails required mode on a failure the list knows about' do
      listed = known + ['spec/b_spec.rb :: B new failure']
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

  it 'prints the counts and each changed example' do
    text = report.to_markdown
    expect(text).to include('examples: 6, failed: 2, pending: 2')
    expect(text).to include('**failures not on the list: 1**')
    expect(text).to include('- `spec/b_spec.rb :: B new failure`')
    expect(text).to include('- `spec/a_spec.rb :: A fixed since the list was written`')
    expect(text).to include('Windows skips: 1 (limit 0)')
    expect(text).to end_with('Result: pass.')
  end

  it 'runs from a results directory and exits by the verdict' do
    Dir.mktmpdir('windows-full-report') do |directory|
      File.write(File.join(directory, 'examples.jsonl'), rows.map { |example| JSON.generate(example) }.join("\n"))
      File.write(File.join(directory, 'summary.json'), JSON.generate('files' => files))
      list = File.join(directory, 'known.txt')
      File.write(list, "#{known.join("\n")}\n")
      script = File.expand_path('../../.github/scripts/windows_full_suite_report.rb', __dir__)
      env = { 'FULL_SUITE_OUT' => directory, 'WINDOWS_KNOWN_LIST' => list, 'WINDOWS_SKIP_LIMIT' => '1',
              'GITHUB_STEP_SUMMARY' => nil }

      stdout, _stderr, status = Open3.capture3(env.merge('WINDOWS_SUITE_MODE' => 'report'), RbConfig.ruby, script)
      expect(status.exitstatus).to eq(0)
      expect(stdout).to include('failures not on the list: 1')
      expect(File.read(File.join(directory, 'failed.txt')).lines.map(&:chomp))
        .to eq(['spec/a_spec.rb :: A known failure', 'spec/b_spec.rb :: B new failure'])

      _stdout, _stderr, status = Open3.capture3(env.merge('WINDOWS_SUITE_MODE' => 'ratchet'), RbConfig.ruby, script)
      expect(status.exitstatus).to eq(1)
    end
  end
end
