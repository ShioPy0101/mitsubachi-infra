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

      # 配置すると内容が変わる unit。ファイルは変更しない。
      def changed_units(backend: false, audio: false)
        units(backend: backend, audio: audio).reject do |unit, template|
          File.file?(unit_path(unit)) && File.read(unit_path(unit)) == render_unit(template)
        end.keys
      end

      # Nginx を reload したときだけ true を返す。
      def apply(backend: false, frontend: false, audio: false, daemon_reload: backend || audio)
        units(backend: backend, audio: audio).each { |unit, template| install_unit(unit, template) }
        Systemd.new(runner: @runner).daemon_reload if daemon_reload
        return false unless frontend

        mode = @config.public? ? 'public_https' : 'lan'
        Nginx.new(config: @config, runner: @runner, repo_root: @repo_root, logger: @logger).install(mode: mode)
      end

      private

      def units(backend:, audio:)
        release = @config.fetch('release')
        {
          **(audio ? {
            AudioWorker::INTERNAL_UNIT => 'mitsubachi-ai-internal.service.erb',
            AudioWorker::UNIT => 'mitsubachi-audio-worker.service.erb',
            AudioWorker::EXPORT_UNIT => 'mitsubachi-audio-export.service.erb'
          } : {}),
          **(backend ? {
            release.fetch('api_service') => 'mitsubachi-api.service.erb',
            release.fetch('worker_service') => 'mitsubachi-jobs.service.erb'
          } : {})
        }
      end

      def unit_path(unit)
        unless unit.match?(/\A[[:alnum:]_.@-]+\.service\z/)
          raise ValidationError, 'invalid systemd service name'
        end

        File.join(@systemd_root, unit)
      end

      def render_unit(template)
        ERB.new(File.read(File.join(@repo_root, 'templates', 'systemd', template)), trim_mode: '-').result(binding)
      end

      def ensure_group(name)
        return if @runner.run('getent', 'group', name, allow_failure: true).success?

        @runner.run('groupadd', '--system', name)
      end

      def install_unit(unit, template)
        path = unit_path(unit)
        content = render_unit(template)
        return if File.file?(path) && File.read(path) == content
        return @logger.puts("[DRY-RUN] write #{path}") if @runner.dry_run

        AtomicWriter.new(runner: @runner).write(path, content)
      end
    end
  end
end
