# frozen_string_literal: true

require 'erb'
require_relative '../atomic_writer'
require_relative '../nginx'
require_relative '../systemd'
require_relative 'audio_worker'

module MitsubachiInfra
  module Deployment
    class HostConfiguration
      def initialize(config:, runner:, repo_root:, logger: $stderr, systemd_root: '/etc/systemd/system')
        @config = config
        @runner = runner
        @repo_root = repo_root
        @logger = logger
        @systemd_root = systemd_root
      end

      def prepare_audio
        ensure_group('mitsubachi-ai-internal')
        ensure_group('mitsubachi-audio')
        unless @runner.run('id', 'mitsubachi-audio', allow_failure: true).success?
          @runner.run('useradd', '--system', '--gid', 'mitsubachi-audio', '--no-create-home',
                      '--shell', '/usr/sbin/nologin', 'mitsubachi-audio')
        end
        @runner.run('getent', 'group', 'mitsubachi-files')
      end

      def apply(backend: false, frontend: false, audio: false)
        if audio
          install_unit(AudioWorker::INTERNAL_UNIT, 'mitsubachi-ai-internal.service.erb')
          install_unit(AudioWorker::UNIT, 'mitsubachi-audio-worker.service.erb')
          install_unit(AudioWorker::EXPORT_UNIT, 'mitsubachi-audio-export.service.erb')
        end
        if backend
          release = @config.fetch('release')
          install_unit(release.fetch('api_service'), 'mitsubachi-api.service.erb')
          install_unit(release.fetch('worker_service'), 'mitsubachi-jobs.service.erb')
        end
        Systemd.new(runner: @runner).daemon_reload if backend || audio
        return unless frontend

        mode = @config.public? ? 'public_https' : 'lan'
        Nginx.new(config: @config, runner: @runner, repo_root: @repo_root, logger: @logger).install(mode: mode)
      end

      private

      def ensure_group(name)
        return if @runner.run('getent', 'group', name, allow_failure: true).success?

        @runner.run('groupadd', '--system', name)
      end

      def install_unit(unit, template)
        unless unit.match?(/\A[[:alnum:]_.@-]+\.service\z/)
          raise ValidationError, 'invalid systemd service name'
        end
        path = File.join(@systemd_root, unit)
        content = ERB.new(File.read(File.join(@repo_root, 'templates', 'systemd', template)),
                          trim_mode: '-').result(binding)
        return if File.file?(path) && File.read(path) == content
        return @logger.puts("[DRY-RUN] write #{path}") if @runner.dry_run

        AtomicWriter.new(runner: @runner).write(path, content)
      end
    end
  end
end
