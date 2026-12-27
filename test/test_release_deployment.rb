# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'stringio'
require 'timeout'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__) unless defined?(ROOT)
$LOAD_PATH.unshift(File.join(ROOT, 'lib')) unless $LOAD_PATH.include?(File.join(ROOT, 'lib'))

require 'mitsubachi_infra/command_runner'
require 'mitsubachi_infra/configuration'
require 'mitsubachi_infra/deployment/database_backup'
require 'mitsubachi_infra/deployment/diagnostics'
require 'mitsubachi_infra/deployment/maintenance'
require 'mitsubachi_infra/deployment/migration'
require 'mitsubachi_infra/deployment/release'
require 'mitsubachi_infra/deployment/smoke_tester'
require 'mitsubachi_infra/health_check'
require 'mitsubachi_infra/lock'
require 'mitsubachi_infra/nginx'

class ReleaseDeploymentTest < Minitest::Test
  class Runner
    attr_accessor :dry_run
    attr_reader :commands, :deploy_commands

    def initialize(dry_run: false, failures: {})
      @dry_run = dry_run
      @commands = []
      @deploy_commands = []
      @failures = failures
    end

    def run(*command, **_options)
      argv = command.flatten.map(&:to_s)
      @commands << argv
      raise MitsubachiInfra::Error, @failures[argv.first] if @failures.key?(argv.first)

      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    def deploy(*command, **options)
      @deploy_commands << command.flatten.map(&:to_s)
      run(*command, **options)
    end
  end

  class Preflight
    attr_reader :calls

    def initialize
      @calls = []
    end

    def check!(**options)
      @calls << options
      true
    end
  end

  class Backup
    attr_reader :calls

    def initialize(error: nil)
      @error = error
      @calls = []
    end

    def create!(directory)
      @calls << directory
      raise @error if @error

      { path: File.join(directory, 'database.dump'), sha256: 'abc', verified: true }
    end
  end

  class AudioWorker
    attr_reader :calls

    def initialize(fail_at: nil, active: false, reused: false, schema_changed: false, stale: nil)
      @fail_at = fail_at
      @active = active
      @prepared = MitsubachiInfra::Deployment::PreparedRelease.new(
        path: '/unused', revision: 'go-sha', rebuild_reason: ('changed: tree' unless reused), schema_changed: schema_changed
      )
      @stale = stale
      @calls = []
    end

    def active? = @active
    def validate!(**) = record(:validate)
    def prepare(**) = (record(:prepare); @prepared)
    def environment_changed?(_path) = false
    def discard(_release_id) = nil

    def restart_reasons(backend_reason:, worker_reason:, **)
      { internal: backend_reason, worker: backend_reason || worker_reason || @stale }
    end

    def migrate(*) = record(:migrate)
    def activate(*) = (record(:activate); [proc { record(:restore) }, '/old-go'])
    def restart(internal: true) = record(internal ? :restart : :restart_worker_only)
    def recover(path, was_active:) = record([:recover, path, was_active])
    def enable = record(:enable)
    def cleanup(*) = record(:cleanup)

    def record(step)
      @calls << step
      raise MitsubachiInfra::Error, "#{step} failed" if @fail_at == step
    end
  end

  class Host
    attr_reader :applied

    def initialize(changed_units: [])
      @changed_units = changed_units
    end

    def prepare_audio; end
    def changed_units(**) = @changed_units
    def apply(**options) = (@applied = options; false)
  end

  class Migration
    attr_reader :calls

    def initialize(fail_at: nil, pending: %w[primary])
      @fail_at = fail_at
      @pending = pending
      @calls = []
    end

    def pending(release:) = @pending

    def snapshot!(release:, output:)
      call(:snapshot)
      File.write(output, JSON.generate(count: 1))
    end

    def migrate!(release:)
      call(:migrate)
    end

    def verify!(release:, output:)
      call(:verify)
      File.write(output, JSON.generate(valid: true, unmigrated_count: 0, duplicate_count: 0, mismatch_count: 0))
      { 'valid' => true }
    end

    def prepare_smoke_credentials!(release:, output:, task:)
      call(:prepare_smoke_credentials)
      File.write(output, JSON.generate(users: { member: { token: 'secret' } }))
      { 'users' => { 'member' => { 'token' => 'secret' } } }
    end

    private

    def call(name)
      @calls << name
      raise MitsubachiInfra::Error, "#{name} failed" if @fail_at == name

      true
    end
  end

  class Health
    Result = Struct.new(:values) do
      def to_h
        values
      end
    end

    attr_reader :calls

    def initialize(fail: false)
      @fail = fail
      @calls = []
    end

    def check!(*args, **options)
      @calls << [args, options]
      raise MitsubachiInfra::Error, 'health failed' if @fail

      Result.new({ succeeded: true, attempts: 2, elapsed_seconds: 0.1, status: 200 })
    end
  end

  class Smoke
    def initialize(fail: false)
      @fail = fail
    end

    def run!(release_id:, output:, **_options)
      raise MitsubachiInfra::Error, 'smoke failed' if @fail

      File.write(output, JSON.generate(succeeded: true))
      { 'succeeded' => true }
    end
  end

  class Diagnostics
    attr_reader :calls

    def initialize
      @calls = []
    end

    def capture(path)
      @calls << path
      FileUtils.mkdir_p(path)
      File.write(File.join(path, 'diagnostic.txt'), 'captured')
    end
  end

  class TestRelease < MitsubachiInfra::Deployment::Release
    attr_accessor :fail_frontend_switch, :reuse_backend, :reuse_frontend, :during_prepare

    private

    def prepare_backend(release_id, _ref)
      during_prepare&.call(:backend)
      prepared(backend_root, release_id, 'a' * 40, reuse_backend)
    end

    def prepare_frontend(release_id, _ref)
      during_prepare&.call(:frontend)
      prepared(frontend_root, release_id, 'b' * 40, reuse_frontend)
    end

    def prepared(root, release_id, revision, reuse)
      path = reuse ? current_release(root) : File.join(root, 'releases', release_id)
      FileUtils.mkdir_p(path)
      MitsubachiInfra::Deployment::PreparedRelease.new(path: path, revision: revision,
                                                       rebuild_reason: ('changed: tree' unless reuse))
    end

    def frontend_manager
      return super unless fail_frontend_switch

      @failing_frontend_manager ||= Object.new.tap do |manager|
        manager.define_singleton_method(:activate) { |_path| raise MitsubachiInfra::Error, 'frontend switch failed' }
      end
    end
  end

  def setup
    @root = Dir.mktmpdir
    @backend = File.join(@root, 'backend')
    @frontend = File.join(@root, 'frontend')
    @backup_root = File.join(@root, 'backups')
    @maintenance_path = File.join(@root, 'maintenance.enabled')
    @update_marker = File.join(@root, 'run', 'update')
    [@backend, @frontend].each do |root|
      old = File.join(root, 'releases', 'old')
      FileUtils.mkdir_p(old)
      FileUtils.ln_s(old, File.join(root, 'current'))
    end
    credentials = File.join(@root, 'credentials')
    manifest = File.join(@root, 'removed.yml')
    File.write(credentials, '')
    File.chmod(0o600, credentials)
    File.write(manifest, "--- {}\n")
    @config = MitsubachiInfra::Configuration.new('/missing', data: {
      'deployment_mode' => 'lan', 'server_ip' => '192.168.1.50',
      'paths' => { 'rails_root' => @backend, 'frontend_root' => @frontend,
                   'rails_env' => File.join(@root, 'rails.env'), 'frontend_env' => File.join(@root, 'frontend.env'),
                   'server_id' => File.join(@root, 'server-id') },
      'release' => { 'backup_root' => @backup_root, 'maintenance_flag' => @maintenance_path,
                     'update_marker' => @update_marker,
                     'smoke_test' => { 'credentials_file' => credentials, 'removed_manifest' => manifest,
                                       'command' => ['smoke'], 'timeout_seconds' => 10 } }
    })
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  def build_release(backup: Backup.new, migration: Migration.new, health: Health.new, smoke: Smoke.new,
                    diagnostics: Diagnostics.new, dry_run: false, audio: nil, host: nil, fresh: false,
                    runner: Runner.new(dry_run: dry_run), audio_jobs: nil)
    maintenance = MitsubachiInfra::Deployment::Maintenance.new(path: @maintenance_path, runner: runner,
                                                               update_marker: @update_marker, logger: StringIO.new)
    state = Object.new
    state.define_singleton_method(:restart_reason) { |unit, files:| "#{unit} is stale" if files.any? && !fresh }
    release = TestRelease.new(config: @config, runner: runner, logger: StringIO.new, preflight: Preflight.new,
                              database_backup: backup, migration: migration, health: health,
                              smoke_tester: smoke, diagnostics: diagnostics, maintenance: maintenance,
                              lock: proc { |&block| block.call }, audio_worker: audio, host_configuration: host,
                              service_state: state, audio_jobs: audio_jobs)
    [release, runner]
  end

  def test_go_build_failure_stops_before_any_schema_or_release_change
    audio = AudioWorker.new(fail_at: :prepare)
    migration = Migration.new
    release, = build_release(audio: audio, host: Host.new, migration: migration)
    assert_raises(MitsubachiInfra::Error) do
      release.deploy(backend_ref: 'backend-ref', frontend_ref: 'frontend-ref', go_ref: 'go-ref')
    end
    assert_equal %i[validate prepare], audio.calls
    assert_empty migration.calls
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'go_prepare', report.fetch('failed_step')
  end

  def test_go_migration_failure_preserves_running_binaries
    audio = AudioWorker.new(fail_at: :migrate)
    release, = build_release(audio: audio, host: Host.new)
    assert_raises(MitsubachiInfra::Error) do
      release.deploy(backend_ref: 'backend-ref', frontend_ref: 'frontend-ref', go_ref: 'go-ref')
    end
    assert_equal %i[validate prepare migrate], audio.calls
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'go_migration', report.fetch('failed_step')
  end

  def test_failed_go_restart_rolls_back_all_applications
    audio = AudioWorker.new(fail_at: :restart)
    release, = build_release(audio: audio, host: Host.new)
    assert_raises(MitsubachiInfra::Error) do
      release.deploy(backend_ref: 'backend-ref', frontend_ref: 'frontend-ref', go_ref: 'go-ref')
    end
    assert_equal [:validate, :prepare, :migrate, :activate, :restart, :restore, [:recover, '/old-go', false]],
                 audio.calls
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    assert_equal 'succeeded', report.fetch('application_rollback')
  end

  def deploy(release)
    release.deploy(backend_ref: 'backend-ref', frontend_ref: 'frontend-ref')
  end

  def report
    path = Dir.glob(File.join(@backup_root, '*', 'release.json')).first
    JSON.parse(File.read(path))
  end

  def test_メンテナンスの有効化と無効化は冪等である
    runner = Runner.new
    maintenance = MitsubachiInfra::Deployment::Maintenance.new(path: @maintenance_path, runner: runner,
                                                               logger: StringIO.new)
    2.times { maintenance.enable }
    assert maintenance.enabled?
    2.times { maintenance.disable }
    refute maintenance.enabled?
  end

  def test_バックアップ失敗時はmigrationを実行せず安全にメンテナンスを解除する
    migration = Migration.new
    release, = build_release(backup: Backup.new(error: MitsubachiInfra::Error.new('backup failed')),
                             migration: migration)
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    # 件数の記録は読み取りだけなので、バックアップと同時に動いてよい。
    assert_empty migration.calls - [:snapshot]
    refute File.exist?(@maintenance_path)
    assert_equal 'database_backup', report.fetch('failed_step')
  end

  def test_migration失敗時はcurrentを維持してメンテナンスも維持する
    release, = build_release(migration: Migration.new(fail_at: :migrate))
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    assert File.exist?(@maintenance_path)
    assert_equal 'database_migration', report.fetch('failed_step')
  end

  def test_migration検証失敗時はcurrentを切り替えない
    release, = build_release(migration: Migration.new(fail_at: :verify))
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert File.exist?(@maintenance_path)
  end

  def test_health失敗時は診断を保存して両方のsymlinkを切り戻す
    diagnostics = Diagnostics.new
    release, = build_release(health: Health.new(fail: true), diagnostics: diagnostics)
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    assert File.exist?(@maintenance_path)
    refute_empty diagnostics.calls
  end

  def test_frontend切り替え失敗時はbackendも元に戻す
    release, = build_release
    release.fail_frontend_switch = true
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'release_switch', report.fetch('failed_step')
  end

  def test_smoke失敗時はメンテナンスを維持して切り戻す
    health = Health.new
    release, = build_release(smoke: Smoke.new(fail: true), health: health)
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert File.exist?(@maintenance_path)
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal({ status: ['ready'] }, health.calls.first.last.fetch(:expected_json))
    assert_equal({ status: %w[ready ok] }, health.calls.last.last.fetch(:expected_json))
  end

  def test_smoke認証情報生成失敗時は切り替えずメンテナンスを維持する
    migration = Migration.new(fail_at: :prepare_smoke_credentials)
    release, = build_release(migration: migration)

    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    assert_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    assert File.exist?(@maintenance_path)
    assert_equal 'smoke_credentials', report.fetch('failed_step')
  end

  def test_全工程成功時だけメンテナンスを解除しDBのdownやrestoreを実行しない
    migration = Migration.new
    health = Health.new
    release, runner = build_release(migration: migration, health: health)
    result = deploy(release)
    refute File.exist?(@maintenance_path)
    assert_equal 'succeeded', result.fetch(:status)
    text = runner.commands.flatten.join(' ')
    refute_match(/db:rollback|db:migrate:down|pg_restore/, text)
    assert_includes migration.calls, :prepare_smoke_credentials
    refute File.exist?(File.join(@backup_root, result.fetch(:release_id), '.smoke-test-credentials.json'))
    assert_equal({ status: ['ready'] }, health.calls.fetch(0).last.fetch(:expected_json))
  end

  def test_dry_runではリリースの副作用が発生しない
    release, runner = build_release(dry_run: true)
    result = deploy(release)
    assert_equal 'dry_run', result.fetch(:status)
    refute File.exist?(@maintenance_path)
    assert_empty Dir.glob(File.join(@backup_root, '*'))
    assert_empty runner.commands
  end

  def test_準備は停止前に並列で終え停止中はDBと切り替えに限る
    states = Queue.new
    both = Queue.new
    release, = build_release
    release.during_prepare = lambda do |name|
      both << name
      # 両方が同時に動いていなければ、ここで時間切れになる。
      Timeout.timeout(5) { sleep 0.01 until both.size == 2 }
      states << File.exist?(@maintenance_path)
    end
    result = deploy(release)

    assert_equal [false, false], [states.pop, states.pop]
    phases = result.fetch(:steps).group_by { |step| step.fetch(:phase) }.transform_values { |steps| steps.map { |step| step.fetch(:name) } }
    assert_equal %w[backend_prepare change_detection frontend_prepare preflight], phases.fetch('preparation').sort
    assert_equal %w[database_backup database_migration maintenance_disable maintenance_enable migration_verification
                    nginx_reload pre_migration_snapshot readiness_health_check release_switch service_restart
                    smoke_credentials smoke_test], phases.fetch('maintenance').sort
  end

  def test_準備に失敗したら停止せず使わないリリースを消す
    backup = Backup.new
    release, runner = build_release(backup: backup)
    release.during_prepare = ->(name) { raise MitsubachiInfra::Error, 'build failed' if name == :frontend }
    assert_raises(MitsubachiInfra::Error) { deploy(release) }

    assert_equal 'frontend_prepare', report.fetch('failed_step')
    assert_empty report.fetch('maintenance')
    assert_empty backup.calls
    assert_empty runner.commands.select { |command| command.first == 'systemctl' }
    [@backend, @frontend].each { |root| assert_equal %w[old], Dir.children(File.join(root, 'releases')) }
  end

  def test_未適用のmigrationがなければバックアップと検証を停止前に終える
    migration = Migration.new(pending: [])
    release, = build_release(migration: migration)
    result = deploy(release)

    assert_equal %i[verify prepare_smoke_credentials], migration.calls
    before = result.fetch(:steps).select { |step| step.fetch(:phase) == 'preparation' }.map { |step| step.fetch(:name) }
    assert_equal %w[migration_verification database_backup smoke_credentials], before.last(3)
    skipped = result.fetch(:skipped_steps).to_h { |step| step.values_at(:name, :reason) }
    assert_equal 'no pending migrations', skipped.fetch('database_migration')
  end

  def test_検証に失敗したリリースはmigrationがなければ停止も切り替えもしない
    release, = build_release(migration: Migration.new(pending: [], fail_at: :verify))
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    refute File.exist?(@maintenance_path)
    assert_empty report.fetch('maintenance').slice('enabled_at')
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
  end

  def test_変更がなければ停止も切り替えも再起動もせず動作確認だけを行う
    release, runner = build_release(migration: Migration.new(pending: []), fresh: true, host: Host.new)
    release.reuse_backend = release.reuse_frontend = true
    result = deploy(release)

    assert_equal 'succeeded', result.fetch(:status)
    refute result.fetch(:maintenance).key?(:enabled_at)
    assert_empty runner.commands.select { |command| %w[systemctl nginx].include?(command.first) }
    names = result.fetch(:completed_steps)
    assert_includes names, 'database_backup'
    assert_includes names, 'smoke_test'
    skipped = result.fetch(:skipped_steps).map { |step| step.fetch(:name) }
    %w[backend_build frontend_build maintenance api_restart worker_restart nginx_reload].each do |name|
      assert_includes skipped, name
    end
  end

  def test_フロントエンドだけの変更ではサービスを再起動しない
    audio = AudioWorker.new(active: true, reused: true)
    release, runner = build_release(migration: Migration.new(pending: []), fresh: true, host: Host.new, audio: audio)
    release.reuse_backend = true
    result = release.deploy(backend_ref: 'b', frontend_ref: 'f', go_ref: 'g')

    assert_equal %i[validate prepare enable], audio.calls
    assert_empty runner.commands.select { |command| command.first == 'systemctl' }
    assert_equal 'old', File.basename(File.realpath(File.join(@backend, 'current')))
    refute_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    assert result.fetch(:maintenance).key?(:elapsed_seconds)
  end

  def test_フロントエンドだけの失敗では動いているサービスに触らず切り戻す
    audio = AudioWorker.new(active: true, reused: true)
    release, runner = build_release(migration: Migration.new(pending: []), fresh: true, host: Host.new, audio: audio,
                                    smoke: Smoke.new(fail: true))
    release.reuse_backend = true
    assert_raises(MitsubachiInfra::Error) { release.deploy(backend_ref: 'b', frontend_ref: 'f', go_ref: 'g') }

    assert_equal 'succeeded', report.fetch('application_rollback')
    assert_equal 'old', File.basename(File.realpath(File.join(@frontend, 'current')))
    refute(runner.commands.any? { |command| command[0, 2] == %w[systemctl restart] })
    assert File.exist?(@maintenance_path)
  end

  def test_リリースが同じでも設定が変わったサービスだけを再起動する
    host = Host.new(changed_units: ['mitsubachi-worker.service'])
    release, runner = build_release(migration: Migration.new(pending: []), fresh: true, host: host)
    release.reuse_backend = release.reuse_frontend = true
    result = deploy(release)

    restarts = runner.commands.select { |command| command[0, 2] == %w[systemctl restart] }
    assert_equal [%w[systemctl restart mitsubachi-worker.service]], restarts
    assert host.applied.fetch(:daemon_reload)
    assert result.fetch(:maintenance).key?(:disabled_at)
  end

  def test_Goだけの変更ではRailsを再起動せずSQLが変わるときだけ停止中にバックアップする
    { false => 'preparation', true => 'maintenance' }.each do |schema_changed, phase|
      audio = AudioWorker.new(active: true, schema_changed: schema_changed)
      jobs = Object.new
      jobs.define_singleton_method(:wait_until_idle) { |_limit| 1 }
      release, runner = build_release(migration: Migration.new(pending: []), fresh: true, host: Host.new, audio: audio,
                                      audio_jobs: jobs)
      release.reuse_backend = release.reuse_frontend = true
      result = release.deploy(backend_ref: 'b', frontend_ref: 'f', go_ref: 'g')

      assert_equal %i[validate prepare migrate activate restart_worker_only enable cleanup], audio.calls
      refute(runner.commands.any? { |command| command[0, 2] == %w[systemctl restart] })
      backup = result.fetch(:steps).find { |step| step.fetch(:name) == 'database_backup' }
      assert_equal phase, backup.fetch(:phase)
      drain = result.fetch(:steps).find { |step| step.fetch(:name) == 'audio_drain' }
      assert_equal 'preparation', drain.fetch(:phase)
      assert_equal({ running_before_restart: 1 }, result.fetch(:audio_jobs))
    end
  end

  def test_運用者のメンテナンスは成功しても失敗しても解除しない
    maintenance = MitsubachiInfra::Deployment::Maintenance.new(path: @maintenance_path, update_marker: @update_marker,
                                                               runner: Runner.new, logger: StringIO.new)
    maintenance.enable
    release, = build_release
    result = deploy(release)
    assert_equal 'maintenance', maintenance.kind
    assert result.fetch(:maintenance).fetch(:kept_existing)
    assert result.fetch(:maintenance).fetch(:still_enabled)

    failing, = build_release(backup: Backup.new(error: MitsubachiInfra::Error.new('backup failed')))
    assert_raises(MitsubachiInfra::Error) { deploy(failing) }
    assert_equal 'maintenance', maintenance.kind
  end

  def test_失敗で残った停止はアップデート中と表示せず次の成功で解除する
    release, = build_release(migration: Migration.new(fail_at: :migrate))
    assert_raises(MitsubachiInfra::Error) { deploy(release) }
    assert File.exist?(@maintenance_path)
    refute File.exist?(@update_marker)

    # 引き継いだ停止は、migration 前の失敗でも解除しない。
    failing, = build_release(backup: Backup.new(error: MitsubachiInfra::Error.new('backup failed')))
    assert_raises(MitsubachiInfra::Error) { deploy(failing) }
    assert File.exist?(@maintenance_path)

    succeeding, = build_release(migration: Migration.new(pending: []), fresh: true, host: Host.new)
    succeeding.reuse_backend = succeeding.reuse_frontend = true
    assert_equal :inherited, deploy(succeeding).fetch(:maintenance).fetch(:origin)
    refute File.exist?(@maintenance_path)
  end

  def test_中断されたらアップデートの表示をやめ記録を残す
    smoke = Object.new
    smoke.define_singleton_method(:run!) { |**_options| raise Interrupt }
    release, = build_release(smoke: smoke)
    assert_raises(Interrupt) { deploy(release) }
    assert File.exist?(@maintenance_path)
    refute File.exist?(@update_marker)
    assert_equal 'interrupted', report.fetch('status')
    assert report.fetch('maintenance').fetch('still_enabled')
  end

  def test_全体と停止の時間と省略の理由をログとレポートに残す
    logger = StringIO.new
    release, = build_release(migration: Migration.new(pending: []))
    release.instance_variable_set(:@logger, logger)
    result = deploy(release)

    assert_operator result.fetch(:elapsed_seconds), :>=, result.fetch(:maintenance).fetch(:elapsed_seconds)
    assert_match(/\[REPORT\] status=succeeded total=[\d.]+s maintenance=[\d.]+s$/, logger.string)
    assert_match(/\[REPORT\] skipped +database_migration +no pending migrations$/, logger.string)
  end

  def test_デプロイロックは多重実行を拒否する
    path = File.join(@root, 'deploy.lock')
    error = nil
    MitsubachiInfra::Lock.with(path) do
      error = assert_raises(MitsubachiInfra::Error) { MitsubachiInfra::Lock.with(path) {} }
    end
    assert_includes error.message, 'another mitsubachi-infra operation'
  end

  def test_廃止routeが200またはredirectを返した場合は失敗する
    manifest = @config.fetch('release').fetch('smoke_test').fetch('removed_manifest')
    File.write(manifest, <<~YAML)
      removed_pages:
        - path: /retired
          expected_status: 404
    YAML
    tester = MitsubachiInfra::Deployment::SmokeTester.new(config: @config, runner: Runner.new,
                                                          logger: StringIO.new)
    [200, 302].each do |status|
      with_http_status(status) do
        assert_raises(MitsubachiInfra::Error) { tester.send(:check_removed!, manifest) }
      end
    end
  end

  def test_health_checkはready_jsonを要求して成功ログを出す
    logger = StringIO.new
    with_http_response(200, '{"status":"starting"}') do
      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::HealthCheck.new(logger: logger)
                                        .check!('http://127.0.0.1:3000/api/health/ready', host: 'api.example.com',
                                                                                         attempts: 1, delay: 0,
                                                                                         expected_json: { status: ['ready'] })
      end
    end
    with_http_response(200, '{"status":"ready"}') do
      result = MitsubachiInfra::HealthCheck.new(logger: logger)
                                           .check!('http://127.0.0.1:3000/api/health/ready', host: 'api.example.com',
                                                                                            attempts: 1, delay: 0,
                                                                                            expected_json: { status: ['ready'] })
      assert result.succeeded
      assert_includes logger.string, '[OK] health check passed'
    end
    with_http_response(200, '{"status":"ok"}') do
      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::HealthCheck.new(logger: logger)
                                        .check!('http://127.0.0.1:3000/api/health/ready', host: 'api.example.com',
                                                                                         attempts: 1, delay: 0,
                                                                                         expected_json: { status: ['ready'] })
      end
    end
  end

  def test_Nginxメンテナンスは通常routeを停止しreadinessを除外する
    rendered = MitsubachiInfra::Nginx.new(config: @config, runner: Runner.new, repo_root: ROOT).render(mode: 'lan')
    assert_includes rendered, "-f #{@maintenance_path}"
    assert_includes rendered, 'return 503'
    assert_includes rendered, 'location = /api/health/ready'
    readiness = rendered[/location = \/api\/health\/ready \{.*?\n    \}/m]
    refute_includes readiness, 'return 503'
  end

  def test_preflightはbundleをdeployユーザー環境で確認する
    runner = Runner.new
    preflight = MitsubachiInfra::Deployment::Preflight.new(config: @config, runner: runner,
                                                           logger: StringIO.new)
    preflight.send(:require_deploy_command!, 'bundle')

    assert_includes runner.deploy_commands, %w[which bundle]
  end

  def test_smoke認証情報の実行用一時ファイルは終了時に削除する
    source = @config.fetch('release').fetch('smoke_test').fetch('credentials_file')
    output = File.join(@root, 'smoke-report.json')
    tester = MitsubachiInfra::Deployment::SmokeTester.new(config: @config, runner: Runner.new,
                                                          logger: StringIO.new)
    temporary = "#{output}.credentials.#{$PROCESS_ID}"
    File.write(source, "MEMBER_PASSWORD=secret\n")

    @config.set('deploy.user', Etc.getpwuid(Process.uid).name)
    runner = tester.instance_variable_get(:@runner)
    runner.define_singleton_method(:deploy) do |*_command, **options|
      path = options.fetch(:env).fetch('CREDENTIALS_FILE')
      raise '一時認証情報が存在しない' unless File.file?(path)
      File.write(options.fetch(:env).fetch('OUTPUT'), JSON.generate(succeeded: true))
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end
    tester.run!(release_id: 'release-id', output: output)

    refute File.exist?(temporary)
    assert File.exist?(source)
  end

  def test_public_smokeは本番ホストのHTTPSとloopback接続先を渡しRails_readinessを分離する
    @config.set('deployment_mode', 'public')
    @config.set('https.frontend_host', 'mitsubachi.shiosalt.com')
    @config.set('https.api_host', 'mitsubachi-api.shiosalt.com')
    @config.set('ports.rails', 3000)
    captured_env = nil
    runner = Runner.new(dry_run: true)
    runner.define_singleton_method(:deploy) do |*_command, **options|
      captured_env = options.fetch(:env)
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end
    tester = MitsubachiInfra::Deployment::SmokeTester.new(config: @config, runner: runner,
                                                          logger: StringIO.new)

    tester.run!(release_id: 'release-id', output: File.join(@root, 'smoke-report.json'))

    assert_equal 'https://mitsubachi.shiosalt.com/', captured_env.fetch('BASE_URL')
    assert_equal 'https://mitsubachi-api.shiosalt.com/', captured_env.fetch('API_BASE_URL')
    assert_equal '127.0.0.1', captured_env.fetch('SMOKE_RESOLVED_ADDRESS')
    assert_equal 'http://127.0.0.1:3000/api/health/ready', captured_env.fetch('RAILS_READINESS_URL')
  end

  private

  def with_http_status(status, &block)
    with_http_response(status, '', &block)
  end

  def with_http_response(status, body)
    response = Struct.new(:code, :body).new(status.to_s, body)
    http = Object.new
    http.define_singleton_method(:request) { |_request| response }
    singleton = Net::HTTP.singleton_class
    singleton.alias_method(:release_original_start, :start)
    Net::HTTP.define_singleton_method(:start) { |_host, _port, **_options, &request_block| request_block.call(http) }
    yield
  ensure
    if singleton&.method_defined?(:release_original_start)
      singleton.alias_method(:start, :release_original_start)
      singleton.remove_method(:release_original_start)
    end
  end
end
