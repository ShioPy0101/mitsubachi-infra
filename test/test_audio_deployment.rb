# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'stringio'
require 'tmpdir'
require_relative '../lib/mitsubachi_infra/command_runner'
require_relative '../lib/mitsubachi_infra/configuration'
require_relative '../lib/mitsubachi_infra/deployment/audio_jobs'
require_relative '../lib/mitsubachi_infra/deployment/audio_worker'

# git は本物を使い、go だけを出力ファイルを作る代役に置き換える。
class AudioWorkerReuseTest < Minitest::Test
  class LocalRunner < MitsubachiInfra::CommandRunner
    attr_accessor :go_version
    attr_reader :builds

    def deploy(*command, config:, **options)
      return super_run('sh', '-c', "echo #{go_version}", **options) if command == %w[go version]
      return run(*command, **options) unless command.first == 'go'

      @builds = builds.to_i + 1
      output = command[command.index('-o') + 1]
      File.write(output, "#{go_version} #{File.basename(output)}")
      File.chmod(0o755, output)
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    alias super_run run

    # 所有者の変更には root が必要なので省く。
    def run(*command, **options)
      return super('true') if command.first == 'chown'

      command = command.dup
      command.slice!(1, 4) if command.first == 'install' && command[1] == '-o'
      command.slice!(2, 4) if command[0, 3] == %w[install -d -o]
      super(*command, **options)
    end
  end

  def setup
    @dir = Dir.mktmpdir
    @source = File.join(@dir, 'source')
    FileUtils.mkdir_p(@source)
    commit('main.go' => 'package main', 'migrations/1.sql' => 'SELECT 1;')
    @runner = LocalRunner.new(logger: StringIO.new)
    @runner.go_version = 'go1.25.0'
    config = MitsubachiInfra::Configuration.new(data: {
      'server_ip' => '192.168.1.2', 'audio_worker' => { 'repository' => @source }
    })
    @root = File.join(@dir, 'go')
    @env = File.join(@dir, 'audio.env')
    @worker = MitsubachiInfra::Deployment::AudioWorker.new(config: config, runner: @runner, logger: StringIO.new,
                                                           root: @root, env_path: @env)
    File.write(@env, env_content('a'))
    File.chmod(0o600, @env)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_treeとツールと成果物が同じときだけビルドを省略する
    first = prepare('r1')
    assert_equal 'no current release', first.rebuild_reason
    activate(first)

    # コミット SHA が変わっても、中身が同じなら作り直さない。
    commit(message: 'empty')
    reused = prepare('r2')
    assert reused.reused?
    assert_equal File.realpath(first.path), reused.path
    refute_path_exists File.join(@root, 'releases', 'r2')
    assert_equal 2, @runner.builds

    @runner.go_version = 'go1.25.1'
    assert_equal 'changed: go', prepare('r3').rebuild_reason

    @runner.go_version = 'go1.25.0'
    File.write(File.join(first.path, 'audio-worker'), 'broken')
    assert_includes prepare('r4').rebuild_reason, 'binaries differ'
  end

  def test_SQLが変わったときだけschemaの変更とみなす
    activate(prepare('r1'))
    commit('main.go' => 'package main // changed')
    refute prepare('r2').schema_changed
    commit('migrations/2.sql' => 'SELECT 2;')
    assert prepare('r3').schema_changed
  end

  def test_環境ファイルは内容が変わるときだけ変更とみなす
    other = File.join(@dir, 'other.env')
    File.write(other, "# comment\n#{env_content('a')}")
    File.chmod(0o600, other)
    refute @worker.environment_changed?(other)
    File.write(other, env_content('b'))
    assert @worker.environment_changed?(other)
    refute @worker.environment_changed?(nil)
  end

  def test_Goだけの変更ではRailsの内部APIを再起動しない
    activate(prepare('r1'))
    fresh = Object.new
    fresh.define_singleton_method(:restart_reason) { |_unit, files:| files && nil }
    reasons = lambda do |**overrides|
      @worker.restart_reasons(service_state: fresh, backend_files: [], backend_reason: nil, worker_reason: nil,
                              changed_units: [], **overrides)
    end
    assert_equal({ internal: nil, worker: nil }, reasons.call)
    assert_equal({ internal: nil, worker: 'go' }, reasons.call(worker_reason: 'go'))
    assert_equal({ internal: 'rails', worker: 'rails' }, reasons.call(backend_reason: 'rails'))
    unit = MitsubachiInfra::Deployment::AudioWorker::EXPORT_UNIT
    assert_equal({ internal: nil, worker: "#{unit} definition changed" }, reasons.call(changed_units: [unit]))
  end

  private

  def prepare(id) = @worker.prepare(ref: 'main', release_id: id, reuse: true)
  def activate(prepared) = @worker.activate(prepared.path)

  def commit(message: 'change', **files)
    files.each do |path, content|
      target = File.join(@source, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, content)
    end
    git = ['git', '-C', @source, '-c', 'user.name=t', '-c', 'user.email=t@example.com']
    [['init', '-q', '-b', 'main'], ['add', '-A'], ['commit', '-q', '--allow-empty', '-m', message]].each do |arguments|
      _output, status = Open3.capture2e(*git, *arguments)
      raise arguments.join(' ') unless status.success?
    end
  end

  def env_content(token)
    "MITSUBACHI_AI_DATABASE_URL=postgres://u:p@localhost/db\nMITSUBACHI_AI_GATEWAY_URL=https://g.example.com\n" \
      "MITSUBACHI_AI_GATEWAY_TOKEN=#{token * 64}\n"
  end
end

class AudioJobsTest < Minitest::Test
  def test_処理中のジョブがなくなるまで上限つきで待つ
    assert_equal [0, 2], wait(%w[2 1 0], 300)
    assert_equal [1, 2], wait(%w[1 1 1 1], 10)
    assert_equal [1, 0], wait(%w[1], 0)
  end

  def test_件数を確認できなくてもリリースを止めない
    assert_equal [nil, 0], wait([nil], 300)
  end

  private

  # 残った件数と、待った回数を返す。
  def wait(counts, limit)
    sleeps = 0
    runner = Object.new
    runner.define_singleton_method(:run) do |*_command, **_options|
      value = counts.shift
      MitsubachiInfra::CommandRunner::Result.new(stdout: "#{value}\n", stderr: '', status: value ? 0 : 1)
    end
    rails = Object.new
    rails.define_singleton_method(:env_file_values) { { 'DATABASE_URL' => 'postgres://localhost/db' } }
    jobs = MitsubachiInfra::Deployment::AudioJobs.new(runner: runner, rails_command: rails, logger: StringIO.new,
                                                      sleeper: ->(_seconds) { sleeps += 1 })
    [jobs.wait_until_idle(limit), sleeps]
  end
end
