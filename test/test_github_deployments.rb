# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'stringio'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__) unless defined?(ROOT)
$LOAD_PATH.unshift(File.join(ROOT, 'lib')) unless $LOAD_PATH.include?(File.join(ROOT, 'lib'))

require 'mitsubachi_infra/configuration'
require 'mitsubachi_infra/deployment/github_deployments'

class GithubDeploymentsTest < Minitest::Test
  class Client
    attr_reader :requests

    def initialize(responses = nil)
      @requests = []
      @responses = responses
      @next_id = 100
    end

    def post(path, body)
      @requests << [path, body]
      return @responses.shift if @responses

      path.end_with?('/statuses') ? [201, { 'id' => 1 }] : [201, { 'id' => (@next_id += 1) }]
    end
  end

  SHA_A = 'a' * 40
  SHA_B = 'b' * 40

  def setup
    @root = Dir.mktmpdir
    @token_file = File.join(@root, 'token')
    @logger = StringIO.new
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def config(overrides = {})
    MitsubachiInfra::Configuration.new('/missing', validate: false, data: {
      'github_deployments' => { 'token_file' => @token_file }.merge(overrides)
    })
  end

  def components
    {
      'backend' => { repository: 'git@github.com:ShioPy0101/mitsubachi-ruby.git', sha: SHA_A, ref: 'main' },
      'frontend' => { repository: 'https://github.com/ShioPy0101/mitsubachi-front', sha: SHA_B, ref: 'main' }
    }
  end

  def test_成功時は各リポジトリへDeploymentと成功ステータスを作成する
    client = Client.new
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger, client: client)
    results = recorder.record(components: components, release_id: 'rel-1')

    assert_equal %w[recorded recorded], results.map { |r| r[:status] }
    paths = client.requests.map(&:first)
    assert_equal ['/repos/ShioPy0101/mitsubachi-ruby/deployments',
                  '/repos/ShioPy0101/mitsubachi-ruby/deployments/101/statuses',
                  '/repos/ShioPy0101/mitsubachi-front/deployments',
                  '/repos/ShioPy0101/mitsubachi-front/deployments/102/statuses'], paths
    created = client.requests.first.last
    assert_equal SHA_A, created[:ref]
    assert_equal 'production', created[:environment]
    assert_equal [], created[:required_contexts]
    assert_equal false, created[:auto_merge]
    assert_equal 'rel-1', created[:payload][:release_id]
    assert_equal 'success', client.requests[1].last[:state]
  end

  def test_APIが失敗しても例外を出さず失敗として記録する
    client = Client.new([[403, { 'message' => 'Resource not accessible' }], [201, { 'id' => 7 }], [201, {}]])
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger, client: client)
    results = recorder.record(components: components, release_id: 'rel-1')

    assert_equal 'failed', results[0][:status]
    assert_match(/HTTP 403/, results[0][:error])
    assert_equal 'recorded', results[1][:status]
    assert_match(/WARN/, @logger.string)
  end

  def test_通信例外も例外を出さず失敗として記録する
    client = Object.new
    client.define_singleton_method(:post) { |*| raise Errno::ECONNREFUSED }
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger, client: client)
    results = recorder.record(components: components.slice('backend'), release_id: 'rel-1')

    assert_equal 'failed', results[0][:status]
  end

  def test_トークンファイルが無い場合は記録をスキップする
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger)
    results = recorder.record(components: components, release_id: 'rel-1')

    assert_equal %w[skipped skipped], results.map { |r| r[:status] }
    assert_equal 'token file not found', results[0][:reason]
  end

  def test_トークンファイルが他ユーザーから読める場合はスキップする
    File.write(@token_file, "secret-token\n")
    File.chmod(0o644, @token_file)
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger)
    results = recorder.record(components: components, release_id: 'rel-1')

    assert_equal 'token file permissions are too open', results[0][:reason]
    refute_match(/secret-token/, @logger.string)
  end

  def test_無効化されている場合とdry_runでは通信しない
    client = Client.new
    disabled = MitsubachiInfra::Deployment::GithubDeployments.new(config: config('enabled' => false),
                                                                  logger: @logger, client: client)
    assert_equal 'disabled', disabled.record(components: components, release_id: 'r')[0][:reason]
    dry = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger, client: client,
                                                             dry_run: true)
    assert_equal 'dry_run', dry.record(components: components, release_id: 'r')[0][:reason]
    assert_empty client.requests
  end

  def test_GitHub以外のリポジトリやSHA不明はスキップする
    client = Client.new
    recorder = MitsubachiInfra::Deployment::GithubDeployments.new(config: config, logger: @logger, client: client)
    results = recorder.record(components: {
      'backend' => { repository: 'git@gitlab.com:x/y.git', sha: SHA_A },
      'frontend' => { repository: 'git@github.com:x/y.git', sha: nil }
    }, release_id: 'r')

    assert_equal ['not a GitHub repository', 'commit SHA is unknown'], results.map { |r| r[:reason] }
    assert_empty client.requests
  end

  def test_設定検証は不正なenvironmentとtoken_fileを拒否する
    base = { 'deployment_mode' => 'lan', 'server_ip' => '192.168.1.50' }
    assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: base.merge('github_deployments' => { 'environment' => 'prod uction' }))
    end
    assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: base.merge('github_deployments' => { 'token_file' => 'relative' }))
    end
    assert MitsubachiInfra::Configuration.new('/missing', data: base)
  end
end
