# frozen_string_literal: true

require 'fileutils'
require 'time'

module MitsubachiInfra
  module Deployment
    # 停止の有無は flag、その停止が計画的なアップデートかどうかは update_marker の有無で表す。
    # Nginx はファイルの中身を読めないため、表示の区別に別のファイルを使う。
    #
    # update_marker は /run に置く。更新中に電源が落ちても再起動で消え、「メンテナンス中」の表示に戻る。
    class Maintenance
      MANUAL = 'manual'

      def initialize(path:, runner:, update_marker: "#{path}.update", logger: $stderr)
        @path = path
        @update_marker = update_marker
        @runner = runner
        @logger = logger
      end

      # 運用者による通常のメンテナンス。失敗したリリースが残した停止も、運用者の管理に移す。
      def enable
        return log("[DRY-RUN] enable #{@path}") if @runner.dry_run

        FileUtils.rm_f(@update_marker)
        return log('already enabled') if enabled? && owner == MANUAL

        write_flag(MANUAL)
        log("enabled #{@path}")
      end

      def disable
        return log('already disabled') unless enabled?
        return log("[DRY-RUN] disable #{@path}") if @runner.dry_run

        # 先に停止を解く。逆順だと、解除の直前に「メンテナンス中」が一瞬表示される。
        FileUtils.rm_f(@path)
        FileUtils.rm_f(@update_marker)
        log("disabled #{@path}")
      end

      # リリースによる停止を始め、停止を誰が始めたかを返す。
      #   :created   このリリースが始めた
      #   :inherited 失敗した以前のリリースが残した停止を引き継いだ
      #   :external  運用者などが始めた停止。リリースは表示も状態も変えない
      def begin_update(release_id)
        return :external if enabled? && !owner.start_with?('release:')

        origin = enabled? ? :inherited : :created
        FileUtils.mkdir_p(File.dirname(@update_marker), mode: 0o755)
        write_file(@update_marker, "release:#{release_id}\n")
        write_flag("release:#{release_id}")
        log("update started (#{origin}) #{@path}")
        origin
      end

      # 停止を続けたまま、計画的なアップデートの表示をやめる。
      def interrupt_update
        return unless File.exist?(@update_marker)

        FileUtils.rm_f(@update_marker)
        log('update interrupted; showing maintenance')
      end

      def enabled?
        File.file?(@path)
      end

      def kind
        return unless enabled?

        File.file?(@update_marker) ? 'update' : 'maintenance'
      end

      private

      # owner のない flag は、旧バージョンか手作業で作られたもの。勝手に解除しないよう運用者のものとして扱う。
      def owner
        File.read(@path)[/^owner=(.+)$/, 1] || MANUAL
      end

      def write_flag(owner)
        write_file(@path, "enabled_at=#{Time.now.iso8601}\nowner=#{owner}\n")
      end

      def write_file(path, content)
        FileUtils.mkdir_p(File.dirname(path))
        temp = "#{path}.tmp.#{Process.pid}"
        File.write(temp, content, mode: 'w', perm: 0o644)
        File.rename(temp, path)
      ensure
        FileUtils.rm_f(temp) if temp
      end

      def log(message)
        @logger.puts("[MAINTENANCE] #{message}")
        true
      end
    end
  end
end
