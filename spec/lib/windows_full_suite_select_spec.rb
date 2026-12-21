# frozen_string_literal: true

require 'rspec'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'yaml'
require_relative '../../.github/scripts/windows_full_suite_select'

RSpec.describe WindowsFullSuiteSelect do
  let(:root) { File.expand_path('../..', __dir__) }
  let(:ci) { File.read(File.join(root, described_class::CI_WORKFLOW)) }
  let(:patterns) { described_class.ignores(ci) }

  def decide(*paths)
    described_class.decide(paths, patterns)
  end

  describe 'the ignore set' do
    it 'is the one in the Linux preflight step of ci.yml' do
      expect(patterns).to include('.github/workflows/**', '.github/actions/**', '.gitattributes', '**/*.md', 'README.adoc')
      expect(patterns).not_to include('spec/**', 'Gemfile', 'Gemfile.lock')
    end

    it 'follows ci.yml when a pattern is added there' do
      changed = ci.sub("'.gitignore',", "'.gitignore',\n              'docs/site/**',")
      expect(changed).not_to eq(ci)
      expect(described_class.ignores(changed)).to eq(patterns.dup.insert(patterns.index('.gitignore') + 1, 'docs/site/**'))
    end

    it 'refuses a ci.yml whose preflight step it can no longer read' do
      expect { described_class.ignores(ci.sub('const IGNORES = [', 'const SKIPPED = [')) }.to raise_error(/no IGNORES array/)
      expect { described_class.ignores("const IGNORES = [\n];") }.to raise_error(/IGNORES array in ci.yml is empty/)
    end

    it 'reads the three pattern forms as the preflight step does' do
      expect(described_class.ignored?('.github/workflows/ci.yml', patterns)).to be(true)
      expect(described_class.ignored?('docs/guide/page.md', patterns)).to be(true)
      expect(described_class.ignored?('README.adoc', patterns)).to be(true)
      expect(described_class.ignored?('docs/README.adoc', patterns)).to be(false)
      expect(described_class.ignored?('docs/data/list.yaml', patterns)).to be(false)
    end
  end

  describe 'the decision' do
    it 'skips a change the Linux suite also skips' do
      decision = decide('README.md', '.github/workflows/ci.yml', '.rubocop.yml')
      expect(decision).to include(run: false, paths: [])
      expect(described_class.to_markdown(decision)).to include('No tests were selected', 'all 3 changed files')
    end

    it 'runs for product code, specs and dependencies' do
      expect(decide('lib/lich.rb')[:run]).to be(true)
      expect(decide('README.md', 'spec/lib/lich_spec.rb')).to include(run: true, paths: ['spec/lib/lich_spec.rb'])
      expect(decide('Gemfile.lock')[:run]).to be(true)
    end

    it 'runs for a change to the known-failures list alone' do
      expect(decide('spec/support/windows_known_failures.txt')).to include(run: true)
    end

    it 'runs for a change to the runner scripts alone' do
      %w[windows_full_suite.rb windows_full_suite_report.rb windows_full_suite_select.rb windows_runtime_prepare.ps1].each do |name|
        expect(decide(".github/scripts/#{name}")[:run]).to be(true), name
      end
    end

    it 'runs for its own workflow and for .gitattributes, which the Linux suite ignores' do
      expect(described_class::ALWAYS).to eq(['.github/workflows/windows_full_suite.yaml', '.gitattributes'])
      described_class::ALWAYS.each do |path|
        expect(described_class.ignored?(path, patterns)).to be(true), "#{path} is no longer ignored by ci.yml: drop it from ALWAYS"
        expect(decide('README.md', path)).to include(run: true, paths: [path])
      end
    end

    it 'does not run for another workflow' do
      expect(decide('.github/workflows/windows_webui.yaml')[:run]).to be(false)
    end

    it 'runs when the changed files could not be listed' do
      decision = decide
      expect(decision[:run]).to be(true)
      expect(described_class.to_markdown(decision)).to include('The suite runs', 'could not be listed')
    end
  end

  describe 'as the workflow runs it' do
    let(:script) { File.join(root, '.github/scripts/windows_full_suite_select.rb') }

    def run_script(*paths)
      Dir.mktmpdir('windows-select') do |directory|
        listing = File.join(directory, 'changed.txt')
        File.write(listing, paths.join("\n"))
        output = File.join(directory, 'output.txt')
        summary = File.join(directory, 'summary.md')
        stdout, status = Open3.capture2({ 'GITHUB_OUTPUT' => output, 'GITHUB_STEP_SUMMARY' => summary }, RbConfig.ruby, script,
                                        *(paths.first == :none ? [] : [listing]), chdir: root)
        [status.exitstatus, File.read(output), File.read(summary), stdout]
      end
    end

    it 'writes run=false and a visible summary when no tests were selected' do
      status, output, summary, = run_script('README.md')
      expect(status).to eq(0)
      expect(output).to eq("run=false\n")
      expect(summary).to include('No tests were selected. The Windows suite did not run for this change.')
    end

    it 'writes run=true for a change that needs the suite, and with no listing at all' do
      expect(run_script('lib/lich.rb')[1]).to eq("run=true\n")
      expect(run_script(:none)[1]).to eq("run=true\n")
      expect(run_script('')[1]).to eq("run=true\n")
    end
  end

  describe 'the workflow' do
    let(:workflow) { YAML.safe_load_file(File.join(root, '.github/workflows/windows_full_suite.yaml')) }
    let(:job) { workflow.dig('jobs', 'windows_full_suite') }

    it 'starts on every pull request, so a change that selects nothing is still reported' do
      expect(workflow[true]).to include('pull_request' => nil)
      expect(workflow[true].keys).to contain_exactly('pull_request', 'push', 'workflow_dispatch')
    end

    it 'runs the Windows job only when the selection says so' do
      expect(job.values_at('needs', 'if')).to eq(['select', "needs.select.outputs.run == 'true'"])
      expect(workflow.dig('jobs', 'select', 'outputs', 'run')).to eq('${{ steps.decide.outputs.run }}')
    end

    it 'stays a report: no blocking mode and no schedule' do
      expect(job.dig('env', 'WINDOWS_SUITE_MODE')).to eq('report')
      expect(workflow[true]).not_to have_key('schedule')
    end

    it 'keeps the list where the stable release workflow does not look' do
      release = YAML.safe_load_file(File.join(root, '.github/workflows/release-on-push-stable.yaml'))
      expect(release.dig(true, 'push', 'paths-ignore')).to include('spec/**')
      expect(File).to exist(File.join(root, 'spec/support/windows_known_failures.txt'))
      expect(File).not_to exist(File.join(root, '.github/windows_known_failures.txt'))
      attributes = File.read(File.join(root, '.gitattributes'))
      expect(attributes).to match(%r{^spec/support/windows_known_failures\.txt\s+text eol=lf$})
    end
  end
end
