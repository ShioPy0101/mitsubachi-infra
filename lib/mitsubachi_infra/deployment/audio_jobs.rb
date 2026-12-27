# frozen_string_literal: true

require_relative '../errors'

module MitsubachiInfra
  module Deployment
    # 音声ワーカーを止めると、処理中の分割は失敗として記録され、利用者の再試行が必要になる。
    # 止める前に、処理中のジョブが途切れるまで上限つきで待つ。待つのはサービスが動いている間だけ。
    class AudioJobs
      POLL_SECONDS = 5
      # 期限の切れたリースは、すでに落ちた処理のもの。待っても終わらない。
      QUERY = <<~SQL.tr("\n", ' ').strip
        SELECT (SELECT count(*) FROM ai_audio_jobs WHERE state = 'running' AND lease_expires_at > now())
        + (SELECT count(*) FROM ai_audio_analyses WHERE 'running' IN (transcription_state, summary_state) AND lease_expires_at > now())
        + (SELECT count(*) FROM ai_audio_transcription_batches WHERE state = 'running' AND lease_expires_at > now())
      SQL

      def initialize(runner:, rails_command:, logger: $stderr, sleeper: method(:sleep))
        @runner = runner
        @rails_command = rails_command
        @logger = logger
        @sleeper = sleeper
      end

      # 残った件数を返す。件数を確認できなければ nil。どちらの場合もリリースは止めない。
      def wait_until_idle(limit_seconds)
        waited = 0
        loop do
          running = count
          return running if running.nil? || running.zero? || waited >= limit_seconds

          @logger.puts("[AUDIO] waiting for #{running} running jobs (#{waited}/#{limit_seconds}s)")
          @sleeper.call(POLL_SECONDS)
          waited += POLL_SECONDS
        end
      end

      private

      def count
        url = @rails_command.env_file_values.fetch('DATABASE_URL')
        result = @runner.run('psql', '--no-psqlrc', '--tuples-only', '--no-align', '--dbname', url,
                             '--command', QUERY, timeout: 30, allow_failure: true)
        return Integer(result.stdout.strip, 10) if result.success?

        @logger.puts('[AUDIO] could not count running jobs; continuing')
        nil
      rescue Error, KeyError, ArgumentError => error
        @logger.puts("[AUDIO] could not count running jobs; continuing: #{error.class}")
        nil
      end
    end
  end
end
