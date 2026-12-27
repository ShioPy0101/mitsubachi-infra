# frozen_string_literal: true

require_relative '../errors'

module MitsubachiInfra
  module Deployment
    # 稼働中のサービスが、今ディスクにある設定とリリースで動いているかを調べる。
    #
    # 前回のデプロイの記録とは比べない。その後の手動の設定変更や再起動を見落とすため、サービスの起動時刻と、
    # 起動時に読んだファイルの ctime を比べる。mtime は cp -a や mv で古いまま残るので使わない。
    # 判定できないときは、再起動が必要とみなす。
    class ServiceState
      PROPERTIES = %w[ActiveState NeedDaemonReload ExecMainStartTimestampMonotonic FragmentPath DropInPaths].freeze
      # 起動とほぼ同時の変更は、読み込まれたかどうかを区別できない。
      MARGIN_SECONDS = 1

      def initialize(runner:, clock: method(:clock_offset))
        @runner = runner
        @clock = clock
      end

      # 再起動が必要な理由を返す。不要なら nil。
      def restart_reason(unit, files:)
        state = show(unit)
        return "#{unit} is not active" unless state['ActiveState'] == 'active'
        return "#{unit} needs daemon-reload" unless state['NeedDaemonReload'] == 'no'

        started = state['ExecMainStartTimestampMonotonic'].to_i
        return "#{unit} start time is unknown" unless started.positive?

        started_at = @clock.call + (started / 1_000_000.0)
        loaded = files + [state['FragmentPath'], *state['DropInPaths'].to_s.split].compact.reject(&:empty?)
        changed = loaded.find { |path| changed_after?(path, started_at) }
        changed && "#{changed} changed after #{unit} started"
      end

      private

      def show(unit)
        result = @runner.run('systemctl', 'show', "--property=#{PROPERTIES.join(',')}", unit, allow_failure: true)
        result.stdout.lines(chomp: true).to_h { |line| line.partition('=').values_at(0, 2) }
      end

      # current のような symlink は、リンク自身の付け替えを見る。
      def changed_after?(path, started_at)
        File.lstat(path).ctime.to_f > started_at - MARGIN_SECONDS
      rescue SystemCallError
        true
      end

      def clock_offset
        Process.clock_gettime(Process::CLOCK_REALTIME) - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
