# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'monitor'
require 'time'

module MitsubachiInfra
  module Deployment
    # 準備工程は並列に動くため、記録と保存は1つずつ行う。
    class ReleaseReport
      attr_reader :directory, :data

      def initialize(release_id:, root:, backend_ref:, frontend_ref:, dry_run: false, started_at: Time.now)
        @directory = File.join(root, release_id)
        @dry_run = dry_run
        @started_at = started_at
        @monitor = Monitor.new
        @data = {
          release_id: release_id, status: 'running', failed_step: nil,
          started_at: started_at.iso8601, completed_at: nil, elapsed_seconds: nil,
          requested_backend_ref: backend_ref, requested_frontend_ref: frontend_ref,
          backend_revision: nil, frontend_revision: nil,
          previous_backend_release_id: nil, previous_frontend_release_id: nil,
          completed_steps: [], skipped_steps: [], steps: [], database_backup: {}, migration: {},
          health_check: {}, smoke_test: {}, maintenance: {}
        }
        FileUtils.mkdir_p(directory) unless dry_run
        save
      end

      def path(name)
        File.join(directory, name)
      end

      def record(result)
        update do
          data[:steps] << result.to_h
          data[:completed_steps] << result.name if result.succeeded
        end
      end

      def skip(name, reason)
        update { data[:skipped_steps] << { name: name, reason: reason } }
      end

      def merge(key, values)
        update { data[key] = data.fetch(key, {}).merge(values) }
      end

      def assign(values)
        update { data.merge!(values) }
      end

      # 停止を続けたまま終わった場合は、そこまでの時間を残す。
      def maintenance_started(at: Time.now)
        @maintenance_started_at = at
        merge(:maintenance, enabled_at: at.iso8601, still_enabled: true)
      end

      def maintenance_finished(at: Time.now, **values)
        merge(:maintenance, disabled_at: at.iso8601, still_enabled: false,
                            elapsed_seconds: (at - @maintenance_started_at).round(3), **values)
      end

      def finish(status:, failed_step: nil, error: nil, exit_code: nil)
        completed_at = Time.now
        if data[:maintenance][:still_enabled]
          merge(:maintenance, elapsed_seconds: (completed_at - @maintenance_started_at).round(3))
        end
        assign(status: status, failed_step: failed_step, error: error, exit_code: exit_code,
               completed_at: completed_at.iso8601, elapsed_seconds: (completed_at - @started_at).round(3))
      end

      def summary
        maintenance = data[:maintenance]
        downtime = maintenance[:elapsed_seconds] ? "#{maintenance[:elapsed_seconds]}s" : 'none'
        downtime += ' (still enabled)' if maintenance[:still_enabled]
        ["status=#{data[:status]} total=#{data[:elapsed_seconds]}s maintenance=#{downtime}"] +
          data[:steps].map { |step| format('%-12s %-26s %8.1fs', step[:phase], step[:name], step[:elapsed_seconds]) } +
          data[:skipped_steps].map { |step| format('%-12s %-26s %s', 'skipped', step[:name], step[:reason]) }
      end

      def save
        return if @dry_run

        @monitor.synchronize do
          FileUtils.mkdir_p(directory)
          temp = "#{path('release.json')}.tmp.#{$PROCESS_ID}"
          File.write(temp, JSON.pretty_generate(data) + "\n", mode: 'w', perm: 0o640)
          File.rename(temp, path('release.json'))
        ensure
          FileUtils.rm_f(temp) if temp
        end
      end

      private

      def update
        @monitor.synchronize do
          yield
          save
        end
      end
    end
  end
end
