# frozen_string_literal: true

# Runs the whole spec suite in separate RSpec processes and records per-example
# results, for the full-suite Windows job (.github/workflows/windows_full_suite.yaml).
#
# A "unit" is one RSpec process. There are two ways to cut the suite into units:
#
#   file     one unit per spec file (the default). Slow to start, but a hang or
#            a crash names its file, and no file can lean on another. The known
#            failures list was measured this way.
#   grouped  the suite as the Linux job runs it: the process families of
#            spec/support/webui_transition_suites.rb, each cut into one group
#            per worker. A checkout without that file has one family, the
#            whole suite, as one plain parallel_rspec run has. Linux lets
#            parallel_tests cut the groups from a runtime log that changes
#            with every run; here they are cut by line count, so the same
#            checkout always gives the same groups, and the production
#            Windows runtime needs no extra gem.
#
# Either way the plan (seed, units, the files of each unit in order, the worker
# of each group) is written to plan.json before anything runs, and a later run
# can be given that file to run the same units again. One seed is used for
# every process. Each unit has a time limit, so one hang is killed and named
# without stalling the job. A failed example that the list does not know is
# run again alone, by its RSpec ID, as the worker its unit ran as; the first
# failure is kept whatever the second run says.
#
# A run of a stored plan never writes into a folder that holds results: it
# takes a new folder, replay-1, replay-2 and so on, inside the output
# directory, and says which. The run it replays stays as it was.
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

# The process families are a transition measure and their file goes away
# with it. Without the file the suite is one family.
transition_suites = File.expand_path('../../spec/support/webui_transition_suites.rb', __dir__)
require transition_suites if File.file?(transition_suites)

# Plans, runs and records the suite.
module WindowsFullSuite
  GROUPINGS = %w[file grouped].freeze
  RETRIES = %w[new all none].freeze
  WINDOWS = RbConfig::CONFIG['host_os'].match?(/mswin|mingw|cygwin/)
  BACKTRACE_LINES = 12
  ONE_FAMILY = :suite
  RESULT_FOLDERS = %w[json log retry].freeze
  RESULT_FILES = %w[plan.json examples.jsonl summary.json replay.txt report.md failed.txt failed_ids.txt].freeze

  module_function

  # @param root [String] the checkout
  # @return [Array<String>] every spec file, as the Linux job finds them
  def discover(root = '.')
    Dir.glob(WindowsFullSuiteReport::SPEC_GLOB, base: root).reject { |path| path.include?('node_modules') }.sort
  end

  # @param files [Array<String>] spec files, repository-relative
  # @return [Hash{Symbol => Array<String>}] the files of each process family
  def families(files)
    return { ONE_FAMILY => files } unless defined?(::WebUITransitionSuites)

    ::WebUITransitionSuites.partition(files)
  end

  # Cuts the suite into units.
  # @param files [Array<String>] spec files, repository-relative
  # @param grouping [String] one of GROUPINGS
  # @param workers [Integer] groups per family when grouped
  # @param root [String] the checkout, read for line counts when grouped
  # @return [Array<Hash>] units: 'unit' name, 'family', 'files' in order, and 'worker' for a group
  def units_for(files, grouping:, workers:, root: '.')
    raise ArgumentError, "unknown grouping #{grouping.inspect}" unless GROUPINGS.include?(grouping)

    families = families(files)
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

  # PowerShell, the shell of the Windows runners: a variable is set with
  # $env:NAME="value", and double quotes keep the brackets of an RSpec ID.
  # @param vars [Hash] environment variables
  # @return [String] the PowerShell commands that set them
  def set_env(vars)
    vars.map { |name, value| "$env:#{name}=\"#{value}\"; " }.join
  end

  # A one-file unit gets the RSpec command itself. A group has too many files
  # for a command line anyone would type, so it is named in the stored plan;
  # that run takes a new folder beside the stored plan's results.
  # @param unit [Hash] a unit record with its worker
  # @param plan [Hash]
  # @param plan_path [String] where this run's plan.json is
  # @return [String] a PowerShell line that runs the unit again as the same worker
  def replay_line(unit, plan, plan_path)
    worker = worker_env(unit['worker'].to_i, plan['workers'])
    return "#{set_env(worker)}ruby -S rspec --seed #{plan['seed']} #{unit['files'].first}" if unit['files'].size == 1

    stored = plan_path.tr('\\', '/')
    replay = { 'FULL_SUITE_PLAN' => stored, 'FULL_SUITE_UNITS' => unit['unit'], 'FULL_SUITE_OUT' => File.dirname(stored) }
    "#{set_env(replay)}ruby .github/scripts/windows_full_suite.rb"
  end

  # @param row [Hash] an example row
  # @param plan [Hash]
  # @param worker [Integer] the worker of the unit the example ran in
  # @return [String] a PowerShell line that runs the example again alone as that worker
  def replay_example(row, plan, worker)
    "#{set_env(worker_env(worker, plan['workers']))}ruby -S rspec \"#{row['id']}\" --seed #{plan['seed']}"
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

  # Runs units at once, up to the worker count. A unit that has a worker (a
  # group, or any unit of a stored plan) runs on that worker's thread, so no
  # two units are the same worker at once. A one-file unit of a new plan
  # takes the slot of the thread that picks it, and the record keeps it.
  def run_wave(units, plan, out_dir, limits, root, io)
    free = Queue.new
    pinned = Hash.new { |hash, worker| hash[worker] = Queue.new }
    units.each { |unit| unit['worker'] ? pinned[unit['worker']] << unit : free << unit }
    slots = (pinned.keys + (0...[plan['workers'], free.size].min).to_a).uniq.sort
    queues = slots.to_h { |slot| [slot, pinned[slot]] }
    done = Queue.new
    lock = Mutex.new
    slots.map do |slot|
      Thread.new do
        while (unit = next_unit(queues[slot], free))
          record = run_unit(unit, slot, plan, out_dir, limits, root)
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

  def next_unit(*queues)
    queues.each do |queue|
      return queue.pop(true)
    rescue ThreadError
      next
    end
    nil
  end

  # Runs the failures chosen by `which` again, each alone and as the worker
  # its unit ran as, and notes the outcome on the row under 'r'. The row's
  # own status is never changed.
  # @param workers [Hash{String => Integer}] the worker of each unit, by name
  def retry_failures(rows, which:, limit:, known:, plan:, workers:, out_dir:, seconds:, root:, io:)
    return 0 if which == 'none'

    chosen = rows.select { |row| row['s'] == 'failed' && (which == 'all' || !known.include?(WindowsFullSuiteReport.key(row))) }
    chosen.first(limit).each_with_index do |row, index|
      json_path = File.expand_path(File.join(out_dir, 'retry', format('%04d.json', index)))
      log_path = File.expand_path(File.join(out_dir, 'retry', format('%04d.log', index)))
      worker = workers.fetch(row['u'], 0)
      exit_status, timed_out, = spawn_rspec(worker_env(worker, plan['workers']), [row['id']], plan['seed'], json_path,
                                            log_path, seconds, root)
      row['r'] = retry_outcome(row, json_path, exit_status, timed_out)
                 .merge('json' => format('retry/%04d.json', index), 'worker' => worker)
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
    out_dir = File.dirname(path).tr('\\', '/')
    workers = records.to_h { |record| [record['unit'], record['worker']] }
    lines = ["# Seed #{plan['seed']}, grouping #{plan['grouping']}. Results: #{out_dir}",
             '# Each line below that does not start with # is one PowerShell command, to paste at the',
             '# root of the checkout. It sets the worker the unit ran as; the variables stay set in',
             '# that window. A line that runs the stored plan writes to a new folder, replay-1,',
             "# replay-2 and so on, inside #{out_dir}, and never to the results it replays. To run",
             '# other units of the plan, set FULL_SUITE_UNITS to their names, separated by commas.', '']
    records.reject { |record| flag_for(record) == 'ok' }.each do |record|
      label = record['files'].size == 1 ? record['files'].first : "#{record['files'].size} files"
      lines << "# unit #{record['unit']} (#{label}), #{flag_for(record)}"
      lines << replay_line(record, plan, File.join(out_dir, 'plan.json'))
    end
    lines << ''
    rows.select { |row| row['s'] == 'failed' }.each { |row| lines << replay_example(row, plan, workers.fetch(row['u'], 0)) }
    File.write(path, "#{lines.join("\n")}\n")
    lines
  end

  def holds_results?(dir)
    (RESULT_FILES + RESULT_FOLDERS).any? { |name| File.exist?(File.join(dir, name)) }
  end

  # Where this run writes. A run of a stored plan is a second look at part of
  # an earlier run, and must not replace that run's plan, rows, logs or
  # report: if the output directory holds any results, it gets a new folder
  # inside it. A new plan clears what an earlier run left there.
  # @param wanted [String] the output directory asked for
  # @param replay [Boolean] whether a stored plan is being run
  # @return [String] the directory to write to
  def output_dir(wanted, replay)
    if replay && holds_results?(wanted)
      number = 1
      number += 1 while File.exist?(File.join(wanted, "replay-#{number}"))
      wanted = File.join(wanted, "replay-#{number}")
    elsif !replay
      RESULT_FILES.each { |name| FileUtils.rm_f(File.join(wanted, name)) }
      RESULT_FOLDERS.each { |name| FileUtils.rm_rf(File.join(wanted, name)) }
    end
    RESULT_FOLDERS.each { |name| FileUtils.mkdir_p(File.join(wanted, name)) }
    wanted
  end

  # plan.json with the run's facts, and each unit with the worker it ran as
  # once that is known, so a later run of this plan repeats the assignment.
  def write_plan(out_dir, plan, info, records = [])
    workers = records.to_h { |record| [record['unit'], record['worker']] }
    units = plan['units'].map { |unit| workers[unit['unit']] ? unit.merge('worker' => workers[unit['unit']]) : unit }
    File.write(File.join(out_dir, 'plan.json'), JSON.pretty_generate(plan.merge('units' => units, 'run' => info)))
  end

  # @param env [Hash] the environment (see the top of this file)
  # @param root [String] the checkout
  # @param io [IO] progress goes here
  # @return [Hash] what summary.json holds
  def run(env = ENV, root: '.', io: $stdout)
    wanted = env.fetch('FULL_SUITE_OUT', 'tmp/windows-full')
    limits = { file: Integer(env.fetch('FULL_SUITE_FILE_SECONDS', '300')),
               group: Integer(env.fetch('FULL_SUITE_GROUP_SECONDS', '1500')) }
    which = env.fetch('FULL_SUITE_RETRY', 'new')
    raise ArgumentError, "unknown FULL_SUITE_RETRY #{which.inspect}" unless RETRIES.include?(which)

    plan = build_plan(env, root: root)
    out_dir = output_dir(wanted, plan.key?('replay_of'))
    info = run_info(plan, env, root, limits).merge('out' => out_dir.tr('\\', '/'))
    write_plan(out_dir, plan, info)
    io.puts "A run of the stored plan #{plan['replay_of']}. Results go to #{out_dir}, a folder of its own." if plan['replay_of']
    io.puts "Seed #{plan['seed']}, grouping #{plan['grouping']}, #{plan['units'].size} units, #{plan['workers']} workers"

    waves = plan['grouping'] == 'grouped' ? plan['units'].group_by { |unit| unit['family'] }.values : [plan['units']]
    records = waves.flat_map { |units| run_wave(units, plan, out_dir, limits, root, io) }
    rows = records.flat_map { |record| record.delete('rows') }
    write_plan(out_dir, plan, info, records)

    list_path = File.join(root, env.fetch('WINDOWS_KNOWN_LIST', 'spec/support/windows_known_failures.txt'))
    known = File.file?(list_path) ? WindowsFullSuiteReport.parse_list(File.read(list_path, encoding: 'UTF-8')) : []
    info['retries_left_out'] = retry_failures(rows, which: which, limit: Integer(env.fetch('FULL_SUITE_RETRY_LIMIT', '25')),
                                                    known: known, plan: plan, out_dir: out_dir, seconds: limits[:file],
                                                    workers: records.to_h { |record| [record['unit'], record['worker']] },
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
