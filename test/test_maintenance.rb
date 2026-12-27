# frozen_string_literal: true

require 'digest'
require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require_relative '../lib/mitsubachi_infra/command_runner'
require_relative '../lib/mitsubachi_infra/deployment/maintenance'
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

class MaintenanceStateTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @flag = File.join(@dir, 'maintenance.enabled')
    @marker = File.join(@dir, 'run', 'update')
    @maintenance = build
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_リリースによる停止だけをアップデートとして扱う
    assert_equal :created, @maintenance.begin_update('r1')
    assert_equal 'update', @maintenance.kind
    @maintenance.disable
    assert_nil @maintenance.kind
    refute_path_exists @marker

    @maintenance.enable
    assert_equal 'maintenance', @maintenance.kind
  end

  def test_運用者が始めた停止と旧形式のflagはリリースが引き取らない
    @maintenance.enable
    assert_equal :external, @maintenance.begin_update('r1')
    assert_equal 'maintenance', @maintenance.kind

    File.write(@flag, "enabled_at=2026-01-01T00:00:00+09:00\n")
    assert_equal :external, @maintenance.begin_update('r1')
  end

  def test_失敗したリリースの停止は次のリリースが引き継ぎ運用者が引き取れる
    @maintenance.begin_update('r1')
    @maintenance.interrupt_update
    assert_equal 'maintenance', @maintenance.kind
    assert_equal :inherited, @maintenance.begin_update('r2')

    @maintenance.enable
    assert_equal 'maintenance', @maintenance.kind
    assert_equal :external, @maintenance.begin_update('r3')
  end

  def test_残ったmarkerだけでは停止と判定せず再起動で消えた場合は通常の停止になる
    @maintenance.begin_update('r1')
    FileUtils.rm_f(@marker)
    assert_equal 'maintenance', @maintenance.kind

    FileUtils.rm_f(@flag)
    File.write(@marker, '')
    refute @maintenance.enabled?
    @maintenance.enable
    assert_equal 'maintenance', @maintenance.kind
  end

  def test_dry_runでは状態を変えない
    build(dry_run: true).enable
    refute @maintenance.enabled?
    @maintenance.enable
    build(dry_run: true).disable
    assert @maintenance.enabled?
  end

  private

  def build(dry_run: false)
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: dry_run)
    MitsubachiInfra::Deployment::Maintenance.new(path: @flag, update_marker: @marker, runner: runner,
                                                 logger: StringIO.new)
  end
end
