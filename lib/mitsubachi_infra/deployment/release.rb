# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'
require 'time'
require_relative '../errors'
require_relative '../frontend_env'
require_relative '../health_check'
require_relative '../lock'
require_relative '../rails_command'
require_relative '../ruby_runtime'
require_relative 'audio_jobs'
require_relative 'audio_worker'
require_relative 'build_record'
require_relative 'database_backup'
require_relative 'diagnostics'
require_relative 'maintenance'
require_relative 'migration'
require_relative 'preflight'
require_relative 'prepared_release'
require_relative 'release_manager'
require_relative 'release_report'
require_relative 'service_state'
require_relative 'smoke_tester'
require_relative 'step_result'

module MitsubachiInfra
  module Deployment
    # 統合リリース。停止が必要な工程だけをメンテナンス中に行い、それ以外は旧リリースが動いている間に終える。
    class Release
      # ビルド方法を変えたら増やす。ソースが同じでも作り直す。
      BUILD_RECIPE = 1

      def initialize(config:, runner:, logger: $stderr, health: nil, preflight: nil, smoke_tester: nil,
                     maintenance: nil, database_backup: nil, migration: nil, diagnostics: nil, lock: nil,
                     audio_worker: nil, host_configuration: nil, audio_jobs: nil, service_state: nil)
        @config = config
        @runner = runner
        @logger = logger
        @health = health || HealthCheck.new(logger: logger)
        @preflight = preflight || Preflight.new(config: config, runner: runner, logger: logger)
        @smoke_tester = smoke_tester || SmokeTester.new(config: config, runner: runner, logger: logger)
        @rails = RailsCommand.new(config: config, runner: runner)
        @maintenance = maintenance || Maintenance.new(path: release_config.fetch('maintenance_flag'), runner: runner,
                                                      update_marker: release_config.fetch('update_marker'),
                                                      logger: logger)
        @database_backup = database_backup || DatabaseBackup.new(config: config, runner: runner,
                                                                 rails_command: @rails, logger: logger)
        @migration = migration || Migration.new(rails_command: @rails, runner: runner)
        @diagnostics = diagnostics || Diagnostics.new(config: config, runner: runner, logger: logger)
        @lock = lock || proc { |&block| Lock.with(&block) }
        @audio_worker = audio_worker || AudioWorker.new(config: config, runner: runner, logger: logger)
        @host_configuration = host_configuration
        @audio_jobs = audio_jobs || AudioJobs.new(runner: runner, rails_command: @rails, logger: logger)
        @service_state = service_state || ServiceState.new(runner: runner)
        @step_lock = Mutex.new
      end

      def deploy(backend_ref:, frontend_ref:, go_ref: nil, audio_env_file: nil)
        preflight_started = Time.now
        begin
          @preflight.check!(backend_ref: backend_ref, frontend_ref: frontend_ref, dry_run: @runner.dry_run)
          @audio_worker.validate!(ref: go_ref, env_file: audio_env_file) if go_ref
        rescue StandardError => error
          save_preflight_failure(backend_ref, frontend_ref, preflight_started, error) unless @runner.dry_run
          raise
        end
        release_id = generate_release_id
        @logger.puts("[RELEASE] candidate release_id=#{release_id}")
        return dry_run(release_id, backend_ref, frontend_ref, go_ref: go_ref) if @runner.dry_run

        report = ReleaseReport.new(release_id: release_id, root: release_config.fetch('backup_root'),
                                   backend_ref: backend_ref, frontend_ref: frontend_ref,
                                   started_at: preflight_started)
        report.record(StepResult.new(name: 'preflight', phase: 'preparation', succeeded: true,
                                     started_at: preflight_started, completed_at: Time.now))
        @runner.run('install', '-d', '-o', 'root', '-g', @config.fetch('deploy').fetch('user'), '-m', '0770',
                    report.directory)
        begin
          @lock.call do
            execute_locked(report, backend_ref: backend_ref, frontend_ref: frontend_ref,
                           go_ref: go_ref, audio_env_file: audio_env_file)
          end
        rescue StandardError => error
          if report.data[:status] == 'running'
            report.finish(status: 'failed', failed_step: 'deployment_lock', error: error.message,
                          exit_code: error.respond_to?(:status) ? error.status : 1)
          end
          raise
        ensure
          report.summary.each { |line| @logger.puts("[REPORT] #{line}") }
        end
        report.data
      end

      def dry_run(release_id, backend_ref, frontend_ref, go_ref: nil)
        report = ReleaseReport.new(release_id: release_id, root: release_config.fetch('backup_root'),
                                   backend_ref: backend_ref, frontend_ref: frontend_ref, dry_run: true)
        planned_steps(go_ref: go_ref).each { |step| @logger.puts("[DRY-RUN] release step: #{step}") }
        report.finish(status: 'dry_run')
        report.data
      end

      private

      def execute_locked(report, backend_ref:, frontend_ref:, go_ref:, audio_env_file:)
        @phase = 'preparation'
        state = { audio_was_active: @audio_worker.active?, go_ref: go_ref, audio_env_file: audio_env_file }
        begin
          prepare_components(report, state, backend_ref: backend_ref, frontend_ref: frontend_ref)
          run_step(report, 'change_detection') { detect_changes(report, state) }
          prepare_database(report, state)
          if state[:maintenance_reasons].empty?
            skip_step(report, 'maintenance', 'nothing to switch, migrate, or restart')
          else
            enter_maintenance(report, state)
            change_database(report, state)
            switch_releases(report, state)
          end
          configure_host(report, state)
          restart_changed_services(report, state)
          verify_release(report, state)
          leave_maintenance(report, state) if state[:maintenance]
          cleanup_releases(state)
          report.finish(status: 'succeeded', exit_code: 0)
        rescue StandardError => error
          failed_step = @failed_step
          rollback_after_failure(state, report)
          safe_disable_before_migration(state, report)
          discard_candidates(report, state)
          record_migration_failure(report, failed_step, error)
          record_component_failure(report, failed_step, error)
          report.finish(status: 'failed', failed_step: failed_step, error: error.message,
                        exit_code: error.respond_to?(:status) ? error.status : 1)
          raise
        ensure
          FileUtils.rm_f(state[:smoke_credentials]) if state[:smoke_credentials]
          # 失敗や中断で停止が残るときは、計画的なアップデートとして案内しない。Ctrl-C もここを通る。
          @maintenance.interrupt_update if state[:maintenance]
          report.finish(status: 'interrupted') if report.data[:status] == 'running'
        end
      end

      # 互いに依存しない準備を並列に進める。稼働中のサービスと同じサーバーなので、数を抑え、優先度も下げる。
      def prepare_components(report, state, backend_ref:, frontend_ref:)
        release_id = report.data.fetch(:release_id)
        tasks = {
          'backend_prepare' => lambda do
            state[:backend] = prepare_backend(release_id, backend_ref)
            report.assign(backend_revision: state[:backend].revision)
          end,
          'frontend_prepare' => lambda do
            state[:frontend] = prepare_frontend(release_id, frontend_ref)
            report.assign(frontend_revision: state[:frontend].revision)
          end
        }
        if state[:go_ref]
          tasks['go_prepare'] = lambda do
            @host_configuration.prepare_audio
            state[:go] = @audio_worker.prepare(ref: state[:go_ref], env_file: state[:audio_env_file],
                                               release_id: release_id, reuse: true)
            report.assign(go_revision: state[:go].revision)
          end
        end
        run_parallel(report, tasks, limit: release_config.fetch('prepare_concurrency'), background: true)
        { backend: state[:backend], frontend: state[:frontend], go: state[:go] }.each do |name, release|
          next unless release

          if release.reused?
            skip_step(report, "#{name}_build", 'source, build settings, and artifacts are unchanged')
          else
            report.merge(:rebuild_reasons, name => release.rebuild_reason)
          end
        end
      end

      # 停止中に何が必要かを、サービスが動いている間にすべて決める。
      def detect_changes(report, state)
        pending = @migration.pending(release: state[:backend].path)
        report.merge(:migration, pending_databases: pending)
        state[:migrate] = pending.any?
        state[:audio_env_changed] = @audio_worker.environment_changed?(state[:audio_env_file]) if state[:go_ref]
        state[:switch_go] = state[:go] && (!state[:go].reused? || state[:audio_env_changed])
        # Go 側の SQL が変わらなければ、停止前のバックアップが変更前の状態を表す。
        state[:database_changes] = state[:migrate] || state[:go]&.schema_changed
        state[:restart] = restart_reasons(state)
        reasons = %i[backend frontend].reject { |name| state[name].reused? }.map { |name| "#{name} release changed" }
        reasons << 'pending database migrations' if state[:migrate]
        reasons << 'audio worker release or environment changed' if state[:switch_go]
        reasons.concat(state[:restart].values.compact)
        reasons << 'maintenance was left by a previous release or an operator' if @maintenance.enabled?
        state[:maintenance_reasons] = reasons.uniq
        report.merge(:maintenance, reasons: state[:maintenance_reasons])
      end

      # 再起動が必要な理由をサービスごとに返す。不要なら nil。
      def restart_reasons(state)
        audio = !!state[:go_ref]
        changed_units = @host_configuration ? @host_configuration.changed_units(backend: true, audio: audio) : []
        backend_reason = 'backend release changed' unless state[:backend].reused?
        backend_reason ||= 'database schema changed' if state[:migrate]
        # api・worker・内部 API は、同じリリースと環境ファイルで動く。
        files = [@config.fetch('paths').fetch('rails_env'), backend_manager.current_link]
        reasons = { api: release_config.fetch('api_service'), worker: release_config.fetch('worker_service') }
                  .transform_values do |unit|
          backend_reason || ("#{unit} definition changed" if changed_units.include?(unit)) ||
            @service_state.restart_reason(unit, files: files)
        end
        return reasons unless audio || state[:audio_was_active]

        worker_reason = 'audio worker release or environment changed' if state[:switch_go]
        audio_reasons = @audio_worker.restart_reasons(
          service_state: @service_state, backend_files: files, backend_reason: backend_reason,
          worker_reason: worker_reason, changed_units: changed_units
        )
        reasons.merge(audio_internal: audio_reasons.fetch(:internal), audio_worker: audio_reasons.fetch(:worker))
      end

      # DB を変えないリリースでは、検証・バックアップ・認証情報の準備を停止前に終える。
      def prepare_database(report, state)
        unless state[:migrate]
          verify_migration(report, state)
          %w[pre_migration_snapshot database_migration].each do |name|
            skip_step(report, name, 'no pending migrations')
          end
        end
        run_step(report, 'database_backup') { backup_database(report) } unless state[:database_changes]
        drain_audio_jobs(report, state)
        prepare_smoke_credentials(report, state) unless state[:migrate]
      end

      def drain_audio_jobs(report, state)
        return skip_step(report, 'audio_drain', 'audio worker is not running') unless state[:audio_was_active]
        unless state[:restart][:audio_worker]
          return skip_step(report, 'audio_drain', 'audio worker keeps running')
        end

        run_step(report, 'audio_drain') do
          running = @audio_jobs.wait_until_idle(release_config.fetch('audio_drain_seconds'))
          report.merge(:audio_jobs, running_before_restart: running)
          @logger.puts("[AUDIO] restarting with #{running || 'unknown'} running jobs") unless running&.zero?
        end
      end

      def enter_maintenance(report, state)
        @phase = 'maintenance'
        run_step(report, 'maintenance_enable') do
          state[:maintenance] = @maintenance.begin_update(report.data.fetch(:release_id))
          report.maintenance_started
          report.merge(:maintenance, origin: state[:maintenance])
        end
      end

      def change_database(report, state)
        if state[:migrate]
          # どちらも読み取りだけなので、同時に行って停止を短くする。
          run_parallel(report, {
            'database_backup' => -> { backup_database(report) },
            'pre_migration_snapshot' => lambda do
              @migration.snapshot!(release: state[:backend].path, output: report.path('pre_migration_counts.json'))
            end
          }, limit: 2)
          state[:migration_started] = true
          run_step(report, 'database_migration') do
            @migration.migrate!(release: state[:backend].path)
            report.merge(:migration, command_succeeded: true)
          end
          verify_migration(report, state)
        elsif state[:database_changes]
          run_step(report, 'database_backup') { backup_database(report) }
        end
        migrate_audio(report, state)
        prepare_smoke_credentials(report, state) if state[:migrate]
      end

      def migrate_audio(report, state)
        return unless state[:go_ref]
        unless state[:switch_go] || state[:migrate]
          return skip_step(report, 'go_migration', 'audio worker, its environment, and the database are unchanged')
        end

        state[:migration_started] = true
        run_step(report, 'go_migration') do
          @audio_worker.migrate(state[:go].path, env_file: state[:audio_env_file])
        end
      end

      def backup_database(report)
        report.merge(:database_backup, @database_backup.create!(report.directory))
      end

      def verify_migration(report, state)
        run_step(report, 'migration_verification') do
          path = report.path('migration_report.json')
          @migration.verify!(release: state[:backend].path, output: path)
          report.merge(:migration, verification_succeeded: true, report_path: path)
        end
      end

      def prepare_smoke_credentials(report, state)
        run_step(report, 'smoke_credentials') do
          state[:smoke_credentials] = report.path('.smoke-test-credentials.json')
          task = release_config.fetch('smoke_test').fetch('credentials_task')
          @migration.prepare_smoke_credentials!(release: state[:backend].path, output: state[:smoke_credentials],
                                                task: task)
        end
      end

      def switch_releases(report, state)
        state[:previous_backend] = current_release(backend_root)
        state[:previous_frontend] = current_release(frontend_root)
        report.assign(previous_backend_release_id: release_basename(state[:previous_backend]),
                      previous_frontend_release_id: release_basename(state[:previous_frontend]))
        state[:switching] = true
        if state[:backend].reused? && state[:frontend].reused? && !state[:switch_go]
          state[:switched] = true
          return skip_step(report, 'release_switch', 'all releases are already current')
        end

        run_step(report, 'release_switch') do
          switch_pair!(state)
          if state[:switch_go]
            state[:audio_rollback], state[:previous_audio] = @audio_worker.activate(
              state[:go].path, env_file: (state[:audio_env_file] if state[:audio_env_changed])
            )
          end
        end
      end

      def configure_host(report, state)
        return unless @host_configuration

        run_step(report, 'host_configuration') do
          state[:nginx_reloaded] = @host_configuration.apply(
            backend: true, frontend: true, audio: !!state[:go_ref], daemon_reload: state[:restart].values.any?
          )
        end
      end

      def restart_changed_services(report, state)
        reasons = state[:restart].compact
        report.assign(restart_reasons: reasons)
        (state[:restart].keys - reasons.keys).each do |name|
          skip_step(report, "#{name}_restart", 'running with the current release and settings')
        end
        run_step(report, 'service_restart') { restart_services(reasons) } unless reasons.empty?
        if @host_configuration
          # 設定が変わったときの reload は、配置と検証に続けて host_configuration が行う。
          skip_step(report, 'nginx_reload', 'configuration is unchanged') unless state[:nginx_reloaded]
        else
          run_step(report, 'nginx_reload') { reload_nginx }
        end
      end

      def verify_release(report, state)
        run_step(report, 'readiness_health_check') do
          result = health_check(report.path('health_check_report.json'))
          report.merge(:health_check, result.to_h)
        rescue StandardError
          @diagnostics.capture(report.path('diagnostics'))
          raise
        end
        run_step(report, 'smoke_test') do
          path = report.path('smoke_test_report.json')
          @smoke_tester.run!(release_id: report.data.fetch(:release_id), output: path,
                             credentials_file: state[:smoke_credentials], delete_credentials: true)
          report.merge(:smoke_test, succeeded: true, report_path: path)
        end
      end

      def leave_maintenance(report, state)
        run_step(report, 'maintenance_disable') do
          @audio_worker.enable if state[:go_ref]
          if state[:maintenance] == :external
            report.merge(:maintenance, kept_existing: true)
            @logger.puts('[MAINTENANCE] keeping the maintenance that was enabled before this release')
          else
            @maintenance.disable
            report.maintenance_finished
          end
        end
      end

      def save_preflight_failure(backend_ref, frontend_ref, started, error)
        release_id = generate_release_id
        report = ReleaseReport.new(release_id: release_id, root: release_config.fetch('backup_root'),
                                   backend_ref: backend_ref, frontend_ref: frontend_ref, started_at: started)
        report.record(StepResult.new(name: 'preflight', phase: 'preparation', succeeded: false, started_at: started,
                                     completed_at: Time.now, details: { error: error.message }))
        report.finish(status: 'failed', failed_step: 'preflight', error: error.message,
                      exit_code: error.respond_to?(:status) ? error.status : 1)
      rescue StandardError => report_error
        @logger.puts("[REPORT] could not save preflight failure report: #{report_error.message}")
      end

      def record_migration_failure(report, failed_step, error)
        return unless %w[database_migration migration_verification].include?(failed_step)

        values = failed_step == 'database_migration' ? { command_succeeded: false } : { verification_succeeded: false }
        report.merge(:migration, values.merge(error: error.message, report_path: report.path('migration_report.json')))
        return if File.file?(report.path('migration_report.json'))

        File.write(report.path('migration_report.json'),
                   JSON.pretty_generate(values.merge(error: error.message)) + "\n", mode: 'w', perm: 0o640)
      rescue StandardError => report_error
        @logger.puts("[REPORT] could not save migration failure detail: #{report_error.message}")
      end

      def record_component_failure(report, failed_step, error)
        case failed_step
        when 'readiness_health_check'
          path = report.path('health_check_report.json')
          values = File.file?(path) ? JSON.parse(File.read(path), symbolize_names: true) : {}
          report.merge(:health_check, values.merge(succeeded: false, error: error.message, report_path: path))
        when 'smoke_test'
          report.merge(:smoke_test, succeeded: false, error: error.message,
                                    report_path: report.path('smoke_test_report.json'))
        end
      rescue StandardError => report_error
        @logger.puts("[REPORT] could not save component failure detail: #{report_error.message}")
      end

      def run_step(report, name)
        phase = @phase
        started = Time.now
        @logger.puts("[STEP] #{name}")
        value = yield
        report.record(StepResult.new(name: name, phase: phase, succeeded: true, started_at: started,
                                     completed_at: Time.now, output_files: step_outputs(name)))
        value
      rescue StandardError => e
        # 並列の工程では、最初の失敗を原因として残す。
        @step_lock.synchronize { @failed_step ||= name }
        report.record(StepResult.new(name: name, phase: phase, succeeded: false, started_at: started,
                                     completed_at: Time.now, details: { error: e.message }))
        raise
      end

      def skip_step(report, name, reason)
        @logger.puts("[SKIP] #{name}: #{reason}")
        report.skip(name, reason)
        nil
      end

      # 1つ失敗したら残りは始めない。実行中のものは、途中で切らずに終わるのを待つ。
      def run_parallel(report, tasks, limit:, background: false)
        queue = Queue.new
        tasks.each { |task| queue << task }
        queue.close
        errors = Queue.new
        threads = Array.new([limit, tasks.size].min) do
          Thread.new do
            lower_priority if background
            while errors.empty? && (name, task = queue.pop)
              run_step(report, name, &task)
            end
          rescue StandardError => error
            errors << error
          end
        end
        threads.each(&:join)
        raise errors.pop unless errors.empty?
      ensure
        threads&.each(&:kill)
      end

      # Linux ではスレッド単位で効き、そこから起動するコマンドが引き継ぐ。
      def lower_priority
        Process.setpriority(Process::PRIO_PROCESS, 0, 10)
      rescue SystemCallError => error
        @logger.puts("[PREPARE] could not lower the priority: #{error.message}")
      end

      def prepare_backend(release_id, ref)
        release, sha = checkout_release(backend_root, @config.fetch('backend').fetch('repository'), ref, release_id)
        inputs = { recipe: BUILD_RECIPE, tree: source_tree(release) }
        current = current_release(backend_root)
        # log と tmp は、準備のときに shared への symlink へ置き換えている。
        reason = BuildRecord.rebuild_reason(current, inputs) || modified_reason(current, ':!log', ':!tmp') ||
                 bundle_reason(current)
        unless reason
          discard_release(backend_manager, release)
          check_backend_boot(current)
          return PreparedRelease.new(path: current, revision: sha)
        end

        runtime = RubyRuntime.new(config: @config, runner: @runner)
        runtime.ensure!(release: release)
        runtime.ensure_bundler!(release: release)
        @runner.deploy('bundle', 'config', 'set', '--local', 'deployment', 'true', config: @config, chdir: release)
        @runner.deploy('bundle', 'config', 'set', '--local', 'without', 'development test', config: @config,
                                                                                              chdir: release)
        @runner.deploy('bundle', 'install', config: @config, chdir: release, timeout: 1800)
        link_backend_shared(release)
        check_backend_boot(release)
        BuildRecord.write(release, inputs)
        PreparedRelease.new(path: release, revision: sha, rebuild_reason: reason)
      end

      def check_backend_boot(release)
        @rails.runner('Rails.application.eager_load!', release: release, timeout: 300)
        @rails.runner("ActiveRecord::Base.connection.execute('SELECT 1')", release: release, timeout: 300)
      end

      def prepare_frontend(release_id, ref)
        app = @config.fetch('frontend')
        release, sha = checkout_release(frontend_root, app.fetch('repository'), ref, release_id)
        env = FrontendEnv.new(config: @config, logger: @logger)
        inputs = {
          recipe: BUILD_RECIPE, tree: source_tree(release), build_env: env.build_env,
          build_command: app.fetch('build_command'), output_directory: app.fetch('output_directory'),
          node: tool_version('node', release), npm: tool_version('npm', release)
        }
        current = current_release(frontend_root)
        reason = BuildRecord.rebuild_reason(current, inputs) || modified_reason(current) ||
                 build_output_reason(env, current)
        unless reason
          discard_release(frontend_manager, release)
          return PreparedRelease.new(path: current, revision: sha)
        end

        @runner.deploy('npm', 'ci', config: @config, chdir: release, timeout: 1800)
        @runner.deploy(*app.fetch('build_command'), config: @config, chdir: release, timeout: 1800, env: env.build_env)
        env.verify_build_output!(release: release, output_directory: app.fetch('output_directory'), dry_run: false)
        BuildRecord.write(release, inputs)
        PreparedRelease.new(path: release, revision: sha, rebuild_reason: reason)
      end

      def source_tree(release)
        @runner.deploy('git', 'rev-parse', '--verify', 'HEAD^{tree}', config: @config, chdir: release).stdout.strip
      end

      def tool_version(tool, release)
        @runner.deploy(tool, '--version', config: @config, chdir: release).stdout.strip
      end

      def modified_reason(release, *excluded)
        result = @runner.deploy('git', 'status', '--porcelain', '--untracked-files=no', '--', '.', *excluded,
                                config: @config, chdir: release, allow_failure: true)
        'current release was modified' unless result.success? && result.stdout.strip.empty?
      end

      def bundle_reason(release)
        result = @runner.deploy('bundle', 'check', config: @config, chdir: release, allow_failure: true)
        'current bundle is incomplete' unless result.success?
      end

      def build_output_reason(env, release)
        env.verify_build_output!(release: release, dry_run: false,
                                 output_directory: @config.fetch('frontend').fetch('output_directory'))
        nil
      rescue Error => error
        "current build output is invalid: #{error.message.lines.first.strip}"
      end

      def checkout_release(root, repository, ref, release_id)
        release = File.join(root, 'releases', release_id)
        raise Error, "release directory already exists: #{release}" if File.exist?(release)

        @runner.run('install', '-d', '-o', deploy_user, '-g', deploy_user, '-m', '0755', root,
                    File.join(root, 'releases'), File.join(root, 'shared'))
        @runner.deploy('git', 'clone', '--no-checkout', repository, release, config: @config, timeout: 1800)
        @runner.deploy('git', 'fetch', '--prune', 'origin', ref, config: @config, chdir: release, timeout: 1800)
        sha = @runner.deploy('git', 'rev-parse', '--verify', 'FETCH_HEAD^{commit}', config: @config,
                                                                          chdir: release).stdout.strip
        raise Error, "could not resolve #{ref}" unless sha.match?(/\A[0-9a-f]{40}\z/i)

        @runner.deploy('git', 'checkout', '--detach', sha, config: @config, chdir: release)
        [release, sha]
      end

      def link_backend_shared(release)
        %w[log tmp].each do |name|
          shared = File.join(backend_root, 'shared', name)
          @runner.run('install', '-d', '-o', deploy_user, '-g', deploy_user, '-m', '0755', shared)
          FileUtils.rm_rf(File.join(release, name))
          FileUtils.ln_s(shared, File.join(release, name))
        end
      end

      def switch_pair!(state)
        backend_manager.activate(state[:backend].path) unless state[:backend].reused?
        begin
          frontend_manager.activate(state[:frontend].path) unless state[:frontend].reused?
          state[:switched] = true
        rescue StandardError
          backend_manager.activate(state[:previous_backend]) if state[:previous_backend] && !state[:backend].reused?
          raise
        end
      end

      # このリリースが再起動しなかったサービスは、旧リリースのまま動いているので触らない。
      def rollback_after_failure(state, report)
        return unless state[:switched]

        @logger.puts('[ROLLBACK] restoring backend and frontend current symlinks; DB is not changed')
        backend_manager.activate(state[:previous_backend]) if state[:previous_backend] && !state[:backend].reused?
        frontend_manager.activate(state[:previous_frontend]) if state[:previous_frontend] && !state[:frontend].reused?
        state[:audio_rollback]&.call
        reasons = state[:restart].compact
        restart_units(reasons, allow_failure: true)
        if state[:audio_rollback]
          @audio_worker.recover(state[:previous_audio], was_active: state[:audio_was_active])
        elsif state[:audio_was_active] && reasons[:audio_worker]
          @audio_worker.restart
        end
        reload_nginx(allow_failure: true)
        health_check(nil, expected_statuses: %w[ready ok])
        report.assign(application_rollback: 'succeeded')
      rescue StandardError => rollback_error
        report.assign(application_rollback: 'failed', rollback_error: rollback_error.message)
      end

      # 解除するのは、このリリースが始めた停止だけ。引き継いだ停止は、以前の失敗の原因が残っているかもしれない。
      def safe_disable_before_migration(state, report)
        return unless state[:maintenance] == :created
        return if state[:migration_started] || state[:switching]

        @maintenance.disable
        report.maintenance_finished(disabled_after_safe_failure: true)
      rescue StandardError => e
        report.merge(:maintenance, disable_error: e.message)
      end

      # 使われなかったリリースが残ると、rollback コマンドが直前のリリースとして選んでしまう。
      def discard_candidates(report, state)
        return if state[:migration_started] || state[:switching]

        release_id = report.data.fetch(:release_id)
        [backend_manager, frontend_manager].each do |manager|
          discard_release(manager, File.join(manager.releases_dir, release_id))
        end
        @audio_worker.discard(release_id) if state[:go_ref]
      rescue StandardError => error
        @logger.puts("[CLEANUP] could not remove unused releases: #{error.message}")
      end

      def discard_release(manager, path)
        FileUtils.rm_rf(path) unless manager.current_release == path
      end

      def restart_services(reasons)
        units = restart_units(reasons)
        units.each { |unit| @runner.run('systemctl', 'is-active', '--quiet', unit) }
        @audio_worker.restart(internal: !!reasons[:audio_internal]) if reasons[:audio_worker]
      end

      # まとめて渡すと systemd が並行して止めるので、処理中の要求を待つ時間が重ならない。
      def restart_units(reasons, allow_failure: false)
        units = { api: 'api_service', worker: 'worker_service' }.slice(*reasons.keys).values
                                                                .map { |key| release_config.fetch(key) }
        @runner.run('systemctl', 'restart', *units, allow_failure: allow_failure) unless units.empty?
        units
      end

      def reload_nginx(allow_failure: false)
        @runner.run('nginx', '-t', allow_failure: allow_failure)
        @runner.run('systemctl', 'reload', 'nginx', allow_failure: allow_failure)
      end

      def health_check(report_path, expected_statuses: ['ready'])
        @health.check!(health_url, host: @config.health_host, expected_json: { status: expected_statuses },
                                   report_path: report_path)
      end

      def cleanup_releases(state)
        return unless state[:maintenance]

        backend_manager.cleanup(protected_paths: [state[:previous_backend]].compact)
        frontend_manager.cleanup(protected_paths: [state[:previous_frontend]].compact)
        @audio_worker.cleanup(state[:previous_audio]) if state[:switch_go]
      end

      # 省略できる工程は、実行時の状態を見て決まる。
      def planned_steps(go_ref:)
        %w[backend_prepare frontend_prepare] + (go_ref ? %w[go_prepare] : []) +
          ['change_detection', 'migration_verification (no pending migrations)',
           'database_backup (no database changes)', 'audio_drain (audio worker restarts)',
           'smoke_credentials (no pending migrations)',
           'maintenance_enable', 'database_backup and pre_migration_snapshot (database changes)',
           'database_migration (pending migrations)', 'migration_verification (pending migrations)'] +
          (go_ref ? %w[go_migration] : []) +
          ['smoke_credentials (pending migrations)', 'release_switch'] +
          (@host_configuration ? %w[host_configuration] : []) +
          %w[service_restart nginx_reload readiness_health_check smoke_test maintenance_disable]
      end

      def step_outputs(name)
        case name
        when 'database_backup' then %w[database.dump database.dump.sha256]
        when 'pre_migration_snapshot' then %w[pre_migration_counts.json]
        when 'migration_verification' then %w[migration_report.json]
        when 'readiness_health_check' then %w[health_check_report.json]
        when 'smoke_test' then %w[smoke_test_report.json]
        else []
        end
      end

      def generate_release_id
        "#{Time.now.strftime('%Y%m%dT%H%M%S%z')}-#{SecureRandom.hex(3)}"
      end

      def current_release(root)
        link = File.join(root, 'current')
        File.symlink?(link) ? File.realpath(link) : nil
      rescue Errno::ENOENT
        nil
      end

      def release_basename(path)
        path && File.basename(path)
      end

      def backend_root
        @config.fetch('paths').fetch('rails_root')
      end

      def frontend_root
        @config.fetch('paths').fetch('frontend_root')
      end

      def deploy_user
        @config.fetch('deploy').fetch('user')
      end

      def release_config
        @config.fetch('release')
      end

      def health_url
        "http://127.0.0.1:#{@config.fetch('ports').fetch('rails')}#{@config.fetch('backend').fetch('health_path')}/ready"
      end

      def backend_manager
        @backend_manager ||= ReleaseManager.new(root: backend_root, runner: @runner,
                                                keep: @config.fetch('backend').fetch('keep_releases'))
      end

      def frontend_manager
        @frontend_manager ||= ReleaseManager.new(root: frontend_root, runner: @runner,
                                                 keep: @config.fetch('frontend').fetch('keep_releases'))
      end
    end
  end
end
