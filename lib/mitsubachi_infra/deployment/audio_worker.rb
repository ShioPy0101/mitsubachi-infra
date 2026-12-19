# frozen_string_literal: true

require 'tmpdir'
require_relative '../audio_worker_environment'
require_relative '../errors'
require_relative 'release_manager'

module MitsubachiInfra
  module Deployment
    class AudioWorker
      UNIT = 'mitsubachi-audio-worker.service'
      EXPORT_UNIT = 'mitsubachi-audio-export.service'
      INTERNAL_UNIT = 'mitsubachi-ai-internal.service'
      SOCKET = '/run/mitsubachi-ai-internal/ruby.sock'
      ROOT = '/opt/mitsubachi-go'

      def initialize(config:, runner:, logger: $stderr, root: ROOT, env_path: AudioWorkerEnvironment::PATH)
        @config = config
        @runner = runner
        @logger = logger
        @env_path = env_path
        @environment = AudioWorkerEnvironment.new(runner: runner, logger: logger, path: env_path)
        @manager = ReleaseManager.new(root: root, runner: runner, keep: settings.fetch('keep_releases'))
      end

      def prepare(ref:, env_file: nil, release_id: nil)
        validate!(ref: ref, env_file: env_file)
        if @runner.dry_run
          @logger.puts('[DRY-RUN] build Go audio-worker, migrate AI database, activate and check both AI services')
          return
        end

        Dir.mktmpdir('mitsubachi-go-build-') do |build|
          user = @config.fetch('deploy').fetch('user')
          @runner.run('chown', "#{user}:#{user}", build)
          deploy('git', 'clone', '--no-checkout', settings.fetch('repository'), build, timeout: 1800)
          deploy('git', 'fetch', '--prune', 'origin', ref, chdir: build, timeout: 1800)
          sha = deploy('git', 'rev-parse', '--verify', 'FETCH_HEAD^{commit}', chdir: build).stdout.strip
          raise Error, 'could not resolve Go revision' unless sha.match?(/\A[0-9a-f]{40}\z/i)

          deploy('git', 'checkout', '--detach', sha, chdir: build)
          binary = File.join(build, 'audio-worker')
          deploy('go', 'build', '-mod=readonly', '-trimpath', '-o', binary, './cmd/audio-worker', chdir: build, timeout: 1800)
          export_binary = File.join(build, 'audio-export')
          deploy('go', 'build', '-mod=readonly', '-trimpath', '-o', export_binary, './cmd/audio-export', chdir: build, timeout: 1800)
          release = File.join(@manager.releases_dir, release_id || @manager.release_id(sha))
          @runner.run('install', '-d', '-o', 'root', '-g', 'root', '-m', '0755', release)
          @runner.run('install', '-o', 'root', '-g', 'root', '-m', '0755', binary, File.join(release, 'audio-worker'))
          @runner.run('install', '-o', 'root', '-g', 'root', '-m', '0755', export_binary, File.join(release, 'audio-export'))
          [release, sha]
        end
      end

      def validate!(ref:, env_file:)
        unless ref.to_s.match?(/\A[[:alnum:]][[:alnum:].\/_-]*\z/)
          raise ValidationError, 'invalid or missing Go release ref'
        end

        @environment.validate(env_file || @env_path)
      end

      def migrate(release, env_file: nil)
        # systemd loads the root-only file. The command and its output never carry database credentials.
        @runner.run('systemd-run', '--wait', '--collect', '--quiet',
                    '--property=User=mitsubachi-audio', "--property=EnvironmentFile=#{env_file || @env_path}",
                    File.join(release, 'audio-worker'), '--migrate-only', timeout: 1800)
      end

      def activate(release, env_file: nil)
        previous_env = @environment.snapshot if env_file
        previous_release = @manager.current_release
        legacy = nil
        if File.directory?(@manager.current_link) && !File.symlink?(@manager.current_link)
          legacy = File.join(@manager.releases_dir, @manager.release_id('legacy'))
          File.rename(@manager.current_link, legacy)
          previous_release = legacy
        end
        rollback = proc do
          previous_release ? @manager.activate(previous_release) : FileUtils.rm_f(@manager.current_link)
          restore_environment(previous_env) if env_file
        end
        begin
          @manager.activate(release)
          @environment.configure(env_file) if env_file
        rescue StandardError
          rollback.call
          raise
        end
        [rollback, previous_release]
      end

      def check!
        @runner.run('systemctl', 'is-active', '--quiet', INTERNAL_UNIT)
        ready = 15.times.any? do |attempt|
          sleep 1 if attempt.positive?
          response = @runner.run('curl', '--silent', '--max-time', '3', '--unix-socket', SOCKET,
                                 '--output', '/dev/null', '--write-out', '%{http_code}', 'http://localhost/',
                                 timeout: 5, allow_failure: true)
          response.success? && response.stdout.strip == '404'
        end
        raise Error, 'AI internal socket did not return the expected response' unless ready
        @runner.run('systemctl', 'is-active', '--quiet', UNIT)
        @runner.run('systemctl', 'is-active', '--quiet', EXPORT_UNIT) if export_available?
      end

      def restart
        @runner.run('systemctl', 'restart', INTERNAL_UNIT, UNIT)
        @runner.run('systemctl', 'restart', EXPORT_UNIT) if export_available?
        check!
      end

      def enable
        @runner.run('systemctl', 'enable', UNIT)
        @runner.run('systemctl', 'enable', EXPORT_UNIT) if export_available?
      end

      def recover(previous_release, was_active:)
        @runner.run('systemctl', 'stop', EXPORT_UNIT, allow_failure: true) unless export_available?
        if previous_release && was_active
          restart
        else
          @runner.run('systemctl', 'stop', UNIT, allow_failure: true)
        end
      end

      def active?
        File.executable?(File.join(@manager.current_link, 'audio-worker')) &&
          @runner.run('systemctl', 'is-active', '--quiet', UNIT, allow_failure: true).success?
      end

      def deploy_release(ref:, env_file:, host:)
        release, = prepare(ref: ref, env_file: env_file)
        return if @runner.dry_run

        was_active = active?
        host.prepare_audio
        migrate(release, env_file: env_file)
        host.apply(audio: true)
        rollback, previous_release = activate(release, env_file: env_file)
        begin
          restart
          enable
        rescue StandardError
          rollback.call
          recover(previous_release, was_active: was_active)
          raise
        end
        cleanup(previous_release)
      end

      def cleanup(previous_release)
        @manager.cleanup(protected_paths: [previous_release].compact)
      end

      private

      def export_available?
        File.executable?(File.join(@manager.current_link, 'audio-export'))
      end

      def settings
        @config.fetch('audio_worker')
      end

      def deploy(*args, **options)
        @runner.deploy(*args, config: @config, **options)
      end

      def restore_environment(content)
        if content
          AtomicWriter.new(runner: @runner).write(@env_path, content, mode: '0600', backup: false)
        else
          FileUtils.rm_f(@env_path)
        end
      end
    end
  end
end
