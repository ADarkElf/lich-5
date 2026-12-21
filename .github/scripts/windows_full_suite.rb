# frozen_string_literal: true

# Runs the whole spec suite in separate RSpec processes and records per-example
# results, for the full-suite Windows job (.github/workflows/windows_full_suite.yaml).
#
# A "unit" is one RSpec process. There are two ways to cut the suite into units:
#
#   file     one unit per spec file (the default). Slow to start, but a hang or
#            a crash names its file, and no file can lean on another. The known
#            failures list was measured this way.
#   grouped  the suite as the Linux job runs it: the four process families of
#            spec/support/webui_transition_suites.rb, each cut into one group
#            per worker. Linux lets parallel_tests cut the groups from a runtime
#            log that changes with every run; here they are cut by line count,
#            so the same checkout always gives the same groups, and the
#            production Windows runtime needs no extra gem.
#
# Either way the plan (seed, units, the files of each unit in order, the worker
# of each group) is written to plan.json before anything runs, and a later run
# can be given that file to run the same units again. One seed is used for
# every process. Each unit has a time limit, so one hang is killed and named
# without stalling the job. A failed example that the list does not know is
# run again alone, by its RSpec ID; the first failure is kept whatever the
# second run says.
#
# The verdict belongs to windows_full_suite_report.rb. This script only
# measures and always exits 0.
#
# Environment:
#   FULL_SUITE_OUT            output directory (default tmp/windows-full)
#   FULL_SUITE_GROUPING       file or grouped (default file)
#   FULL_SUITE_SEED           RSpec seed for every process (default: picked at random)
#   FULL_SUITE_WORKERS        units run at once, and groups per family (default 4)
#   FULL_SUITE_FILE_SECONDS   time limit for a one-file unit (default 300)
#   FULL_SUITE_GROUP_SECONDS  time limit for a group (default 1500)
#   FULL_SUITE_RETRY          new, all or none: which failures run again alone (default new)
#   FULL_SUITE_RETRY_LIMIT    most examples run again alone (default 25)
#   WINDOWS_KNOWN_LIST        the list, to tell a new failure (default spec/support/windows_known_failures.txt)
#   FULL_SUITE_PLAN           a plan.json to run again, in place of cutting a new plan
#   FULL_SUITE_UNITS          comma-separated unit names from the plan: a partial run
#   FULL_SUITE_SPECS          comma-separated spec files: a partial run, one unit per file

require 'json'
require 'fileutils'
require 'rbconfig'
require_relative 'windows_full_suite_report'
require_relative '../../spec/support/webui_transition_suites'

# Plans, runs and records the suite.
module WindowsFullSuite
  GROUPINGS = %w[file grouped].freeze
  RETRIES = %w[new all none].freeze
  WINDOWS = RbConfig::CONFIG['host_os'].match?(/mswin|mingw|cygwin/)
  BACKTRACE_LINES = 12

  module_function

  # @param root [String] the checkout
  # @return [Array<String>] every spec file, as the Linux job finds them
  def discover(root = '.')
    Dir.glob(WindowsFullSuiteReport::SPEC_GLOB, base: root).reject { |path| path.include?('node_modules') }.sort
  end

  # Cuts the suite into units.
  # @param files [Array<String>] spec files, repository-relative
  # @param grouping [String] one of GROUPINGS
  # @param workers [Integer] groups per family when grouped
  # @param root [String] the checkout, read for line counts when grouped
  # @return [Array<Hash>] units: 'unit' name, 'family', 'files' in order, and 'worker' for a group
  def units_for(files, grouping:, workers:, root: '.')
    raise ArgumentError, "unknown grouping #{grouping.inspect}" unless GROUPINGS.include?(grouping)

    families = WebUITransitionSuites.partition(files)
    if grouping == 'file'
      family_of = families.flat_map { |family, members| members.map { |path| [path, family.to_s] } }.to_h
      return files.each_with_index.map do |path, index|
        { 'unit' => format('%04d', index), 'family' => family_of[path], 'files' => [path] }
      end
    end

    families.flat_map do |family, members|
      balance(members, workers, root).each_with_index.filter_map do |group, worker|
        { 'unit' => "#{family}-#{worker + 1}", 'family' => family.to_s, 'worker' => worker, 'files' => group } unless group.empty?
      end
    end
  end

  # Largest file first, each into the lightest group so far. Weight is the
  # line count, which a checkout with CRLF line ends does not change.
  # @param files [Array<String>]
  # @param count [Integer] groups to make
  # @param root [String]
  # @return [Array<Array<String>>] the groups, each sorted by path
  def balance(files, count, root)
    weights = files.to_h { |path| [path, File.binread(File.join(root, path)).count("\n") + 1] }
    groups = Array.new(count) { [] }
    totals = Array.new(count, 0)
    files.sort_by { |path| [-weights[path], path] }.each do |path|
      lightest = totals.each_with_index.min.last
      groups[lightest] << path
      totals[lightest] += weights[path]
    end
    groups.map(&:sort)
  end

  # @param env [Hash] the environment
  # @param root [String] the checkout
  # @return [Hash] the plan: 'seed', 'grouping', 'workers', 'units', and 'partial' with its reason
  def build_plan(env, root: '.')
    stored = env['FULL_SUITE_PLAN'].to_s.strip
    plan = stored.empty? ? new_plan(env, root) : JSON.parse(File.read(stored, encoding: 'UTF-8')).merge('replay_of' => stored)
    wanted = env['FULL_SUITE_UNITS'].to_s.split(',').map(&:strip).reject(&:empty?)
    return plan if wanted.empty?

    unknown = wanted - plan['units'].map { |unit| unit['unit'] }
    raise ArgumentError, "the plan has no unit named #{unknown.join(', ')}" unless unknown.empty?

    plan.merge('units' => plan['units'].select { |unit| wanted.include?(unit['unit']) },
               'partial' => true, 'partial_reason' => "units #{wanted.join(', ')} of #{plan['units'].size}")
  end

  def new_plan(env, root)
    workers = Integer(env.fetch('FULL_SUITE_WORKERS', '4'))
    seed = Integer(env['FULL_SUITE_SEED'].to_s.strip.empty? ? Random.rand(65_536) : env['FULL_SUITE_SEED'])
    chosen = env['FULL_SUITE_SPECS'].to_s.split(',').map(&:strip).reject(&:empty?)
    grouping = chosen.empty? ? env.fetch('FULL_SUITE_GROUPING', 'file') : 'file'
    files = chosen.empty? ? discover(root) : chosen
    plan = { 'seed' => seed, 'grouping' => grouping, 'workers' => workers,
             'units' => units_for(files, grouping: grouping, workers: workers, root: root) }
    return plan if chosen.empty?

    plan.merge('partial' => true, 'partial_reason' => "FULL_SUITE_SPECS named #{chosen.size} of #{discover(root).size} spec files")
  end

  # @param worker [Integer] worker slot, from 0
  # @param workers [Integer] slots in all
  # @return [Hash] what parallel_tests gives the same worker on Linux
  def worker_env(worker, workers)
    { 'TEST_ENV_NUMBER' => (worker.zero? ? '' : (worker + 1).to_s), 'PARALLEL_TEST_GROUPS' => workers.to_s }
  end

  # @param targets [Array<String>] spec files or one RSpec ID
  # @param seed [Integer]
  # @return [Array<String>] the RSpec command for them
  def command(targets, seed)
    [RbConfig.ruby, '-S', 'rspec', *targets, '--seed', seed.to_s]
  end

  # A one-file unit gets the RSpec command itself. A group has too many files
  # for a command line anyone would type, so it is named in the stored plan.
  # @param unit [Hash] a unit record with its worker
  # @param plan [Hash]
  # @param plan_path [String] where this run's plan.json is
  # @return [String] how to run the unit again by hand
  def replay_line(unit, plan, plan_path)
    env = worker_env(unit['worker'].to_i, plan['workers']).map { |name, value| "#{name}=#{value.inspect}" }.join(' ')
    if unit['files'].size == 1
      "unit #{unit['unit']}: set #{env}, then: ruby -S rspec --seed #{plan['seed']} #{unit['files'].first}"
    else
      "unit #{unit['unit']} (#{unit['files'].size} files, worker #{env}): set FULL_SUITE_PLAN=#{plan_path} " \
        "FULL_SUITE_UNITS=#{unit['unit']}, then: ruby .github/scripts/windows_full_suite.rb"
    end
  end

  # @param row [Hash] an example row
  # @param seed [Integer]
  # @return [String] how to run the example again alone
  def replay_example(row, seed)
    "ruby -S rspec '#{row['id']}' --seed #{seed}"
  end

  def kill_tree(pid)
    if WINDOWS
      system('taskkill', '/T', '/F', '/PID', pid.to_s, out: File::NULL, err: File::NULL)
    else
      Process.kill('KILL', pid)
    end
  rescue StandardError
    nil
  end

  # Runs one RSpec process to its end or to the time limit.
  # @return [Array(Integer, nil), Boolean, Float] exit status, whether it was killed for time, seconds
  def spawn_rspec(env, targets, seed, json_path, log_path, limit, root)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = Process.spawn(env, *command(targets, seed), '--format', 'progress', '--format', 'json', '--out', json_path,
                        out: log_path, err: [:child, :out], chdir: root)
    status = nil
    timed_out = false
    loop do
      _, status = Process.wait2(pid, Process::WNOHANG)
      break if status

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > limit
        timed_out = true
        kill_tree(pid)
        _, status = Process.wait2(pid)
        break
      end
      sleep 0.2
    end
    [status&.exitstatus, timed_out, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)]
  end

  # The file comes from the RSpec ID, which names the spec file the example
  # runs from even when its body sits in a shared example group elsewhere.
  def example_row(unit_name, example)
    id = example['id'].to_s
    row = { 'f' => id[/\A(.+?)\[/, 1].to_s.delete_prefix('./'), 'd' => example['full_description'],
            's' => example['status'], 'l' => example['line_number'], 'id' => id, 'u' => unit_name }
    row['p'] = example['pending_message'].to_s[0, 200] if example['status'] == 'pending'
    exception = example['exception']
    if exception
      row['c'] = exception['class']
      row['m'] = exception['message'].to_s.scrub('?')[0, 400]
      row['b'] = Array(exception['backtrace']).first(BACKTRACE_LINES)
    end
    row
  end

  def read_results(record, json_path)
    data = JSON.parse(File.read(json_path, encoding: 'UTF-8'))
    summary = data.fetch('summary')
    record['seed'] = data['seed']
    record['examples'] = Integer(summary.fetch('example_count'))
    record['failures'] = Integer(summary.fetch('failure_count'))
    record['pending'] = Integer(summary.fetch('pending_count'))
    record['load_errors'] = Integer(summary.fetch('errors_outside_of_examples_count'))
    record['rows'] = data.fetch('examples').map { |example| example_row(record['unit'], example) }
    record['json'] = true
  rescue StandardError => e
    record['json_error'] = "#{e.class}: #{e.message}"[0, 200]
  end

  def run_unit(unit, worker, plan, out_dir, limits, root)
    json_path = File.expand_path(File.join(out_dir, 'json', "#{unit['unit']}.json"))
    log_path = File.expand_path(File.join(out_dir, 'log', "#{unit['unit']}.log"))
    limit = unit['files'].size == 1 ? limits.fetch(:file) : limits.fetch(:group)
    exit_status, timed_out, seconds = spawn_rspec(worker_env(worker, plan['workers']), unit['files'], plan['seed'],
                                                  json_path, log_path, limit, root)
    record = unit.merge('worker' => worker, 'exit' => exit_status, 'seconds' => seconds, 'timed_out' => timed_out,
                        'examples' => 0, 'failures' => 0, 'pending' => 0, 'load_errors' => 0, 'json' => false,
                        'seed' => nil, 'rows' => [])
    read_results(record, json_path) if File.file?(json_path)
    record
  end

  def flag_for(record)
    if record['timed_out'] then 'TIMEOUT'
    elsif !record['json'] then 'NOJSON'
    elsif record['load_errors'].positive? then 'LOADERR'
    elsif record['failures'].positive? then 'FAIL'
    elsif record['exit'] != 0 then "EXIT#{record['exit']}"
    else 'ok'
    end
  end

  # Runs units at once, up to the worker count. A group keeps the worker its
  # plan gave it; a one-file unit takes the slot of the thread that picked it.
  def run_wave(units, plan, out_dir, limits, root, io)
    queue = Queue.new
    units.each { |unit| queue << unit }
    done = Queue.new
    lock = Mutex.new
    Array.new([plan['workers'], units.size].min) do |slot|
      Thread.new do
        loop do
          unit = begin
            queue.pop(true)
          rescue ThreadError
            break
          end
          record = run_unit(unit, unit['worker'] || slot, plan, out_dir, limits, root)
          done << record
          lock.synchronize do
            io.puts format('%-7s %5d ex %3d fail %7.1fs  %s', flag_for(record), record['examples'], record['failures'],
                           record['seconds'], record['files'].size == 1 ? record['files'].first : record['unit'])
            io.flush
          end
        end
      end
    end.each(&:join)
    Array.new(done.size) { done.pop }.sort_by { |record| units.index { |unit| unit['unit'] == record['unit'] } }
  end

  # Runs the failures chosen by `which` again, each alone, and notes the
  # outcome on the row under 'r'. The row's own status is never changed.
  def retry_failures(rows, which:, limit:, known:, plan:, out_dir:, seconds:, root:, io:)
    return 0 if which == 'none'

    chosen = rows.select { |row| row['s'] == 'failed' && (which == 'all' || !known.include?(WindowsFullSuiteReport.key(row))) }
    chosen.first(limit).each_with_index do |row, index|
      json_path = File.expand_path(File.join(out_dir, 'retry', format('%04d.json', index)))
      log_path = File.expand_path(File.join(out_dir, 'retry', format('%04d.log', index)))
      exit_status, timed_out, = spawn_rspec(worker_env(0, plan['workers']), [row['id']], plan['seed'], json_path,
                                            log_path, seconds, root)
      row['r'] = retry_outcome(row, json_path, exit_status, timed_out).merge('json' => format('retry/%04d.json', index))
      io.puts "alone   #{row['r']['s']}  #{row['id']}"
    end
    [chosen.size - limit, 0].max
  end

  def retry_outcome(row, json_path, exit_status, timed_out)
    return { 's' => 'timed out' } if timed_out

    example = JSON.parse(File.read(json_path, encoding: 'UTF-8')).fetch('examples').find { |found| found['id'] == row['id'] }
    return { 's' => 'did not run', 'exit' => exit_status } unless example

    outcome = { 's' => example['status'], 'exit' => exit_status }
    outcome['m'] = example['exception']['message'].to_s.scrub('?')[0, 400] if example['exception']
    outcome
  rescue StandardError => e
    { 's' => 'no result', 'exit' => exit_status, 'm' => "#{e.class}: #{e.message}"[0, 200] }
  end

  def revision(env, root)
    sha = env['GITHUB_SHA'].to_s
    return sha unless sha.empty?

    IO.popen(%w[git rev-parse HEAD], chdir: root, err: File::NULL, &:read).to_s.strip
  rescue StandardError
    ''
  end

  def run_info(plan, env, root, limits)
    image = [env['ImageOS'], env['ImageVersion']].compact.join(' ')
    plan.slice('seed', 'grouping', 'workers', 'partial', 'partial_reason', 'replay_of').merge(
      'ruby' => RUBY_DESCRIPTION, 'revision' => revision(env, root), 'image' => (image unless image.empty?),
      'file_limit' => limits[:file], 'group_limit' => limits[:group], 'started' => Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')
    ).compact
  end

  def write_replay(path, records, rows, plan)
    lines = ["# Seed #{plan['seed']}, grouping #{plan['grouping']}. To run stored units again:",
             '#   set FULL_SUITE_PLAN to this run\'s plan.json and FULL_SUITE_UNITS to the unit names,',
             '#   then: ruby .github/scripts/windows_full_suite.rb', '']
    plan_path = File.join(File.dirname(path), 'plan.json')
    records.reject { |record| flag_for(record) == 'ok' }.each { |record| lines << replay_line(record, plan, plan_path) }
    lines << ''
    rows.select { |row| row['s'] == 'failed' }.each { |row| lines << replay_example(row, plan['seed']) }
    File.write(path, "#{lines.join("\n")}\n")
    lines
  end

  # @param env [Hash] the environment (see the top of this file)
  # @param root [String] the checkout
  # @param io [IO] progress goes here
  # @return [Hash] what summary.json holds
  def run(env = ENV, root: '.', io: $stdout)
    out_dir = env.fetch('FULL_SUITE_OUT', 'tmp/windows-full')
    limits = { file: Integer(env.fetch('FULL_SUITE_FILE_SECONDS', '300')),
               group: Integer(env.fetch('FULL_SUITE_GROUP_SECONDS', '1500')) }
    which = env.fetch('FULL_SUITE_RETRY', 'new')
    raise ArgumentError, "unknown FULL_SUITE_RETRY #{which.inspect}" unless RETRIES.include?(which)

    plan = build_plan(env, root: root)
    %w[json log retry].each { |name| FileUtils.mkdir_p(File.join(out_dir, name)) }
    info = run_info(plan, env, root, limits)
    File.write(File.join(out_dir, 'plan.json'), JSON.pretty_generate(plan.merge('run' => info)))
    io.puts "Seed #{plan['seed']}, grouping #{plan['grouping']}, #{plan['units'].size} units, #{plan['workers']} workers"

    waves = plan['grouping'] == 'grouped' ? plan['units'].group_by { |unit| unit['family'] }.values : [plan['units']]
    records = waves.flat_map { |units| run_wave(units, plan, out_dir, limits, root, io) }
    rows = records.flat_map { |record| record.delete('rows') }

    list_path = File.join(root, env.fetch('WINDOWS_KNOWN_LIST', 'spec/support/windows_known_failures.txt'))
    known = File.file?(list_path) ? WindowsFullSuiteReport.parse_list(File.read(list_path, encoding: 'UTF-8')) : []
    info['retries_left_out'] = retry_failures(rows, which: which, limit: Integer(env.fetch('FULL_SUITE_RETRY_LIMIT', '25')),
                                                    known: known, plan: plan, out_dir: out_dir, seconds: limits[:file],
                                                    root: root, io: io)

    File.open(File.join(out_dir, 'examples.jsonl'), 'w') { |file| rows.each { |row| file.puts(JSON.generate(row)) } }
    totals = { 'units' => records.size, 'spec_files' => records.sum { |record| record['files'].size },
               'examples' => records.sum { |record| record['examples'] },
               'failures' => records.sum { |record| record['failures'] },
               'pending' => records.sum { |record| record['pending'] },
               'timed_out_units' => records.count { |record| record['timed_out'] },
               'no_json_units' => records.count { |record| !record['json'] },
               'load_error_units' => records.count { |record| record['load_errors'].positive? } }
    summary = { 'run' => info, 'totals' => totals, 'units' => records }
    File.write(File.join(out_dir, 'summary.json'), JSON.pretty_generate(summary))
    write_replay(File.join(out_dir, 'replay.txt'), records, rows, plan).each { |line| io.puts line }
    summary
  end
end

if $PROGRAM_NAME == __FILE__
  WindowsFullSuite.run
  exit 0
end
