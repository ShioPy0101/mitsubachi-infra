# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'stringio'
require 'tmpdir'
require_relative '../lib/mitsubachi_infra/command_runner'
require_relative '../lib/mitsubachi_infra/configuration'
require_relative '../lib/mitsubachi_infra/deployment/release'

# git は本物を使い、bundle と npm だけを代役にする。
class ReleasePrepareTest < Minitest::Test
  class Runner
    attr_accessor :dry_run, :node_version, :bundle_complete
    attr_reader :commands

    def initialize
      @commands = []
      @node_version = 'v22.1.0'
      @bundle_complete = true
    end

    def run(*command, **) = (FileUtils.mkdir_p(command.drop(7)) if command[0, 2] == %w[install -d]) && result

    def deploy(*command, chdir: nil, env: {}, **)
      @commands << command
      case command
      # rbenv 自体の取得は、このテストの対象ではない。
      in ['git', *arguments] if arguments.none? { |argument| argument.include?('rbenv') } then execute(command, chdir)
      in ['node' | 'npm', '--version'] then result(node_version)
      in ['bundle', 'check'] then result(status: bundle_complete ? 0 : 1)
      in %w[npm run build]
        FileUtils.mkdir_p(File.join(chdir, 'dist'))
        File.write(File.join(chdir, 'dist', 'index.html'), env.fetch('VITE_API_BASE_URL'))
        result
      else result
      end
    end

    private

    def execute(command, chdir)
      stdout, stderr, status = Open3.capture3(*command, **(chdir ? { chdir: chdir } : {}))
      raise MitsubachiInfra::Error, stderr unless status.success?

      result(stdout)
    end

    def result(stdout = '', status: 0)
      MitsubachiInfra::CommandRunner::Result.new(stdout: stdout, stderr: '', status: status)
    end
  end

  def setup
    @dir = Dir.mktmpdir
    @source = File.join(@dir, 'source')
    commit('.ruby-version' => "3.4.12\n", 'app.rb' => '1', 'log/.keep' => '', 'tmp/.keep' => '')
    @frontend_env = File.join(@dir, 'frontend.env')
    File.write(@frontend_env, "VITE_API_BASE_URL=http://192.168.1.2\n")
    File.write(File.join(@dir, 'rails.env'), '')
    @config = MitsubachiInfra::Configuration.new(data: {
      'server_ip' => '192.168.1.2',
      'backend' => { 'repository' => @source }, 'frontend' => { 'repository' => @source },
      'paths' => { 'rails_root' => File.join(@dir, 'backend'), 'frontend_root' => File.join(@dir, 'frontend'),
                   'rails_env' => File.join(@dir, 'rails.env'), 'frontend_env' => @frontend_env }
    })
    @runner = Runner.new
    @release = MitsubachiInfra::Deployment::Release.new(config: @config, runner: @runner, logger: StringIO.new)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_バックエンドは同じ内容なら作り直さず起動だけを確かめる
    first = prepare(:backend, 'r1')
    refute first.reused?
    commit(message: 'empty')
    @runner.commands.clear

    second = prepare(:backend, 'r2', activate: false)
    assert_equal [first.path, true], [second.path, second.reused?]
    refute_equal first.revision, second.revision
    refute_path_exists File.join(@dir, 'backend', 'releases', 'r2')
    refute_includes @runner.commands, %w[bundle install]
    assert(@runner.commands.any? { |command| command.include?('Rails.application.eager_load!') })
  end

  def test_バックエンドは内容や成果物が変わっていれば作り直す
    first = prepare(:backend, 'r1')
    @runner.bundle_complete = false
    assert_equal 'current bundle is incomplete', prepare(:backend, 'r2', activate: false).rebuild_reason
    @runner.bundle_complete = true
    File.write(File.join(first.path, 'app.rb'), 'edited on the server')
    assert_equal 'current release was modified', prepare(:backend, 'r3').rebuild_reason
    commit('app.rb' => '2')
    assert_equal 'changed: tree', prepare(:backend, 'r4').rebuild_reason
  end

  def test_フロントエンドはソースが同じでも設定やツールが変われば作り直す
    first = prepare(:frontend, 'r1')
    assert prepare(:frontend, 'r2', activate: false).reused?

    @runner.node_version = 'v22.2.0'
    assert_equal 'changed: node, npm', prepare(:frontend, 'r3', activate: false).rebuild_reason
    @runner.node_version = 'v22.1.0'
    File.write(@frontend_env, "VITE_API_BASE_URL=http://192.168.1.3\n")
    assert_equal 'changed: build_env', prepare(:frontend, 'r4', activate: false).rebuild_reason
    File.write(@frontend_env, "VITE_API_BASE_URL=http://192.168.1.2\n")
    FileUtils.rm_rf(File.join(first.path, 'dist'))
    assert_includes prepare(:frontend, 'r5', activate: false).rebuild_reason, 'build output is invalid'
  end

  def test_準備で起動するコマンドだけ優先度を下げる
    skip 'スレッド単位の優先度は Linux だけ' unless RUBY_PLATFORM.include?('linux')
    before = Process.getpriority(Process::PRIO_PROCESS, 0)
    child = nil
    report = MitsubachiInfra::Deployment::ReleaseReport.new(release_id: 'r', root: @dir, backend_ref: 'b',
                                                            frontend_ref: 'f')
    @release.send(:run_parallel, report, { 'x' => -> { child = Open3.capture2('nice').first.to_i } }, limit: 2,
                                                                                                     background: true)
    assert_equal [before, 10].max, child
    assert_equal before, Process.getpriority(Process::PRIO_PROCESS, 0)
  end

  private

  def prepare(name, id, activate: true)
    prepared = @release.send(:"prepare_#{name}", id, 'main')
    @release.send(:"#{name}_manager").activate(prepared.path) if activate
    prepared
  end

  def commit(message: 'change', **files)
    files.each do |path, content|
      target = File.join(@source, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, content)
    end
    git = ['git', '-C', @source, '-c', 'user.name=t', '-c', 'user.email=t@example.com']
    [%w[init -q -b main], %w[add -A], ['commit', '-q', '--allow-empty', '-m', message]].each do |arguments|
      output, status = Open3.capture2e(*git, *arguments)
      raise output unless status.success?
    end
  end
end
