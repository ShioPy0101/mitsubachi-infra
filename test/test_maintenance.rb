# frozen_string_literal: true

require 'digest'
require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require_relative '../lib/mitsubachi_infra/command_runner'
require_relative '../lib/mitsubachi_infra/maintenance_page'

class MaintenancePageTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def test_状態ごとの文言だけを表示しほかのファイルを参照しない
    { 'update' => 'アップデート中です。', 'maintenance' => 'メンテナンス中です。' }.each do |kind, heading|
      html = page.render(kind)
      assert_equal "#{heading}\nしばらくお待ちください。", html[%r{<main>(.*)</main>}m, 1].gsub(/<[^>]+>/, '').strip
      assert_empty html.scan(/(?:src|href)="(?!data:)[^"]+"|url\("(?!data:)[^"]+"\)/)
    end
    refute_includes page.render('maintenance'), 'アップデート'
  end

  def test_埋め込んだscriptだけをCSPで許可する
    html = page.render('update')
    script = html[%r{<script>(.*)</script>}m, 1]
    assert_includes html, "script-src 'sha256-#{Digest::SHA256.base64digest(script)}'"
  end

  def test_配置は変更があるときだけ書き込みdry_runでは書き込まない
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'pages')
      page(dry_run: true).install(target)
      refute_path_exists target

      page.install(target)
      path = File.join(target, 'update.html')
      assert_equal 0o644, File.stat(path).mode & 0o777
      before = File.stat(path).ino
      page.install(target)
      assert_equal before, File.stat(path).ino
    end
  end

  private

  def page(dry_run: false)
    logger = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: logger, dry_run: dry_run)
    MitsubachiInfra::MaintenancePage.new(repo_root: ROOT, runner: runner, logger: logger)
  end
end
