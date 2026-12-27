# frozen_string_literal: true

require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require_relative '../lib/mitsubachi_infra/command_runner'
require_relative '../lib/mitsubachi_infra/configuration'
require_relative '../lib/mitsubachi_infra/deployment/build_record'
require_relative '../lib/mitsubachi_infra/deployment/host_configuration'
require_relative '../lib/mitsubachi_infra/deployment/migration'
require_relative '../lib/mitsubachi_infra/deployment/service_state'

class ServiceStateTest < Minitest::Test
  UNIT = 'mitsubachi-api.service'

  def setup
    @dir = Dir.mktmpdir
    @env = File.join(@dir, 'rails.env')
    @unit = File.join(@dir, UNIT)
    @current = File.join(@dir, 'current')
    File.write(@env, "A=1\n")
    File.write(@unit, "[Service]\n")
    File.symlink(@dir, @current)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_起動後に設定もリリースも変わっていなければ再起動は不要
    assert_nil reason(started_at: Time.now.to_f + 60)
  end

  def test_起動後に環境ファイルかunitかcurrentが変わっていれば再起動が必要
    started = Time.now.to_f + 5
    [@env, @unit, @current].each do |changed|
      ctimes = ->(path) { path == changed ? started + 10 : started - 10 }
      assert_includes with_ctimes(ctimes) { reason(started_at: started) }, changed
    end
  end

  def test_mtimeを古く戻した置き換えも見逃さない
    File.utime(Time.at(0), Time.at(0), @env)
    assert_includes reason(started_at: Time.now.to_f - 60), @env
  end

  def test_停止中や状態が分からない場合は再起動が必要
    assert_includes reason(started_at: Time.now.to_f + 60, 'ActiveState' => 'failed'), 'not active'
    assert_includes reason(started_at: Time.now.to_f + 60, 'NeedDaemonReload' => 'yes'), 'daemon-reload'
    assert_includes reason(started_at: 0), 'unknown'
    FileUtils.rm_f(@env)
    assert_includes reason(started_at: Time.now.to_f + 60), @env
  end

  private

  def reason(started_at:, **overrides)
    state = { 'ActiveState' => 'active', 'NeedDaemonReload' => 'no', 'FragmentPath' => @unit, 'DropInPaths' => '',
              'ExecMainStartTimestampMonotonic' => (started_at * 1_000_000).to_i }.merge(overrides.transform_keys(&:to_s))
    runner = Object.new
    runner.define_singleton_method(:run) do |*_command, **_options|
      stdout = state.map { |key, value| "#{key}=#{value}\n" }.join
      MitsubachiInfra::CommandRunner::Result.new(stdout: stdout, stderr: '', status: 0)
    end
    MitsubachiInfra::Deployment::ServiceState.new(runner: runner, clock: -> { 0 })
                                             .restart_reason(UNIT, files: [@env, @current])
  end

  # ctime は任意の値に設定できないため、lstat を差し替える。
  def with_ctimes(ctimes)
    original = File.method(:lstat)
    File.define_singleton_method(:lstat) { |path| Struct.new(:ctime).new(Time.at(ctimes.call(path))) }
    yield
  ensure
    File.define_singleton_method(:lstat, original)
  end
end

class BuildRecordTest < Minitest::Test
  Record = MitsubachiInfra::Deployment::BuildRecord

  def test_すべての入力が同じときだけ使い回せる
    Dir.mktmpdir do |release|
      inputs = { tree: 'a' * 40, build_env: { 'VITE_API_BASE_URL' => 'https://api.example.com' }, node: 'v22.1.0' }
      assert_equal 'no current release', Record.rebuild_reason(nil, inputs)
      assert_equal 'current release has no build record', Record.rebuild_reason(release, inputs)

      Record.write(release, inputs)
      assert_nil Record.rebuild_reason(release, inputs)
      # ソースが同じでも、ビルドに渡す設定やツールが変われば作り直す。
      changed = inputs.merge(build_env: { 'VITE_API_BASE_URL' => 'https://other.example.com' }, node: 'v22.2.0')
      assert_equal 'changed: build_env, node', Record.rebuild_reason(release, changed)
      assert_equal 'changed: recipe', Record.rebuild_reason(release, inputs.merge(recipe: 2))
      refute_includes File.read(File.join(release, Record::FILE)), 'api.example.com'
    end
  end

  def test_壊れた記録は使わない
    Dir.mktmpdir do |release|
      File.write(File.join(release, Record::FILE), '{')
      assert_equal 'current release has no build record', Record.rebuild_reason(release, {})
    end
  end
end

class PendingMigrationTest < Minitest::Test
  def test_Railsのログが混ざっても印のある行だけを読む
    assert_equal %w[primary], pending("I, [log]\nMITSUBACHI_PENDING_MIGRATIONS=[\"primary\"]\nI, [log]\n")
    assert_equal [], pending("MITSUBACHI_PENDING_MIGRATIONS=[]\n")
  end

  def test_判定できなければ未適用なしとはみなさず失敗する
    assert_raises(MitsubachiInfra::Error) { pending("I, [log]\n") }
  end

  private

  def pending(stdout)
    rails = Object.new
    rails.define_singleton_method(:runner) do |*_arguments, **_options|
      MitsubachiInfra::CommandRunner::Result.new(stdout: stdout, stderr: '', status: 0)
    end
    MitsubachiInfra::Deployment::Migration.new(rails_command: rails, runner: nil).pending(release: '/release')
  end
end

class HostConfigurationTest < Minitest::Test
  def test_内容が変わるunitだけを示し変更がなければdaemon_reloadを省略できる
    Dir.mktmpdir do |dir|
      commands = []
      runner = Object.new
      runner.define_singleton_method(:dry_run) { false }
      runner.define_singleton_method(:run) { |*command, **_options| commands << command }
      config = MitsubachiInfra::Configuration.new(data: { 'server_ip' => '192.168.1.2' })
      host = MitsubachiInfra::Deployment::HostConfiguration.new(
        config: config, runner: runner, repo_root: File.expand_path('..', __dir__), logger: StringIO.new,
        systemd_root: dir
      )
      units = %w[mitsubachi-api.service mitsubachi-worker.service]
      assert_equal units, host.changed_units(backend: true)
      assert_empty Dir.children(dir)

      host.apply(backend: true)
      assert_empty host.changed_units(backend: true)
      assert_includes commands, %w[systemctl daemon-reload]

      commands.clear
      host.apply(backend: true, daemon_reload: false)
      assert_empty commands
    end
  end
end
