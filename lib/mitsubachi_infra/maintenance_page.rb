# frozen_string_literal: true

require 'digest'
require 'erb'
require 'fileutils'

module MitsubachiInfra
  # Nginx が直接配信する停止中の画面。Rails とフロントエンドのリリースのどちらが壊れていても表示できるよう、
  # 画像・書体・CSS を1つの HTML に埋め込み、リリースの外へ配置する。
  class MaintenancePage
    HEADINGS = { 'maintenance' => 'メンテナンス中です。', 'update' => 'アップデート中です。' }.freeze
    WAIT = 'しばらくお待ちください。'
    MIME_TYPES = { '.webp' => 'image/webp', '.woff2' => 'font/woff2' }.freeze

    # この画面には入力がないので、停止が終わったら自動で開き直す。
    # 開いていた URL には招待コードなどが含まれうるため、確認には「/」だけを使う。
    # HTTP で開いた場合、復帰後の「/」は HTTPS への転送になる。
    SCRIPT = <<~JS
      (function check() {
        setTimeout(function () {
          fetch("/", { method: "HEAD", cache: "no-store", redirect: "manual" }).then(function (response) {
            if (response.ok || response.type === "opaqueredirect") location.reload();
            else check();
          }, check);
        }, 6000 + Math.random() * 4000);
      })();
    JS

    # 停止フラグと同じ、どのリリースにも属さない場所に置く。
    def self.directory(config)
      File.join(File.dirname(config.fetch('release').fetch('maintenance_flag')), 'maintenance-page')
    end

    def initialize(repo_root:, runner:, logger: $stderr)
      @source = File.join(repo_root, 'templates', 'maintenance')
      @runner = runner
      @logger = logger
    end

    def render(kind)
      heading = HEADINGS.fetch(kind)
      ERB.new(File.read(File.join(@source, 'page.html.erb'), encoding: 'UTF-8'), trim_mode: '-')
         .result(binding)
    end

    def install(directory)
      return @logger.puts("[DRY-RUN] write maintenance pages -> #{directory}") if @runner.dry_run

      pages = HEADINGS.keys.to_h { |kind| [File.join(directory, "#{kind}.html"), render(kind)] }
      pages.reject! { |path, content| File.file?(path) && File.binread(path) == content.b }
      return if pages.empty?

      FileUtils.mkdir_p(directory, mode: 0o755)
      pages.each { |path, content| replace(path, content) }
      @logger.puts("[MAINTENANCE] installed pages -> #{directory}")
    end

    def asset(name)
      data = [File.binread(File.join(@source, name))].pack('m0')
      "data:#{MIME_TYPES.fetch(File.extname(name))};base64,#{data}"
    end

    private

    def script_hash
      "sha256-#{Digest::SHA256.base64digest(SCRIPT)}"
    end

    # 表示の途中で書き換わっても、欠けた HTML を返さない。
    def replace(path, content)
      temp = "#{path}.tmp.#{Process.pid}"
      File.binwrite(temp, content)
      File.chmod(0o644, temp)
      File.rename(temp, path)
    ensure
      FileUtils.rm_f(temp) if temp
    end
  end
end
