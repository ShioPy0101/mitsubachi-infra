# frozen_string_literal: true

require 'minitest/autorun'
require 'erb'
require 'stringio'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'

ROOT = File.expand_path('..', __dir__)
$LOAD_PATH.unshift(File.join(ROOT, 'lib'))

require 'mitsubachi_infra/command_runner'
require 'mitsubachi_infra/configuration'
require 'mitsubachi_infra/cli'
require 'mitsubachi_infra/env_templates'
require 'mitsubachi_infra/frontend_env'
require 'mitsubachi_infra/health_check'
require 'mitsubachi_infra/installer'
require 'mitsubachi_infra/nginx'
require 'mitsubachi_infra/node_runtime'
require 'mitsubachi_infra/deployment/release_manager'
require 'mitsubachi_infra/errors'
require 'mitsubachi_infra/production'
require 'mitsubachi_infra/postgresql_wal_archive'
require 'mitsubachi_infra/rails_command'
require 'mitsubachi_infra/systemd'

class MitsubachiInfraTest < Minitest::Test
  def test_ai環境の検証と秘密値を表示しない配置
    Dir.mktmpdir do |dir|
      example = File.join(ROOT, 'env/audio-worker.env.example')
      source = File.join(dir, 'input.env')
      destination = File.join(dir, 'audio-worker.env')
      token = 'ac' * 32
      content = File.read(example).sub('REPLACE_PASSWORD', 'private%23value')
                                  .sub('REPLACE_WITH_64_LOWERCASE_HEX_CHARACTERS', token)
      File.write(source, content, perm: 0o600)
      runner = RecordingRunner.new(dry_run: true)
      logger = StringIO.new
      environment = MitsubachiInfra::AudioWorkerEnvironment.new(runner: runner, logger: logger, path: destination)

      environment.configure(source)
      refute_path_exists destination
      assert_empty runner.commands

      runner.dry_run = false
      environment.configure(source)
      installed = File.read(destination)
      assert_equal 0o600, File.stat(destination).mode & 0o777
      assert_includes installed, 'private%23value'
      assert_includes installed, "MITSUBACHI_AI_GATEWAY_TOKEN=#{token}"
      refute_includes logger.string, 'private%23value'
      refute_includes logger.string, token
      assert_includes runner.commands, ['chown', 'root:root', destination]

      File.open(source, 'a') { |file| file.puts 'DEVKIT_GATEWAY_TOKEN=private-value' }
      error = assert_raises(MitsubachiInfra::ValidationError) { environment.configure(source) }
      refute_includes error.message, 'private-value'
      assert_equal installed, File.read(destination)
    end
  end

  def test_ai環境は未設定と不正なトークンと旧証明書設定を拒否する
    Dir.mktmpdir do |dir|
      source = File.join(dir, 'input.env')
      example = File.read(File.join(ROOT, 'env/audio-worker.env.example'))
      token_line = example.lines.find { |line| line.start_with?('MITSUBACHI_AI_GATEWAY_TOKEN=') }
      logger = StringIO.new
      environment = MitsubachiInfra::AudioWorkerEnvironment.new(runner: RecordingRunner.new(dry_run: true),
                                                                logger: logger)
      [
        example.delete_suffix(token_line),
        example.sub(token_line, "MITSUBACHI_AI_GATEWAY_TOKEN=secret-invalid\n"),
        example.sub(token_line, "MITSUBACHI_AI_GATEWAY_TOKEN=#{'a' * 64}\n") +
          "MITSUBACHI_AI_CLIENT_CERT=/private/legacy.pem\n"
      ].each do |input|
        File.write(source, input, perm: 0o600)
        error = assert_raises(MitsubachiInfra::ValidationError) { environment.configure(source) }
        refute_includes error.message, 'secret-invalid'
        refute_includes error.message, '/private/legacy.pem'
      end
      assert_empty logger.string
    end
  end

  def test_ai環境は共有ファイルとシンボリックリンクを拒否する
    Dir.mktmpdir do |dir|
      source = File.join(dir, 'input.env')
      link = File.join(dir, 'link.env')
      File.write(source, File.read(File.join(ROOT, 'env/audio-worker.env.example')), perm: 0o644)
      File.symlink(source, link)
      environment = MitsubachiInfra::AudioWorkerEnvironment.new(runner: RecordingRunner.new(dry_run: true),
                                                                logger: StringIO.new)

      assert_raises(MitsubachiInfra::ValidationError) { environment.configure(source) }
      File.chmod(0o600, source)
      assert_raises(MitsubachiInfra::ValidationError) { environment.configure(link) }
    end
  end

  class RecordingRunner
    attr_reader :commands
    attr_accessor :dry_run

    def initialize(dry_run: false)
      @dry_run = dry_run
      @commands = []
    end

    def run(*command, **_options)
      @commands << command.flatten.map(&:to_s)
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    def deploy(*command, **options)
      run(*command, **options)
    end
  end

  class FakeHealth
    attr_reader :calls

    def initialize(error: nil)
      @error = error
      @calls = []
    end

    def check!(url, **options)
      @calls << [url, options]
      raise @error if @error

      true
    end
  end

  class NodeRunner < RecordingRunner
    def initialize(node_stdout:)
      super()
      @node_stdout = Array(node_stdout)
    end

    def run(*command, **options)
      argv = command.flatten.map(&:to_s)
      @commands << argv
      if argv == %w[node --version]
        stdout = @node_stdout.length > 1 ? @node_stdout.shift : @node_stdout.first
        return MitsubachiInfra::CommandRunner::Result.new(stdout: stdout.to_s, stderr: '', status: stdout ? 0 : 1)
      end
      return MitsubachiInfra::CommandRunner::Result.new(stdout: '10.0.0', stderr: '', status: 0) if argv == %w[npm --version]

      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end
  end

  class OptionRecordingRunner < RecordingRunner
    attr_reader :calls

    def initialize
      super
      @calls = []
    end

    def deploy(*command, **options)
      @calls << [command.flatten.map(&:to_s), options]
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end
  end

  class FrontendDeployRunner < OptionRecordingRunner
    def initialize(fail_build: false, dry_run: true)
      super()
      @fail_build = fail_build
      @dry_run = dry_run
    end

    def deploy(*command, **options)
      argv = command.flatten.map(&:to_s)
      @calls << [argv, options]
      @commands << argv
      if @fail_build && argv == %w[npm run build]
        raise MitsubachiInfra::CommandError.new(command: argv, status: 1, stdout: '', stderr: 'build failed')
      end

      MitsubachiInfra::CommandRunner::Result.new(stdout: command_stdout(argv), stderr: '', status: 0)
    end

    def command_stdout(argv)
      return 'abcdef1234567890' if argv.include?('rev-parse')

      ''
    end
  end

  class NginxFilesystemRunner
    attr_reader :commands
    attr_accessor :dry_run

    def initialize(nginx_statuses: [0], dry_run: false)
      @nginx_statuses = nginx_statuses.dup
      @dry_run = dry_run
      @commands = []
    end

    def run(*command, allow_failure: false, **_options)
      argv = command.flatten.map(&:to_s)
      @commands << argv
      return nginx_result(allow_failure: allow_failure) if argv[0, 2] == %w[nginx -t]

      apply_filesystem_command(argv) unless dry_run
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    def mask(text)
      text.to_s
    end

    private

    def nginx_result(allow_failure:)
      status = @nginx_statuses.length > 1 ? @nginx_statuses.shift : @nginx_statuses.first
      result = MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: nginx_stderr(status), status: status)
      raise MitsubachiInfra::CommandError.new(command: %w[nginx -t], status: status, stdout: '', stderr: result.stderr) if status != 0 && !allow_failure

      result
    end

    def nginx_stderr(status)
      return '' if status.zero?

      'nginx: [emerg] duplicate default server'
    end

    def apply_filesystem_command(argv)
      if argv[0, 7] == ['install', '-o', 'root', '-g', 'root', '-m', '0644']
        FileUtils.mkdir_p(File.dirname(argv[8]))
        FileUtils.cp(argv[7], argv[8])
      elsif argv[0, 7] == ['install', '-d', '-o', 'root', '-g', 'root', '-m', '0755']
        argv[7..].each { |path| FileUtils.mkdir_p(path) }
      elsif argv[0, 2] == ['cp', '-a']
        FileUtils.mkdir_p(File.dirname(argv[3]))
        FileUtils.cp(argv[2], argv[3])
      elsif argv[0, 2] == ['rm', '-f']
        FileUtils.rm_f(argv[2])
      elsif argv[0, 2] == ['ln', '-sfn']
        FileUtils.mkdir_p(File.dirname(argv[3]))
        FileUtils.rm_f(argv[3])
        FileUtils.ln_sf(argv[2], argv[3])
      elsif argv[0, 2] == ['mv', '-f']
        FileUtils.mkdir_p(File.dirname(argv[3]))
        FileUtils.mv(argv[2], argv[3])
      end
    end
  end

  class FakeNginxForHttps
    attr_reader :installs, :reloads, :tests

    def initialize(test_status: 0)
      @test_status = test_status
      @installs = []
      @reloads = 0
      @tests = 0
    end

    def install(mode:, **_options)
      @installs << mode
    end

    def test!
      @tests += 1
      raise MitsubachiInfra::CommandError.new(command: %w[nginx -t], status: @test_status,
                                              stdout: '', stderr: 'nginx failed') unless @test_status.zero?
    end

    def test_result
      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: @test_status)
    end

    def reload
      @reloads += 1
    end
  end

  class FakeDnsResolver
    def initialize(a: ['203.0.113.10'], aaaa: [])
      @a = a
      @aaaa = aaaa
    end

    def getresources(_host, type)
      addresses = type == Resolv::DNS::Resource::IN::AAAA ? @aaaa : @a
      addresses.map { |address| Struct.new(:address).new(address) }
    end
  end

  class HttpsRunner < RecordingRunner
    attr_accessor :issuer, :san_hosts, :expired, :modulus_match

    def initialize(dry_run: false, issuer: 'issuer=R3', san_hosts: %w[mitsubachi.shiosalt.com mitsubachi-api.shiosalt.com],
                   expired: false, modulus_match: true, checkend_statuses: nil, issuer_after_certbot: nil,
                   force_reissue: false)
      super(dry_run: dry_run)
      @issuer = issuer
      @san_hosts = san_hosts
      @expired = expired
      @modulus_match = modulus_match
      @checkend_statuses = checkend_statuses&.dup
      @issuer_after_certbot = issuer_after_certbot
      @force_reissue = force_reissue
      @obtained_hosts = {}
    end

    def run(*command, allow_failure: false, **_options)
      argv = command.flatten.map(&:to_s)
      @commands << argv
      result = command_result(argv)
      result
    end

    def command_result(argv)
      return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0) if argv == %w[ss -ltnp]
      if argv[0] == 'certbot'
        host = argv[argv.index('--cert-name') + 1] if argv.include?('--cert-name')
        @obtained_hosts[host] = true if host
        return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
      end
      return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0) if argv[0] == 'install'
      return MitsubachiInfra::CommandRunner::Result.new(stdout: 'active', stderr: '', status: 0) if argv == %w[systemctl is-active nginx]
      return MitsubachiInfra::CommandRunner::Result.new(stdout: 'enabled', stderr: '', status: 0) if argv == %w[systemctl is-enabled certbot.timer]
      return MitsubachiInfra::CommandRunner::Result.new(stdout: 'active', stderr: '', status: 0) if argv == %w[systemctl is-active certbot.timer]
      return openssl_result(argv) if argv[0] == 'openssl'
      return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0) if argv[0] == 'curl'
      return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0) if argv[0] == 'systemctl'

      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    def openssl_result(argv)
      if argv.include?('-checkend')
        status = if @checkend_statuses
                   @checkend_statuses.length > 1 ? @checkend_statuses.shift : @checkend_statuses.first
                 elsif @force_reissue && !@obtained_hosts[host_from_path(argv)]
                   1
                 else
                   @expired ? 1 : 0
                 end
        return MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: status)
      end
      if argv.include?('subjectAltName') && !argv.include?('-subject')
        san = @san_hosts.map { |host| "DNS:#{host}" }.join(', ')
        return MitsubachiInfra::CommandRunner::Result.new(stdout: "X509v3 Subject Alternative Name:\n    #{san}\n",
                                                          stderr: '', status: 0)
      end
      if argv.include?('-issuer') && !argv.include?('-subject')
        return MitsubachiInfra::CommandRunner::Result.new(stdout: "#{issuer_for(host_from_path(argv))}\n",
                                                          stderr: '', status: 0)
      end

      if argv.include?('-modulus')
        key = argv[1] == 'rsa'
        modulus = key && !@modulus_match ? 'Modulus=def' : 'Modulus=abc'
        return MitsubachiInfra::CommandRunner::Result.new(stdout: "#{modulus}\n", stderr: '', status: 0)
      end
      if argv.include?('-subject') && argv.include?('-dates')
        san = @san_hosts.map { |host| "DNS:#{host}" }.join(', ')
        text = "subject=CN=mitsubachi\n#{issuer_for(host_from_path(argv))}\nnotBefore=Jan  1 00:00:00 2026 GMT\nnotAfter=Jan  1 00:00:00 2030 GMT\nX509v3 Subject Alternative Name:\n    #{san}\n"
        return MitsubachiInfra::CommandRunner::Result.new(stdout: text, stderr: '', status: 0)
      end

      MitsubachiInfra::CommandRunner::Result.new(stdout: '', stderr: '', status: 0)
    end

    def issuer_for(host)
      return @issuer_after_certbot if host && @issuer_after_certbot && @obtained_hosts[host]

      @issuer
    end

    def host_from_path(argv)
      path = argv[argv.index('-in') + 1] if argv.include?('-in')
      return nil unless path

      File.basename(File.dirname(path))
    end
  end

  class WalArchiveRunner < RecordingRunner
    attr_reader :restarts

    def initialize(cluster_output:, settings:, archiver_stats: nil, after_restart_settings: nil, dry_run: false,
                   fail_config_check: false, verifybackup_status: 0, basebackup_status: 0, findmnt_status: 0,
                   postgres_write_status: 0)
      super(dry_run: dry_run)
      @cluster_output = cluster_output
      @settings = settings.dup
      @after_restart_settings = after_restart_settings
      @fail_config_check = fail_config_check
      @verifybackup_status = verifybackup_status
      @basebackup_status = basebackup_status
      @findmnt_status = findmnt_status
      @postgres_write_status = postgres_write_status
      @archiver_stats = archiver_stats || {
        'archived_count' => '0',
        'failed_count' => '0',
        'last_archived_wal' => '',
        'last_archived_time' => '',
        'last_failed_wal' => '',
        'last_failed_time' => ''
      }
      @restarts = 0
    end

    def run(*command, **options)
      argv = command.flatten.map(&:to_s)
      @commands << argv
      return result(@cluster_output) if argv == %w[pg_lsclusters --no-header]
      return psql_result(argv) if argv[0, 4] == %w[sudo -u postgres psql]
      if argv[0, 3] == %w[sudo -u postgres] && (argv[3] == 'postgres' || argv[3].end_with?('/bin/postgres'))
        raise MitsubachiInfra::CommandError.new(command: argv, status: 1, stdout: '', stderr: 'invalid setting') if @fail_config_check

        return result('on')
      end
      if argv[0] == 'findmnt'
        raise MitsubachiInfra::CommandError.new(command: argv, status: @findmnt_status, stdout: '', stderr: 'not mounted') unless @findmnt_status.zero? || options[:allow_failure]

        return result('', status: @findmnt_status, stderr: @findmnt_status.zero? ? '' : 'not mounted')
      end
      if argv[0] == 'install'
        FileUtils.mkdir_p(argv.last) if argv[1] == '-d' && !dry_run
        return result('')
      end
      return result('') if argv[0] == 'chown'
      return result('') if argv[0] == 'chmod'
      return result('') if argv[0] == 'bash'
      if argv[0, 3] == %w[sudo -u postgres] && argv[3] == 'test'
        raise MitsubachiInfra::CommandError.new(command: argv, status: @postgres_write_status, stdout: '', stderr: 'not writable') unless @postgres_write_status.zero?

        return result('')
      end
      if argv[0, 4] == %w[sudo -u postgres pg_basebackup]
        raise MitsubachiInfra::CommandError.new(command: argv, status: @basebackup_status, stdout: '', stderr: 'basebackup failed') unless @basebackup_status.zero?

        return result("pg_basebackup ok\n")
      end
      return result('', status: @verifybackup_status, stderr: @verifybackup_status.zero? ? '' : 'verify failed') if argv[0] == 'pg_verifybackup'
      if argv[0] == 'pg_ctlcluster'
        @restarts += 1
        @settings.merge!(@after_restart_settings) if @after_restart_settings
        return result('')
      end
      if argv[0, 2] == %w[mv -T]
        FileUtils.mv(argv[2], argv[3]) unless dry_run
        return result('')
      end
      if argv[0, 2] == %w[rm -rf]
        FileUtils.rm_rf(argv[2]) unless dry_run
        return result('')
      end
      return result("1G\t#{argv.last}\n") if argv[0] == 'du'
      return result("Filesystem Size Used Avail Use% Mounted on\n/dev/sdx1 1T 100G 900G 10% /mnt/external-hdd\n") if argv[0] == 'df'

      super
    end

    def psql_result(argv)
      sql = argv.last
      if sql.start_with?('SHOW ')
        key = sql.delete_suffix(';').split.last
        return result("16.9\n") if key == 'server_version'

        return result("#{@settings.fetch(key)}\n")
      end
      if sql.start_with?('ALTER SYSTEM SET ')
        match = sql.match(/\AALTER SYSTEM SET ([a-z_]+) = '(.+)';\z/)
        @settings[match[1]] = match[2].gsub("''", "'") if match
        return result('')
      end
      return result("#{@archiver_stats.values_at(*%w[archived_count failed_count last_archived_wal last_archived_time last_failed_wal last_failed_time stats_reset]).join('|')}\n") if sql.include?('FROM pg_stat_archiver')
      return result("0/2000028\n") if sql.include?('pg_current_wal_lsn')
      return result("0/3000028\n") if sql.include?('pg_switch_wal')

      result('')
    end

    def result(stdout, status: 0, stderr: '')
      MitsubachiInfra::CommandRunner::Result.new(stdout: stdout, stderr: stderr, status: status)
    end
  end

  def config_data(overrides = {})
    MitsubachiInfra::Configuration::DEFAULT.merge('server_ip' => '192.168.1.50').merge(overrides)
  end

  def nginx_paths(root)
    {
      nginx_conf: File.join(root, 'nginx.conf'),
      conf_d: File.join(root, 'conf.d'),
      logging_conf: File.join(root, 'conf.d', 'mitsubachi-logging.conf'),
      sites_enabled: File.join(root, 'sites-enabled'),
      target: File.join(root, 'sites-available', 'mitsubachi.conf'),
      enabled: File.join(root, 'sites-enabled', 'mitsubachi.conf'),
      ubuntu_default: File.join(root, 'sites-enabled', 'default'),
      backup_root: File.join(root, 'backups', 'nginx')
    }
  end

  def build_nginx(config, runner, paths, logger: StringIO.new)
    MitsubachiInfra::Nginx.new(config: config, runner: runner, repo_root: ROOT, logger: logger, **paths)
  end

  def prepare_nginx_tree(root)
    paths = nginx_paths(root)
    FileUtils.mkdir_p([paths[:conf_d], paths[:sites_enabled], File.dirname(paths[:target])])
    File.write(paths[:nginx_conf], "events {}\nhttp { include #{paths[:conf_d]}/*; include #{paths[:sites_enabled]}/*; }\n")
    paths
  end

  def certbot_for(config, runner:, nginx: FakeNginxForHttps.new, health: FakeHealth.new, live_root: nil,
                  resolver: FakeDnsResolver.new, logger: StringIO.new)
    kwargs = {
      config: config,
      runner: runner,
      nginx: nginx,
      health: health,
      logger: logger,
      resolver: resolver
    }
    kwargs[:letsencrypt_live] = live_root if live_root
    MitsubachiInfra::Certbot.new(**kwargs)
  end

  def write_fake_certs(live_root, hosts = %w[mitsubachi.shiosalt.com mitsubachi-api.shiosalt.com])
    hosts.each do |host|
      dir = File.join(live_root, host)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'fullchain.pem'), "cert #{host}\n")
      File.write(File.join(dir, 'privkey.pem'), "key #{host}\n")
    end
  end

  def write_frontend_env(config, value)
    path = config.fetch('paths').fetch('frontend_env')
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "VITE_API_BASE_URL=#{value}\n")
  end

  def wal_config(root, overrides = {})
    mount = File.join(root, 'external-hdd')
    data = config_data(
      'postgresql' => {
        'wal_archive' => {
          'mount_point' => mount,
          'root_directory' => File.join(mount, 'mitsubachi', 'postgresql'),
          'archive_directory' => File.join(mount, 'mitsubachi', 'postgresql', 'wal-archive'),
          'base_backup_directory' => File.join(mount, 'mitsubachi', 'postgresql', 'base-backups'),
          'scripts_directory' => File.join(mount, 'mitsubachi', 'postgresql', 'scripts'),
          'archive_script' => File.join(root, 'usr', 'local', 'lib', 'mitsubachi-infra', 'postgresql', 'archive-wal'),
          'version' => nil,
          'cluster' => nil,
          'archive_timeout' => '300s',
          'base_backup_retention_days' => 30,
          'minimum_base_backups' => 2
        }.merge(overrides)
      }
    )
    MitsubachiInfra::Configuration.new('/missing', data: data)
  end

  def wal_settings(root, archive_command: '')
    pg_root = File.join(root, 'postgresql', '16', 'main')
    FileUtils.mkdir_p([File.join(pg_root, 'conf.d'), File.join(root, 'pgdata', 'pg_wal')])
    File.write(File.join(pg_root, 'postgresql.conf'), "include_dir = 'conf.d'\n")
    {
      'data_directory' => File.join(root, 'pgdata'),
      'config_file' => File.join(pg_root, 'postgresql.conf'),
      'hba_file' => File.join(pg_root, 'pg_hba.conf'),
      'wal_level' => 'replica',
      'archive_mode' => archive_command.empty? ? 'off' : 'on',
      'archive_command' => archive_command,
      'archive_timeout' => '300s',
      'archive_library' => ''
    }
  end

  def write_archive_script_fixture(root, config)
    script_path = File.join(root, 'archive-wal')
    content = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                        logger: StringIO.new).archive_script_content
    File.write(script_path, content)
    FileUtils.chmod(0o755, script_path)
    fake_bin = File.join(root, 'fake-bin')
    FileUtils.mkdir_p(fake_bin)
    fake_mountpoint = File.join(fake_bin, 'mountpoint')
    File.write(fake_mountpoint, "#!/usr/bin/env bash\nexit 0\n")
    FileUtils.chmod(0o755, fake_mountpoint)
    [script_path, fake_bin]
  end

  def patch_file_singleton(method_name, replacement)
    patch_singleton(File, method_name, replacement) { yield }
  end

  def patch_singleton(receiver, method_name, replacement)
    singleton = receiver.singleton_class
    original_name = :"mitsubachi_original_#{method_name}"
    singleton.alias_method(original_name, method_name)
    original = receiver.method(original_name)
    receiver.define_singleton_method(method_name) do |*args|
      replacement.call(original, *args)
    end
    yield
  ensure
    if singleton&.method_defined?(original_name)
      singleton.alias_method(method_name, original_name)
      singleton.remove_method(original_name)
    end
  end

  def with_fixed_random_hex(value)
    patch_singleton(SecureRandom, :hex, ->(_original, _length = nil) { value }) { yield }
  end

  def without_self_update_marker
    previous = ENV.delete(MitsubachiInfra::Installer::SELF_UPDATE_ENV)
    yield
  ensure
    ENV[MitsubachiInfra::Installer::SELF_UPDATE_ENV] = previous if previous
  end

  def with_self_update_marker
    previous = ENV[MitsubachiInfra::Installer::SELF_UPDATE_ENV]
    ENV[MitsubachiInfra::Installer::SELF_UPDATE_ENV] = '1'
    yield
  ensure
    if previous.nil?
      ENV.delete(MitsubachiInfra::Installer::SELF_UPDATE_ENV)
    else
      ENV[MitsubachiInfra::Installer::SELF_UPDATE_ENV] = previous
    end
  end

  def create_cli_fixture_repo(path, omit: nil)
    files = [
      'bin/mitsubachi-infra',
      'exe/mitsubachi-infra',
      'lib/mitsubachi_infra.rb',
      'lib/mitsubachi_infra/cli.rb',
      'lib/mitsubachi_infra/installer.rb',
      'lib/mitsubachi_infra/nginx.rb',
      'lib/mitsubachi_infra/systemd.rb',
      'lib/mitsubachi_infra/frontend_env.rb',
      'lib/mitsubachi_infra/health_check.rb',
      'lib/mitsubachi_infra/lock.rb',
      'lib/mitsubachi_infra/rails_command.rb',
      'lib/mitsubachi_infra/deployment/database_backup.rb',
      'lib/mitsubachi_infra/deployment/diagnostics.rb',
      'lib/mitsubachi_infra/deployment/maintenance.rb',
      'lib/mitsubachi_infra/deployment/migration.rb',
      'lib/mitsubachi_infra/deployment/preflight.rb',
      'lib/mitsubachi_infra/deployment/release.rb',
      'lib/mitsubachi_infra/deployment/release_manager.rb',
      'lib/mitsubachi_infra/deployment/release_report.rb',
      'lib/mitsubachi_infra/deployment/smoke_tester.rb',
      'lib/mitsubachi_infra/deployment/step_result.rb',
      'templates/nginx/nginx.conf.erb',
      'templates/nginx/conf.d/mitsubachi-logging.conf.erb',
      'templates/nginx/lan.conf.erb',
      'templates/nginx/public_http_challenge.conf.erb',
      'templates/nginx/public_https.conf.erb',
      'templates/env/frontend.env.erb',
      'templates/systemd/mitsubachi-api.service.erb',
      'templates/systemd/mitsubachi-jobs.service.erb',
      'templates/caddy/Caddyfile.erb',
      'env/config.yml.example',
      'config/local.env.example'
    ]
    files.each do |relative|
      next if relative == omit

      target = File.join(path, relative)
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, relative.end_with?('mitsubachi-infra') ? "#!/usr/bin/env ruby\n" : "#{relative}\n")
    end
    FileUtils.chmod(0o755, File.join(path, 'bin', 'mitsubachi-infra')) if File.exist?(File.join(path, 'bin', 'mitsubachi-infra'))
    FileUtils.chmod(0o755, File.join(path, 'exe', 'mitsubachi-infra')) if File.exist?(File.join(path, 'exe', 'mitsubachi-infra'))
  end

  def capture_health_request
    captured = nil
    response = Struct.new(:code).new('200')
    fake_http = Object.new
    fake_http.define_singleton_method(:request) do |request|
      captured = request
      response
    end
    Net::HTTP.singleton_class.alias_method(:mitsubachi_original_start, :start)
    Net::HTTP.define_singleton_method(:start) do |_host, _port, **_options, &block|
      block.call(fake_http)
    end
    yield 'http://127.0.0.1:3000/api/health/ready'
    captured
  ensure
    if Net::HTTP.singleton_class.method_defined?(:mitsubachi_original_start)
      Net::HTTP.singleton_class.alias_method(:start, :mitsubachi_original_start)
      Net::HTTP.singleton_class.remove_method(:mitsubachi_original_start)
    end
  end

  def capture_health_sequence(responses)
    captured = []
    attempts = 0
    Net::HTTP.singleton_class.alias_method(:mitsubachi_original_start, :start)
    Net::HTTP.define_singleton_method(:start) do |_host, _port, **_options, &block|
      current = responses[[attempts, responses.length - 1].min]
      attempts += 1
      raise current if current.is_a?(Exception)

      fake_http = Object.new
      fake_http.define_singleton_method(:request) do |request|
        captured << request
        Struct.new(:code).new(current.to_s)
      end
      block.call(fake_http)
    end
    yield captured
  ensure
    if Net::HTTP.singleton_class.method_defined?(:mitsubachi_original_start)
      Net::HTTP.singleton_class.alias_method(:start, :mitsubachi_original_start)
      Net::HTTP.singleton_class.remove_method(:mitsubachi_original_start)
    end
  end

  def with_euid(value)
    Process.singleton_class.alias_method(:mitsubachi_original_euid, :euid)
    Process.define_singleton_method(:euid) { value }
    yield
  ensure
    if Process.singleton_class.method_defined?(:mitsubachi_original_euid)
      Process.singleton_class.alias_method(:euid, :mitsubachi_original_euid)
      Process.singleton_class.remove_method(:mitsubachi_original_euid)
    end
  end

  def test_invalid_deployment_mode
    assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: config_data('deployment_mode' => 'bad'))
    end
  end

  def test_public_hostname_validation
    %w[localhost 127.0.0.1 https://files.example.com files.example.com/path].each do |host|
      data = config_data('deployment_mode' => 'public',
                         'https' => MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge(
                           'frontend_host' => host,
                           'api_host' => 'api.example.com',
                           'email' => 'ops@example.com'
                         ))
      assert_raises(MitsubachiInfra::ValidationError) { MitsubachiInfra::Configuration.new('/missing', data: data) }
    end
  end

  def test_public_config_accepts_hostname_and_email
    data = config_data('deployment_mode' => 'public',
                       'https' => MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge(
                         'frontend_host' => 'files.example.com',
                         'api_host' => 'api.example.com',
                         'email' => 'ops@example.com'
                       ))
    assert_equal 'public', MitsubachiInfra::Configuration.new('/missing', data: data).fetch('deployment_mode')
  end

  def test_old_https_host_schema_is_rejected
    data = config_data('deployment_mode' => 'public',
                       'https' => MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge(
                         'host' => 'files.example.com',
                         'email' => 'ops@example.com'
                       ))

    error = assert_raises(MitsubachiInfra::ValidationError) { MitsubachiInfra::Configuration.new('/missing', data: data) }
    assert_includes error.message, 'https.host is no longer supported'
  end

  def test_https_requires_frontend_and_api_hosts
    base = MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge('email' => 'ops@example.com')

    assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: config_data('deployment_mode' => 'public',
                                                                       'https' => base.merge('frontend_host' => '')))
    end
    assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: config_data('deployment_mode' => 'public',
                                                                      'https' => base.merge('api_host' => '')))
    end
  end

  def test_https_requires_email_in_public_mode
    base = MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge(
      'frontend_host' => 'files.example.com',
      'api_host' => 'api.example.com',
      'email' => ''
    )

    error = assert_raises(MitsubachiInfra::ValidationError) do
      MitsubachiInfra::Configuration.new('/missing', data: config_data('deployment_mode' => 'public',
                                                                       'https' => base))
    end
    assert_includes error.message, 'https.email is required'
  end

  def test_https_rejects_unknown_challenge
    data = config_data('deployment_mode' => 'public',
                       'https' => MitsubachiInfra::Configuration::DEFAULT.fetch('https').merge(
                         'frontend_host' => 'files.example.com',
                         'api_host' => 'api.example.com',
                         'email' => 'ops@example.com',
                         'challenge' => 'dns-01'
                       ))

    error = assert_raises(MitsubachiInfra::ValidationError) { MitsubachiInfra::Configuration.new('/missing', data: data) }
    assert_includes error.message, 'https.challenge must be http-01'
  end

  def test_postgresql_wal_archive_configure_installs_script_config_and_restarts_once
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      after_restart = settings.merge('archive_mode' => 'on')
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, after_restart_settings: after_restart)
      wal = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new)
      after_restart['archive_command'] = wal.archive_command

      wal.configure

      archive_script = config.fetch('postgresql').fetch('wal_archive').fetch('archive_script')
      assert File.file?(archive_script)
      assert_match(/mountpoint -q "\$mount_point"/, File.read(archive_script))
      assert_match(/cmp --silent -- "\$source_path" "\$destination"/, File.read(archive_script))
      assert_includes runner.commands, ['sudo', '-u', 'postgres', 'psql', '-p', '5432', '-At', '-v', 'ON_ERROR_STOP=1',
                                        '-c', "ALTER SYSTEM SET archive_mode = 'on';"]
      assert_includes runner.commands, ['sudo', '-u', 'postgres', 'psql', '-p', '5432', '-At', '-v', 'ON_ERROR_STOP=1',
                                        '-c', "ALTER SYSTEM SET archive_command = '#{archive_script} %p %f';"]
      assert_equal 1, runner.restarts
      assert_includes runner.commands, %w[pg_ctlcluster 16 main restart]
    end
  end

  def test_postgresql_wal_archive_configure_is_idempotent_when_runtime_matches
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      expected = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                           logger: StringIO.new).archive_command
      settings = wal_settings(dir, archive_command: expected)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings)
      wal = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new)
      wal.configure
      first_restarts = runner.restarts

      runner2 = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                     settings: settings)
      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner2, logger: StringIO.new).configure

      assert_equal 0, first_restarts
      assert_equal 0, runner2.restarts
    end
  end

  def test_postgresql_wal_archive_accepts_postgresql_normalized_archive_timeout
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      expected = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                           logger: StringIO.new).archive_command
      settings = wal_settings(dir, archive_command: expected).merge('archive_timeout' => '5min')
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings)

      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).enable

      assert_equal 0, runner.restarts
      refute runner.commands.any? { |command| command.last == "ALTER SYSTEM SET archive_timeout = '300s';" }
    end
  end

  def test_postgresql_wal_archive_refuses_multiple_online_clusters
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      output = <<~CLUSTERS
        16 main 5432 online postgres /var/lib/postgresql/16/main /var/log/postgresql.log
        15 app 5433 online postgres /var/lib/postgresql/15/app /var/log/postgresql-15.log
      CLUSTERS
      runner = WalArchiveRunner.new(cluster_output: output, settings: wal_settings(dir))

      error = assert_raises(MitsubachiInfra::ValidationError) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).detect_cluster
      end
      assert_includes error.message, 'multiple running PostgreSQL clusters'
    end
  end

  def test_postgresql_wal_archive_does_not_restart_when_postgresql_config_validation_fails
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, fail_config_check: true)

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).configure
      end
      assert_includes error.message, 'invalid setting'
      assert_equal 0, runner.restarts
    end
  end

  def test_postgresql_wal_archive_uses_versioned_postgres_binary_for_config_validation
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings)
      binary = '/usr/lib/postgresql/16/bin/postgres'

      patch_singleton(File, :executable?, lambda { |original, path|
        path == binary || original.call(path)
      }) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).enable
      end

      validation = runner.commands.find { |command| command[0, 4] == ['sudo', '-u', 'postgres', binary] }
      assert validation
      assert_equal settings.fetch('data_directory'), validation[validation.index('-D') + 1]
      assert_equal "config_file=#{settings.fetch('config_file')}", validation[validation.index('-c') + 1]
    end
  end

  def test_postgresql_wal_archive_dry_run_does_not_write_files
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, dry_run: true)
      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).configure

      refute File.exist?(config.fetch('postgresql').fetch('wal_archive').fetch('archive_script'))
      assert runner.commands.any? { |command| command.last == "ALTER SYSTEM SET archive_mode = 'on';" }
    end
  end

  def test_postgresql_wal_archive_script_rejects_unsafe_wal_names
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      script = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                         logger: StringIO.new).archive_script_content

      assert_includes script, '[[ "$wal_name" != */* ]] || fail "invalid WAL filename"'
      assert_includes script, '[[ "$wal_name" != *..* ]] || fail "invalid WAL filename"'
      assert_includes script, '[[ "$wal_name" =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid WAL filename"'
      assert_includes script, 'fail "destination already exists with different content: $wal_name"'
      assert_includes script, 'trap cleanup EXIT'
    end
  end

  def test_postgresql_wal_archive_script_accepts_existing_identical_wal
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      archive_dir = config.fetch('postgresql').fetch('wal_archive').fetch('archive_directory')
      FileUtils.mkdir_p(archive_dir)
      source = File.join(dir, 'source-wal')
      wal_name = '000000010000000000000001'
      File.write(source, 'same wal')
      File.write(File.join(archive_dir, wal_name), 'same wal')
      script_path, fake_bin = write_archive_script_fixture(dir, config)

      assert system({ 'PATH' => "#{fake_bin}:#{ENV.fetch('PATH')}" }, script_path, source, wal_name,
                    out: File::NULL, err: File::NULL)
    end
  end

  def test_postgresql_wal_archive_script_rejects_existing_different_wal
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      archive_dir = config.fetch('postgresql').fetch('wal_archive').fetch('archive_directory')
      FileUtils.mkdir_p(archive_dir)
      source = File.join(dir, 'source-wal')
      wal_name = '000000010000000000000001'
      File.write(source, 'new wal')
      File.write(File.join(archive_dir, wal_name), 'old wal')
      script_path, fake_bin = write_archive_script_fixture(dir, config)

      refute system({ 'PATH' => "#{fake_bin}:#{ENV.fetch('PATH')}" }, script_path, source, wal_name,
                    out: File::NULL, err: File::NULL)
      assert_equal 'old wal', File.read(File.join(archive_dir, wal_name))
    end
  end

  def test_postgresql_wal_archive_script_copy_failure_returns_nonzero_without_final_wal
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      archive_dir = config.fetch('postgresql').fetch('wal_archive').fetch('archive_directory')
      FileUtils.mkdir_p(archive_dir)
      wal_name = '000000010000000000000001'
      script_path, fake_bin = write_archive_script_fixture(dir, config)

      refute system({ 'PATH' => "#{fake_bin}:#{ENV.fetch('PATH')}" }, script_path, File.join(dir, 'missing'), wal_name,
                    out: File::NULL, err: File::NULL)
      refute_path_exists File.join(archive_dir, wal_name)
    end
  end

  def test_postgres_wal_archive_requires_root_before_work
    with_euid(1000) do
      stderr = StringIO.new
      original_stderr = $stderr
      $stderr = stderr
      assert_equal 1, MitsubachiInfra::CLI.new(%w[postgres wal-archive status], repo_root: ROOT).run
      assert_includes stderr.string, 'postgres must be run as root'
    ensure
      $stderr = original_stderr
    end
  end

  def test_postgresql_wal_archive_enable_fails_when_mount_is_missing
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, findmnt_status: 1)

      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).enable
      end
      assert_equal 0, runner.restarts
    end
  end

  def test_postgresql_wal_archive_enable_fails_when_postgres_cannot_write_archive_directory
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, postgres_write_status: 1)

      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).enable
      end
      assert_equal 0, runner.restarts
    end
  end

  def test_postgresql_wal_archive_test_times_out
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      expected = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                           logger: StringIO.new).archive_command
      settings = wal_settings(dir, archive_command: expected)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, dry_run: true)

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).test(timeout: 0)
      end
      assert_includes error.message, 'WAL archive did not complete within 0 seconds'
    end
  end

  def test_postgresql_wal_archive_status_evaluates_archiver_failures
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      wal = config.fetch('postgresql').fetch('wal_archive')
      FileUtils.mkdir_p([wal.fetch('mount_point'), wal.fetch('archive_directory')])
      expected = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                           logger: StringIO.new).archive_command
      settings = wal_settings(dir, archive_command: expected)
      runner = WalArchiveRunner.new(
        cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
        settings: settings,
        archiver_stats: {
          'archived_count' => '1',
          'failed_count' => '1',
          'last_archived_wal' => '000000010000000000000001',
          'last_archived_time' => '2026-07-23 10:00:00+09',
          'last_failed_wal' => '000000010000000000000002',
          'last_failed_time' => '2026-07-23 10:05:00+09',
          'stats_reset' => '2026-07-23 09:00:00+09'
        }
      )
      stdout = StringIO.new
      original_stdout = $stdout
      $stdout = stdout

      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).status

      assert_includes stdout.string, 'status: WARNING'
      assert_includes stdout.string, 'warning: WAL archive has recent failures'
    ensure
      $stdout = original_stdout
    end
  end

  def test_postgresql_wal_archive_disable_does_not_delete_backups
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      backup_dir = config.fetch('postgresql').fetch('wal_archive').fetch('base_backup_directory')
      FileUtils.mkdir_p(File.join(backup_dir, '2026-07-23T120000+0900'))
      expected = MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: RecordingRunner.new,
                                                           logger: StringIO.new).archive_command
      settings = wal_settings(dir, archive_command: expected)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, after_restart_settings: settings.merge('archive_mode' => 'off'))

      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).disable

      assert_path_exists File.join(backup_dir, '2026-07-23T120000+0900')
      refute runner.commands.any? { |command| command[0, 2] == %w[rm -rf] }
    end
  end

  def test_postgresql_base_backup_create_uses_partial_and_verifies
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings)

      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).create_base_backup

      assert runner.commands.any? { |command| command.include?('pg_basebackup') && command.any? { |part| part.end_with?('.partial') } }
      assert runner.commands.any? { |command| command[0] == 'pg_verifybackup' && command[1].end_with?('.partial') }
      assert runner.commands.any? { |command| command[0, 2] == %w[mv -T] }
    end
  end

  def test_postgresql_base_backup_failure_keeps_partial
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, basebackup_status: 1)

      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).create_base_backup
      end
      assert Dir.children(config.fetch('postgresql').fetch('wal_archive').fetch('base_backup_directory')).any? { |name| name.end_with?('.partial') }
      refute runner.commands.any? { |command| command[0, 2] == %w[mv -T] }
    end
  end

  def test_postgresql_base_backup_verify_failure_is_not_success
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      FileUtils.mkdir_p(config.fetch('postgresql').fetch('wal_archive').fetch('mount_point'))
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, verifybackup_status: 1)

      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new).create_base_backup
      end
      refute runner.commands.any? { |command| command[0, 2] == %w[mv -T] }
    end
  end

  def test_postgresql_base_backup_prune_dry_run_keeps_minimum_and_does_not_prune_wal
    Dir.mktmpdir do |dir|
      config = wal_config(dir)
      wal = config.fetch('postgresql').fetch('wal_archive')
      FileUtils.mkdir_p([wal.fetch('mount_point'), wal.fetch('archive_directory'), wal.fetch('base_backup_directory')])
      %w[2026-01-01T000000+0900 2026-02-01T000000+0900 2026-03-01T000000+0900].each do |name|
        FileUtils.mkdir_p(File.join(wal.fetch('base_backup_directory'), name))
      end
      File.write(File.join(wal.fetch('archive_directory'), '000000010000000000000001'), 'wal')
      settings = wal_settings(dir)
      runner = WalArchiveRunner.new(cluster_output: "16 main 5432 online postgres #{settings.fetch('data_directory')} /var/log/postgresql.log\n",
                                    settings: settings, dry_run: true)
      stdout = StringIO.new
      original_stdout = $stdout
      $stdout = stdout
      MitsubachiInfra::PostgreSQLWalArchive.new(config: config, runner: runner, logger: StringIO.new)
                                          .prune_base_backups(retention_days: 1, minimum: 2, dry_run: true)
      assert_includes stdout.string, 'WAL archive pruning is not automatic'
      assert_equal 1, stdout.string.scan('[DRY-RUN] remove').length
      refute runner.commands.any? { |command| command[0, 2] == %w[rm -rf] }
    ensure
      $stdout = original_stdout
    end
  end

  def test_https_defaults_acme_webroot_and_hsts
    config = MitsubachiInfra::Configuration.new('/missing', data: MitsubachiInfra::Configuration::DEFAULT,
                                                          validate: false)

    assert_equal '/var/lib/mitsubachi/acme', config.fetch('https').fetch('acme_webroot')
    assert_equal false, config.fetch('https').fetch('enable_hsts')
  end

  def test_rails_env_public_hosts
    config = production_config('/tmp/mitsubachi-test')
    rendered = MitsubachiInfra::EnvTemplates.rails_env(config)

    assert_includes rendered, 'APP_HOST=mitsubachi-api.shiosalt.com'
    assert_includes rendered, 'ALLOWED_HOSTS=mitsubachi-api.shiosalt.com,127.0.0.1,localhost'
  end

  def test_rails_envの雛形はDiscordの認証情報を空で用意しXの変数を含まない
    rendered = MitsubachiInfra::EnvTemplates.rails_env(production_config('/tmp/mitsubachi-test'))
    example = File.read(File.expand_path('../env/rails.env.example', __dir__))

    [rendered, example].each do |text|
      assert_match(/^DISCORD_CLIENT_ID=$/, text)
      assert_match(/^DISCORD_CLIENT_SECRET=$/, text)
      refute_match(/^X_TWITTER/, text)
    end
  end

  def test_rails_envの雛形はプッシュ通知の鍵を空で用意する
    rendered = MitsubachiInfra::EnvTemplates.rails_env(production_config('/tmp/mitsubachi-test'))
    example = File.read(File.expand_path('../env/rails.env.example', __dir__))

    [rendered, example].each do |text|
      %w[VAPID_PUBLIC_KEY VAPID_PRIVATE_KEY VAPID_SUBJECT].each { |name| assert_match(/^#{name}=$/, text) }
    end
  end

  def test_rails_env_lan_hosts
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data(
      'deployment_mode' => 'lan',
      'server_ip' => '192.168.1.50',
      'https' => MitsubachiInfra::Configuration::DEFAULT.fetch('https')
    ))
    rendered = MitsubachiInfra::EnvTemplates.rails_env(config)

    assert_includes rendered, 'APP_HOST=192.168.1.50'
    assert_includes rendered, 'ALLOWED_HOSTS=192.168.1.50,127.0.0.1,localhost'
  end

  def test_frontend_env_template_uses_public_api_domain
    config = production_config('/tmp/mitsubachi-test')

    assert_equal "VITE_API_BASE_URL=https://mitsubachi-api.shiosalt.com\n",
                 MitsubachiInfra::EnvTemplates.frontend_env(config)
  end

  def test_frontend_env_template_uses_lan_server_ip
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data(
      'deployment_mode' => 'lan',
      'server_ip' => '192.168.10.151'
    ))

    assert_equal "VITE_API_BASE_URL=http://192.168.10.151\n",
                 MitsubachiInfra::EnvTemplates.frontend_env(config)
  end

  def test_frontend_env_parses_comments_blank_lines_and_trims_values
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'frontend.env')
      File.write(path, <<~ENV)
        # public value, not a secret

        VITE_API_BASE_URL=  https://mitsubachi-api.shiosalt.com  
      ENV

      assert_equal({ 'VITE_API_BASE_URL' => 'https://mitsubachi-api.shiosalt.com' },
                   MitsubachiInfra::FrontendEnv.parse_file(path))
    end
  end

  def test_frontend_env_requires_vite_api_base_url
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      FileUtils.mkdir_p(File.dirname(config.fetch('paths').fetch('frontend_env')))
      File.write(config.fetch('paths').fetch('frontend_env'), "# missing\n")

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new).build_env
      end
      assert_includes error.message, 'VITE_API_BASE_URL is not configured'
      assert_includes error.message, config.fetch('paths').fetch('frontend_env')
    end
  end

  def test_frontend_env_rejects_invalid_url_and_accepts_http_https
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'ftp://example.com')
      assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new).build_env
      end

      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      assert_equal 'https://mitsubachi-api.shiosalt.com',
                   MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new).build_env.fetch('VITE_API_BASE_URL')

      lan = MitsubachiInfra::Configuration.new('/missing', data: config_data(
        'deployment_mode' => 'lan',
        'server_ip' => '192.168.10.151',
        'paths' => config.fetch('paths')
      ))
      write_frontend_env(lan, 'http://192.168.10.151')
      assert_equal 'http://192.168.10.151',
                   MitsubachiInfra::FrontendEnv.new(config: lan, logger: StringIO.new).build_env.fetch('VITE_API_BASE_URL')
    end
  end

  def test_frontend_env_rejects_localhost_in_public_mode
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'http://127.0.0.1:3000')

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new).build_env
      end
      assert_includes error.message, 'must not point to 127.0.0.1 in public mode'
    end
  end

  def test_frontend_env_verifies_api_url_embedded_in_build
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      release = File.join(dir, 'release')
      FileUtils.mkdir_p(File.join(release, 'dist', 'assets'))
      File.write(File.join(release, 'dist', 'index.html'), '<script src="/assets/index.js"></script>')
      File.write(File.join(release, 'dist', 'assets', 'index.js'),
                 'const api="https://mitsubachi-api.shiosalt.com";')

      assert MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new)
                                        .verify_build_output!(release: release, output_directory: 'dist')
    end
  end

  def test_frontend_env_rejects_build_with_missing_api_fallback
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      release = File.join(dir, 'release')
      FileUtils.mkdir_p(File.join(release, 'dist', 'assets'))
      File.write(File.join(release, 'dist', 'index.html'), '<script src="/assets/index.js"></script>')
      File.write(File.join(release, 'dist', 'assets', 'index.js'), 'throw new Error("VITE_API_BASE_URL is not configured");')

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new)
                                    .verify_build_output!(release: release, output_directory: 'dist')
      end

      assert_includes error.message, 'frontend build still contains VITE_API_BASE_URL missing fallback'
    end
  end

  def test_frontend_env_rejects_build_without_embedded_api_url
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      release = File.join(dir, 'release')
      FileUtils.mkdir_p(File.join(release, 'dist', 'assets'))
      File.write(File.join(release, 'dist', 'index.html'), '<script src="/assets/index.js"></script>')
      File.write(File.join(release, 'dist', 'assets', 'index.js'), 'const api="";')

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::FrontendEnv.new(config: config, logger: StringIO.new)
                                    .verify_build_output!(release: release, output_directory: 'dist')
      end

      assert_includes error.message, 'VITE_API_BASE_URL was not embedded in frontend build'
    end
  end

  def test_config_show_reports_frontend_env_and_masks_secret_like_values
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      config_path = File.join(dir, 'config.yml')
      File.write(config_path, config.data.to_yaml)
      frontend_path = config.fetch('paths').fetch('frontend_env')
      FileUtils.mkdir_p(File.dirname(frontend_path))
      File.write(frontend_path, <<~ENV)
        VITE_API_BASE_URL=https://mitsubachi-api.shiosalt.com
        VITE_PUBLIC_TOKEN=visible-but-mask-this
      ENV
      stdout = StringIO.new
      original_stdout = $stdout
      $stdout = stdout

      assert_equal 0, MitsubachiInfra::CLI.new(['--config', config_path, 'config', 'show'], repo_root: ROOT).run

      assert_includes stdout.string, 'Frontend URL: https://mitsubachi.shiosalt.com'
      assert_includes stdout.string, 'API URL: https://mitsubachi-api.shiosalt.com'
      assert_includes stdout.string, 'VITE_API_BASE_URL: https://mitsubachi-api.shiosalt.com'
      assert_includes stdout.string, 'VITE_PUBLIC_TOKEN: <redacted>'
      refute_includes stdout.string, 'visible-but-mask-this'
    ensure
      $stdout = original_stdout
    end
  end

  define_method('test_CLIヘルプはグローバルオプションと用途別の正規コマンドを示す') do
    stdout = StringIO.new
    original_stdout = $stdout
    $stdout = stdout

    assert_equal 0, MitsubachiInfra::CLI.new(['help'], repo_root: ROOT).run

    assert_includes stdout.string, 'mitsubachi-infra [--config PATH] [--dry-run] COMMAND [OPTIONS]'
    assert_includes stdout.string, 'mitsubachi-infra deploy [all|backend|frontend|audio-worker] [--ref REF]'
    assert_includes stdout.string, 'Global options must precede COMMAND'
    refute_includes stdout.string, 'mitsubachi-infra deploy-backend'
    refute_includes stdout.string, 'mitsubachi-infra rollback-backend'
  ensure
    $stdout = original_stdout
  end

  def test_doctor_frontend_reports_missing_frontend_env_and_current_index
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      output = StringIO.new

      MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: RecordingRunner.new,
                                      logger: output).doctor_frontend

      assert_includes output.string, '[FRONTEND] env file: missing'
      assert_includes output.string, '[FRONTEND] public index.html: missing'
    end
  end

  def test_frontend_output_directory_rejects_traversal
    data = config_data('frontend' => MitsubachiInfra::Configuration::DEFAULT.fetch('frontend').merge('output_directory' => '../dist'))
    assert_raises(MitsubachiInfra::ValidationError) { MitsubachiInfra::Configuration.new('/missing', data: data) }
  end

  def test_build_command_must_not_be_empty
    data = config_data('frontend' => MitsubachiInfra::Configuration::DEFAULT.fetch('frontend').merge('build_command' => []))
    assert_raises(MitsubachiInfra::ValidationError) { MitsubachiInfra::Configuration.new('/missing', data: data) }
  end

  def test_command_runner_masks_secrets_and_dry_runs
    io = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: true)
    result = runner.run('echo', 'DATABASE_URL=postgresql://user:secret@127.0.0.1/db')
    assert result.success?
    refute_includes io.string, 'secret'
    assert_includes io.string, '<redacted>'
  end

  def test_command_runnerは失敗例外のcommandから秘密値を除去する
    io = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: io)

    error = assert_raises(MitsubachiInfra::CommandError) do
      runner.run('false', 'DATABASE_URL=postgresql://app:secret@127.0.0.1/db',
                 'RAILS_MASTER_KEY=master-secret', 'RESEND_API_KEY=mail-secret',
                 'DISCORD_CLIENT_SECRET=discord-secret', 'VAPID_PRIVATE_KEY=push-secret')
    end

    refute_includes error.message, 'app:secret'
    refute_includes error.message, 'master-secret'
    refute_includes error.message, 'mail-secret'
    refute_includes error.message, 'discord-secret'
    refute_includes error.message, 'push-secret'
    assert_operator error.message.scan('<redacted>').length, :>=, 4
  end

  def test_command_runner_runs_when_chdir_is_nil
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
    result = runner.run(RbConfig.ruby, '-e', 'print "ok"', chdir: nil)

    assert result.success?
    assert_equal 'ok', result.stdout
  end

  def test_command_runner_rejects_nil_argv_before_execution
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: true)

    error = assert_raises(MitsubachiInfra::Error) { runner.run('echo', nil) }
    assert_includes error.message, 'command argv must not contain nil'
  end

  def test_command_runner_runs_when_chdir_is_empty_string
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
    result = runner.run(RbConfig.ruby, '-e', 'print "ok"', chdir: '')

    assert result.success?
    assert_equal 'ok', result.stdout
  end

  def test_command_runner_runs_in_chdir_when_specified
    Dir.mktmpdir do |dir|
      runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
      result = runner.run(RbConfig.ruby, '-e', 'print Dir.pwd', chdir: dir)

      assert result.success?
      assert_equal File.realpath(dir), File.realpath(result.stdout)
    end
  end

  def test_command_runner_failure_includes_stderr
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
    error = assert_raises(MitsubachiInfra::CommandError) do
      runner.run(RbConfig.ruby, '-e', 'warn "nginx: [emerg] duplicate default server"; exit 7')
    end

    assert_includes error.message, 'status=7'
    assert_includes error.message, 'stderr=nginx: [emerg] duplicate default server'
  end

  def test_command_runner_allow_failure_returns_result
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
    result = runner.run(RbConfig.ruby, '-e', 'warn "failed"; exit 3', allow_failure: true)

    refute result.success?
    assert_equal 3, result.status
    assert_includes result.stderr, 'failed'
  end

  def test_command_runner_timeout_mentions_timeout
    runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
    error = assert_raises(MitsubachiInfra::Error) do
      runner.run(RbConfig.ruby, '-e', 'sleep 2', timeout: 0.1)
    end

    assert_includes error.message, 'timed out'
  end

  def test_command_runner_env_and_secret_masking
    io = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: false)
    result = runner.run(RbConfig.ruby, '-e', 'print ENV.fetch("MITSUBACHI_TEST")',
                        env: { 'MITSUBACHI_TEST' => :ok, 'SMTP_PASSWORD' => 'hidden' })

    assert_equal 'ok', result.stdout
    refute_includes io.string, 'hidden'
  end

  def test_command_runner_user_nil_does_not_use_sudo
    io = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: true)
    runner.run('true', user: nil)

    refute_includes io.string, 'sudo -u'
  end

  def test_command_runner_user_specified_uses_sudo
    io = StringIO.new
    runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: true)
    runner.run('true', user: 'deploy')

    assert_includes io.string, 'sudo -u deploy'
  end

  def test_cli_installed_entrypoint_loads_outside_repository
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))
      installer = MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                                 repo_root: ROOT, cli_root: cli_root, cli_link: cli_link)

      installer.send(:install_cli)

      Dir.chdir('/tmp') do
        assert system(cli_link, 'help', out: File::NULL, err: File::NULL)
      end
    end
  end

  def test_cli_install_creates_current_and_executable_symlinks
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      assert File.symlink?(File.join(cli_root, 'current'))
      assert File.symlink?(cli_link)
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
    end
  end

  def test_cli_install_updates_existing_old_release_link
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.chmod(0o755, File.join(old, 'bin', 'mitsubachi-infra'))
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(old, 'bin', 'mitsubachi-infra'), cli_link)

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      refute_equal old, File.realpath(File.join(cli_root, 'current'))
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
    end
  end

  def test_cli_install_replaces_existing_broken_release_without_templates
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      broken = File.join(cli_root, 'releases', 'broken-without-templates')
      FileUtils.mkdir_p(File.join(broken, 'bin'))
      FileUtils.mkdir_p(File.join(broken, 'lib', 'mitsubachi_infra'))
      File.write(File.join(broken, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      File.write(File.join(broken, 'lib', 'mitsubachi_infra', 'cli.rb'), "# frozen_string_literal: true\n")
      FileUtils.chmod(0o755, File.join(broken, 'bin', 'mitsubachi-infra'))
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(broken, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      refute_equal broken, File.realpath(File.join(cli_root, 'current'))
      assert_path_exists File.join(File.realpath(File.join(cli_root, 'current')), 'templates', 'nginx',
                                   'public_http_challenge.conf.erb')
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
    end
  end

  def test_cli_install_succeeds_when_existing_link_points_to_same_target
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.chmod(0o755, File.join(old, 'bin', 'mitsubachi-infra'))
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)

      installer = MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                                 repo_root: ROOT, cli_root: cli_root, cli_link: cli_link)
      2.times { installer.send(:install_cli) }

      assert File.symlink?(cli_link)
      assert system(cli_link, 'help', out: File::NULL, err: File::NULL)
    end
  end

  def test_cli_install_removes_stale_temporary_symlink
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      stale = "#{cli_link}.tmp.#{$PROCESS_ID}-fixed"
      current_stale = File.join(cli_root, ".current.tmp.#{$PROCESS_ID}-fixed")
      FileUtils.mkdir_p(cli_root)
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf('/tmp/old-target', stale)
      FileUtils.ln_sf('/tmp/old-current', current_stale)

      with_fixed_random_hex('fixed') do
        MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                       repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      end

      refute File.symlink?(stale)
      refute File.symlink?(current_stale)
      assert File.symlink?(cli_link)
    end
  end

  def test_cli_install_rename_failure_preserves_existing_cli_link
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      original_link = File.readlink(cli_link)
      patch_file_singleton(:rename, lambda do |original, source, dest|
        raise ArgumentError, 'rename failed' if dest == cli_link

        original.call(source, dest)
      end) do
        assert_raises(ArgumentError) do
          MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                         repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
        end
      end

      assert_equal original_link, File.readlink(cli_link)
      assert_empty Dir.glob("#{cli_link}.tmp.*")
    end
  end

  def test_cli_install_symlink_creation_failure_preserves_existing_cli_link
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      original_link = File.readlink(cli_link)
      patch_file_singleton(:symlink, lambda do |original, target, link|
        raise Errno::EACCES, 'symlink failed' if link.start_with?("#{cli_link}.tmp.")

        original.call(target, link)
      end) do
        assert_raises(Errno::EACCES) do
          MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                         repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
        end
      end

      assert_equal original_link, File.readlink(cli_link)
      assert_empty Dir.glob("#{cli_link}.tmp.*")
    end
  end

  def test_cli_install_current_rename_failure_cleans_unused_release
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      patch_file_singleton(:rename, lambda do |original, source, dest|
        raise ArgumentError, 'current rename failed' if dest == File.join(cli_root, 'current')

        original.call(source, dest)
      end) do
        assert_raises(ArgumentError) do
          MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                         repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
        end
      end

      assert_equal old, File.realpath(File.join(cli_root, 'current'))
      assert system(RbConfig.ruby, cli_link, 'help', out: File::NULL, err: File::NULL)
      assert_equal [old], Dir.glob(File.join(cli_root, 'releases', '*')).select { |path| File.directory?(path) }
    end
  end

  def test_cli_install_restores_current_after_cli_link_rename_failure
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      original_cli_link = File.readlink(cli_link)
      patch_file_singleton(:rename, lambda do |original, source, dest|
        raise ArgumentError, 'cli link rename failed' if dest == cli_link

        original.call(source, dest)
      end) do
        assert_raises(ArgumentError) do
          MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                         repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
        end
      end

      assert_equal old, File.realpath(File.join(cli_root, 'current'))
      assert_equal original_cli_link, File.readlink(cli_link)
      assert system(RbConfig.ruby, cli_link, 'help', out: File::NULL, err: File::NULL)
      assert_equal [old], Dir.glob(File.join(cli_root, 'releases', '*')).select { |path| File.directory?(path) }
    end
  end

  def test_cli_install_rejects_existing_regular_file
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.mkdir_p(File.dirname(cli_link))
      File.write(cli_link, "not a symlink\n")

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                       repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      end

      assert_includes error.message, 'is not a symlink'
      assert_equal "not a symlink\n", File.read(cli_link)
      assert_equal old, File.realpath(File.join(cli_root, 'current'))
    end
  end

  def test_cli_install_replaces_broken_cli_symlink
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))
      File.symlink('/missing/target', cli_link)

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      assert File.symlink?(cli_link)
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
    end
  end

  def test_cli_install_replaces_broken_current_symlink
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(cli_root)
      FileUtils.mkdir_p(File.dirname(cli_link))
      File.symlink('/missing/current-release', File.join(cli_root, 'current'))

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      assert File.symlink?(File.join(cli_root, 'current'))
      assert File.exist?(File.realpath(File.join(cli_root, 'current')))
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
    end
  end

  def test_cli_install_rejects_existing_current_directory
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      current = File.join(cli_root, 'current')
      FileUtils.mkdir_p(current)
      FileUtils.mkdir_p(File.dirname(cli_link))

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                       repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      end

      assert_includes error.message, 'CLI current path exists and is not a symlink'
      assert_path_exists current
      assert_empty Dir.glob(File.join(cli_root, 'releases', '*')).select { |path| File.directory?(path) }
    end
  end

  def test_cli_install_dry_run_does_not_change_files
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new(dry_run: true),
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      refute_path_exists cli_root
      refute_path_exists cli_link
    end
  end

  def test_cli_install_generated_release_does_not_use_fileutils_mv_for_symlink_switch
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      generated = File.read(Dir.glob(File.join(cli_root, 'releases', '*', 'lib', 'mitsubachi_infra',
                                               'installer.rb')).first)
      refute_includes generated, 'FileUtils.mv(current_tmp'
      refute_includes generated, 'FileUtils.mv(link_tmp'
      assert_includes generated, 'File.rename(temporary_link, path)'
      assert_includes generated, 'FileUtils.mv(tmp, release)'
    end
  end

  def test_cli_install_copies_runtime_templates
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))

      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)

      release = Dir.glob(File.join(cli_root, 'releases', '*')).find { |path| File.directory?(path) }
      assert_path_exists File.join(release, 'bin', 'mitsubachi-infra')
      assert_path_exists File.join(release, 'exe', 'mitsubachi-infra')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra.rb')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra', 'cli.rb')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra', 'installer.rb')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra', 'nginx.rb')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra', 'systemd.rb')
      assert_path_exists File.join(release, 'lib', 'mitsubachi_infra', 'frontend_env.rb')
      assert_path_exists File.join(release, 'env', 'config.yml.example')
      assert_path_exists File.join(release, 'config', 'local.env.example')
      refute_path_exists File.join(release, 'templates', 'templates')
      refute_path_exists File.join(release, 'lib', 'lib')
      expected_templates = Dir.glob(File.join(ROOT, 'templates', '**', '*')).select { |path| File.file?(path) }
                              .map { |path| path.delete_prefix("#{ROOT}/") }.sort
      actual_templates = Dir.glob(File.join(release, 'templates', '**', '*')).select { |path| File.file?(path) }
                            .map { |path| path.delete_prefix("#{release}/") }.sort
      assert_equal expected_templates, actual_templates
      assert system(RbConfig.ruby, File.join(release, 'bin', 'mitsubachi-infra'), '--help',
                    out: File::NULL, err: File::NULL)

      rendered = MitsubachiInfra::Nginx.new(config: production_config(dir), runner: RecordingRunner.new,
                                            repo_root: release).render(mode: 'public_http_challenge')
      assert_includes rendered, 'server_name mitsubachi.shiosalt.com'
      assert_includes rendered, 'server_name mitsubachi-api.shiosalt.com'
    end
  end

  def test_cli_install_rejects_bin_lib_only_release_candidate_before_current_switch
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      bad_repo = File.join(dir, 'bad-repo')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      FileUtils.mkdir_p(File.join(bad_repo, 'bin'))
      FileUtils.mkdir_p(File.join(bad_repo, 'lib', 'mitsubachi_infra'))
      File.write(File.join(bad_repo, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      File.write(File.join(bad_repo, 'lib', 'mitsubachi_infra', 'cli.rb'), "# frozen_string_literal: true\n")

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                       repo_root: bad_repo, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      end

      assert_includes error.message, 'CLI release is missing required files'
      assert_includes error.message, 'templates/nginx/public_http_challenge.conf.erb'
      assert_includes error.message, 'lib/mitsubachi_infra/installer.rb'
      assert_equal old, File.realpath(File.join(cli_root, 'current'))
      assert_empty Dir.glob(File.join(cli_root, 'releases', '*.tmp'))
      assert_equal [old], Dir.glob(File.join(cli_root, 'releases', '*')).select { |path| File.directory?(path) }
    end
  end

  def test_cli_install_validates_release_before_switching_current
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      old = File.join(cli_root, 'releases', 'old')
      bad_repo = File.join(dir, 'bad-repo')
      FileUtils.mkdir_p(File.join(old, 'bin'))
      File.write(File.join(old, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      FileUtils.ln_sf(old, File.join(cli_root, 'current'))
      FileUtils.ln_sf(File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), cli_link)
      create_cli_fixture_repo(bad_repo, omit: 'templates/nginx/public_http_challenge.conf.erb')

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                       repo_root: bad_repo, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      end

      assert_includes error.message, 'CLI release is missing required files'
      assert_includes error.message, 'templates/nginx/public_http_challenge.conf.erb'
      assert_equal old, File.realpath(File.join(cli_root, 'current'))
      assert_equal File.join(cli_root, 'current', 'bin', 'mitsubachi-infra'), File.readlink(cli_link)
      assert_equal [old], Dir.glob(File.join(cli_root, 'releases', '*')).select { |path| File.directory?(path) }
    end
  end

  def test_install_returns_reexec_after_cli_self_update
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))
      config = MitsubachiInfra::Configuration.new(File.join(dir, 'config.yml'), data: config_data(
        'deployment_mode' => 'lan',
        'server_ip' => '192.168.10.151',
        'paths' => {
          'rails_root' => File.join(dir, 'rails'),
          'frontend_root' => File.join(dir, 'frontend'),
          'rails_env' => File.join(dir, 'etc', 'rails.env'),
          'frontend_env' => File.join(dir, 'etc', 'frontend.env'),
          'server_id' => File.join(dir, 'etc', 'server-id')
        }
      ))
      File.write(config.path, config.data.to_yaml)

      result = without_self_update_marker do
        MitsubachiInfra::Installer.new(config: config, runner: NodeRunner.new(node_stdout: 'v22.0.0'), repo_root: ROOT,
                                       cli_root: cli_root, cli_link: cli_link).install
      end

      assert_equal true, result[:reexec]
      assert_equal cli_link, result[:executable]
      assert File.symlink?(File.join(cli_root, 'current'))
      assert_equal File.realpath(File.join(cli_root, 'current')), result[:release]
      id = File.read(config.fetch('paths').fetch('server_id')).strip
      assert_equal id, YAML.safe_load_file(config.path).dig('server', 'server_id')
      refute_empty id
    end
  end

  def test_install_after_self_update_uses_installed_release_without_second_cli_switch
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      FileUtils.mkdir_p(File.dirname(cli_link))
      MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                     repo_root: ROOT, cli_root: cli_root, cli_link: cli_link).send(:install_cli)
      release = File.realpath(File.join(cli_root, 'current'))
      config = MitsubachiInfra::Configuration.new(File.join(dir, 'config.yml'), data: config_data(
        'deployment_mode' => 'lan',
        'server_ip' => '192.168.10.151',
        'paths' => {
          'rails_root' => File.join(dir, 'rails'),
          'frontend_root' => File.join(dir, 'frontend'),
          'rails_env' => File.join(dir, 'etc', 'rails.env'),
          'frontend_env' => File.join(dir, 'etc', 'frontend.env'),
          'server_id' => File.join(dir, 'etc', 'server-id')
        },
        'release' => {
          'maintenance_flag' => File.join(dir, 'var', 'maintenance.enabled'),
          'smoke_test' => {
            'credentials_file' => File.join(dir, 'etc', 'smoke-test.env'),
            'removed_manifest' => File.join(dir, 'etc', 'removed-routes.yml')
          }
        }
      ))
      File.write(config.path, config.data.to_yaml)
      runner = NodeRunner.new(node_stdout: 'v22.0.0')

      result = with_self_update_marker do
        MitsubachiInfra::Installer.new(config: config, runner: runner, repo_root: release,
                                       cli_root: cli_root, cli_link: cli_link, health: FakeHealth.new).install
      end

      assert_equal false, result[:reexec]
      assert_equal release, File.realpath(File.join(cli_root, 'current'))
      assert_includes runner.commands, ['nginx', '-t']
      id = File.read(config.fetch('paths').fetch('server_id')).strip
      assert_equal id, YAML.safe_load_file(config.path).dig('server', 'server_id')
      refute_empty id
    end
  end

  def test_cli_reexecs_current_entrypoint_after_self_update
    cli = MitsubachiInfra::CLI.new(%w[--config /etc/mitsubachi/config.yml install --interactive], repo_root: ROOT)
    captured = nil
    cli.define_singleton_method(:exec) do |*args|
      captured = args
      throw :exec_called
    end

    without_self_update_marker do
      catch(:exec_called) do
        cli.send(:exec_after_self_update, executable: '/usr/local/bin/mitsubachi-infra',
                                         release: '/opt/mitsubachi-infra/releases/new')
      end

      assert_equal ['/usr/local/bin/mitsubachi-infra', '--config', '/etc/mitsubachi/config.yml', 'install',
                    '--interactive'], captured
      assert_equal '1', ENV[MitsubachiInfra::Installer::SELF_UPDATE_ENV]
    end
  end

  def test_fileutils_mv_reproduces_same_file_for_symlinks_but_file_rename_succeeds
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'target')
      source = File.join(dir, 'source-link')
      destination = File.join(dir, 'destination-link')
      File.write(target, 'ok')
      File.symlink(target, source)
      File.symlink(target, destination)

      assert_raises(ArgumentError) { FileUtils.mv(source, destination, force: true) }
      assert File.symlink?(source)
      File.rename(source, destination)

      assert_equal target, File.readlink(destination)
    end
  end

  def test_cli_install_is_atomic
    Dir.mktmpdir do |dir|
      cli_root = File.join(dir, 'opt', 'mitsubachi-infra')
      cli_link = File.join(dir, 'bin', 'mitsubachi-infra')
      bad_repo = File.join(dir, 'bad-repo')
      FileUtils.mkdir_p(File.join(bad_repo, 'bin'))
      File.write(File.join(bad_repo, 'bin', 'mitsubachi-infra'), "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.dirname(cli_link))
      installer = MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                                 repo_root: bad_repo, cli_root: cli_root, cli_link: cli_link)

      error = assert_raises(MitsubachiInfra::Error) { installer.send(:install_cli) }

      assert_includes error.message, 'CLI release is missing required files'
      assert_includes error.message, 'templates/nginx/public_http_challenge.conf.erb'
      refute_path_exists cli_link
      assert_empty Dir.glob(File.join(cli_root, 'releases', '*.tmp'))
    end
  end

  def test_install_rejects_non_root_before_lock
    with_euid(1000) do
      io = StringIO.new
      cli = MitsubachiInfra::CLI.new(%w[--config /missing install], repo_root: ROOT)
      $stderr = io
      assert_equal 1, cli.run
      assert_includes io.string, 'install must be run as root'
      assert_includes io.string, 'hint: sudo mitsubachi-infra install'
      refute_includes io.string, 'Permission denied'
    ensure
      $stderr = STDERR
    end
  end

  def test_install_interactive_prompts_for_missing_server_ip
    Dir.mktmpdir do |dir|
      config = MitsubachiInfra::Configuration.new(File.join(dir, 'config.yml'),
                                                  data: MitsubachiInfra::Configuration::DEFAULT, validate: false)
      output = StringIO.new
      installer = MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT,
                                                 input: StringIO.new("192.168.10.151\ny\n"), output: output)

      installer.send(:prepare_configuration, interactive: true)

      assert_equal '192.168.10.151', config.fetch('server_ip')
      assert_includes output.string, 'LAN server private IPv4'
      assert_includes output.string, 'Install summary'
    end
  end

  def test_install_non_interactive_rejects_missing_required_config
    config = MitsubachiInfra::Configuration.new('/missing', data: MitsubachiInfra::Configuration::DEFAULT,
                                                          validate: false)
    runner = RecordingRunner.new
    installer = MitsubachiInfra::Installer.new(config: config, runner: runner, repo_root: ROOT)

    error = assert_raises(MitsubachiInfra::ValidationError) do
      installer.install(interactive: false)
    end

    assert_includes error.message, 'missing required configuration: server_ip'
    assert_empty runner.commands
  end

  def test_install_does_not_use_example_server_ip_as_default
    config = MitsubachiInfra::Configuration.new('/missing', data: MitsubachiInfra::Configuration::DEFAULT,
                                                          validate: false)

    assert_nil config.fetch('server_ip')
    assert_includes config.missing_required_settings, 'server_ip'
  end

  def test_install_uses_health_check_retry
    Dir.mktmpdir do |dir|
      health = FakeHealth.new
      installer = MitsubachiInfra::Installer.new(config: production_config(dir), runner: RecordingRunner.new,
                                                 repo_root: ROOT, health: health)

      installer.send(:verify_install)

      assert_equal 1, health.calls.length
      assert_equal 'http://127.0.0.1:3000/api/health/ready', health.calls.first.first
      assert_equal 'mitsubachi-api.shiosalt.com', health.calls.first.last[:host]
      assert_equal 30, health.calls.first.last.fetch(:attempts, 30)
    end
  end

  def test_install_reports_service_diagnostics_after_health_timeout
    Dir.mktmpdir do |dir|
      runner = RecordingRunner.new
      health = FakeHealth.new(error: MitsubachiInfra::Error.new('health check failed'))
      installer = MitsubachiInfra::Installer.new(config: production_config(dir), runner: runner, repo_root: ROOT,
                                                 health: health)

      assert_raises(MitsubachiInfra::Error) { installer.send(:verify_install) }

      assert_includes runner.commands, %w[systemctl status mitsubachi-api.service --no-pager]
      assert_includes runner.commands, %w[journalctl -u mitsubachi-api.service -n 100 --no-pager]
      assert_includes runner.commands, %w[ss -ltnp]
    end
  end

  def test_node_major_is_validated
    config = production_config('/tmp/mitsubachi-test')
    runner = NodeRunner.new(node_stdout: ["v12.22.9\n", "v22.1.0\n", "v22.1.0\n"])

    MitsubachiInfra::NodeRuntime.new(config: config, runner: runner).ensure!

    assert runner.commands.any? { |command| command == %w[apt-get install -y nodejs] }
    assert_includes runner.commands, %w[node --version]
    assert_includes runner.commands, %w[npm --version]
  end

  def test_install_summary_does_not_expose_secrets
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      output = StringIO.new
      installer = MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT,
                                                 output: output)

      installer.send(:prepare_configuration, interactive: false)

      refute_includes output.string, 'SECRET_KEY_BASE'
      refute_includes output.string, 'DATABASE_URL'
      assert_includes output.string, 'Install summary'
    end
  end

  def test_existing_valid_config_skips_interactive_questions
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      output = StringIO.new
      installer = MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT,
                                                 input: StringIO.new("y\n"), output: output)

      installer.send(:prepare_configuration, interactive: true)

      refute_includes output.string, 'LAN server private IPv4'
      assert_includes output.string, 'Continue install?'
    end
  end

  def test_public_mode_health_host_uses_api_domain
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      health = FakeHealth.new
      MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT,
                                     health: health).send(:verify_install)

      assert_equal 'http://127.0.0.1:3000/api/health/ready', health.calls.first.first
      assert_equal 'mitsubachi-api.shiosalt.com', health.calls.first.last[:host]
    end
  end

  def test_lan_mode_health_host_uses_explicit_server_ip
    Dir.mktmpdir do |dir|
      config = MitsubachiInfra::Configuration.new('/missing', data: config_data(
        'deployment_mode' => 'lan',
        'server_ip' => '192.168.10.151',
        'paths' => {
          'rails_root' => File.join(dir, 'rails'),
          'frontend_root' => File.join(dir, 'frontend'),
          'rails_env' => File.join(dir, 'etc', 'rails.env'),
          'frontend_env' => File.join(dir, 'etc', 'frontend.env'),
          'server_id' => File.join(dir, 'etc', 'server-id')
        }
      ))
      health = FakeHealth.new
      MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT,
                                     health: health).send(:verify_install)

      assert_equal 'http://127.0.0.1:3000/api/health/ready', health.calls.first.first
      assert_equal '192.168.10.151', health.calls.first.last[:host]
    end
  end

  def test_frontend_deploy_passes_vite_env_to_npm_build
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      runner = FrontendDeployRunner.new(dry_run: true)
      health = FakeHealth.new

      MitsubachiInfra::Deployment::Frontend.new(config: config, runner: runner, health: health,
                                                logger: StringIO.new).deploy(ref: 'main')

      build = runner.calls.find { |command, _options| command == %w[npm run build] }
      refute_nil build
      assert_equal 'https://mitsubachi-api.shiosalt.com', build.last.fetch(:env).fetch('VITE_API_BASE_URL')
      assert_equal 'http://127.0.0.1/', health.calls.first.first
      assert_equal 'mitsubachi.shiosalt.com', health.calls.first.last[:host]
      assert_equal true, health.calls.first.last[:allow_redirect]
    end
  end

  def test_frontend_deploy_build_failure_does_not_switch_current
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      root = config.frontend_root
      old = File.join(root, 'releases', 'old')
      FileUtils.mkdir_p(old)
      FileUtils.ln_sf(old, File.join(root, 'current'))
      runner = FrontendDeployRunner.new(fail_build: true, dry_run: false)

      assert_raises(MitsubachiInfra::CommandError) do
        MitsubachiInfra::Deployment::Frontend.new(config: config, runner: runner, health: FakeHealth.new,
                                                  logger: StringIO.new).deploy(ref: 'main')
      end

      assert_equal old, File.realpath(File.join(root, 'current'))
    end
  end

  def test_frontend_deploy_fails_when_dist_index_is_missing
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      write_frontend_env(config, 'https://mitsubachi-api.shiosalt.com')
      runner = FrontendDeployRunner.new(dry_run: false)

      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::Deployment::Frontend.new(config: config, runner: runner, health: FakeHealth.new,
                                                  logger: StringIO.new).deploy(ref: 'main')
      end

      assert_includes error.message, 'frontend build output missing index.html'
    end
  end

  def test_install_does_not_overwrite_existing_frontend_env
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      frontend_path = config.fetch('paths').fetch('frontend_env')
      FileUtils.mkdir_p(File.dirname(frontend_path))
      File.write(frontend_path, "VITE_API_BASE_URL=http://192.168.10.151\n")

      MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                 .send(:install_env_files)

      assert_equal "VITE_API_BASE_URL=http://192.168.10.151\n", File.read(frontend_path)
    end
  end

  def test_rails_command_uses_production_env_and_release_cwd
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      FileUtils.mkdir_p(File.dirname(config.fetch('paths').fetch('rails_env')))
      File.write(config.fetch('paths').fetch('rails_env'), <<~ENV)
        DATABASE_URL=postgresql://app:secret@127.0.0.1/db
        RESEND_API_KEY=hidden
      ENV
      runner = OptionRecordingRunner.new
      release = File.join(dir, 'release')

      MitsubachiInfra::RailsCommand.new(config: config, runner: runner).runner('puts ENV.fetch("RAILS_ENV")',
                                                                               release: release)

      command, options = runner.calls.first
      assert_equal %w[bundle exec rails runner], command[0, 4]
      assert_equal release, options[:chdir]
      assert_equal 'production', options[:env].fetch('RAILS_ENV')
      assert_equal 'production', options[:env].fetch('RACK_ENV')
      assert_equal 'development:test', options[:env].fetch('BUNDLE_WITHOUT')
      assert_equal 'postgresql://app:secret@127.0.0.1/db', options[:env].fetch('DATABASE_URL')
    end
  end

  def test_backend_deploy_rails_checks_use_common_production_env
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      FileUtils.mkdir_p(File.dirname(config.fetch('paths').fetch('rails_env')))
      File.write(config.fetch('paths').fetch('rails_env'), <<~ENV)
        DATABASE_URL=postgresql://app:secret@127.0.0.1/db
        DATABASE_CACHE_URL=postgresql://app:secret@127.0.0.1/cache
        DATABASE_QUEUE_URL=postgresql://app:secret@127.0.0.1/queue
        DATABASE_CABLE_URL=postgresql://app:secret@127.0.0.1/cable
      ENV
      runner = OptionRecordingRunner.new
      backend = MitsubachiInfra::Deployment::Backend.new(config: config, runner: runner,
                                                         systemd: MitsubachiInfra::Systemd.new(runner: runner),
                                                         health: FakeHealth.new)

      backend.send(:rails_check, File.join(dir, 'release'))

      rails_calls = runner.calls.select { |command, _options| command[0, 3] == %w[bundle exec rails] }
      refute_empty rails_calls
      rails_calls.each do |_command, options|
        assert_equal 'production', options.fetch(:env).fetch('RAILS_ENV')
        assert_equal 'production', options.fetch(:env).fetch('RACK_ENV')
        assert_equal 'development:test', options.fetch(:env).fetch('BUNDLE_WITHOUT')
      end
    end
  end

  def test_rails_command_dry_run_masks_secret_env_values
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      FileUtils.mkdir_p(File.dirname(config.fetch('paths').fetch('rails_env')))
      File.write(config.fetch('paths').fetch('rails_env'), "DATABASE_URL=postgresql://app:secret@127.0.0.1/db\n")
      io = StringIO.new
      runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: true)

      MitsubachiInfra::RailsCommand.new(config: config, runner: runner).rails('db:migrate',
                                                                              release: File.join(dir, 'release'))

      refute_includes io.string, 'secret'
      assert_includes io.string, '<redacted>'
      assert_includes io.string, 'RAILS_ENV=production'
      assert_includes io.string, 'BUNDLE_WITHOUT=development:test'
    end
  end

  def test_public_http_nginx_separates_frontend_and_api_without_ssl
    config = production_config('/tmp/mitsubachi-test')
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                 .render(mode: 'public_http_challenge')

    assert_equal 0, rendered.scan('default_server').length
    refute_includes rendered, 'ssl_certificate'
    assert_includes rendered, 'server_name mitsubachi.shiosalt.com;'
    assert_includes rendered, 'server_name mitsubachi-api.shiosalt.com;'
    assert_includes rendered, '/.well-known/acme-challenge/'
    assert_includes rendered, 'root /var/lib/mitsubachi/acme;'
    assert_includes rendered, 'error_page 404 =200 /index.html;'
    assert_includes rendered, 'try_files $uri $uri/ =404;'
    refute_includes rendered, 'location @frontend_spa {'
    assert_includes rendered, 'proxy_set_header X-Forwarded-Host $host;'
    assert_includes rendered, 'location /internal/storage/drive_items/'
    assert_includes rendered, 'location /internal/previews/'
    assert_includes rendered, 'alias /mnt/external-hdd/mitsubachi/files/previews/;'
    assert_includes rendered, 'internal;'
    assert_includes rendered, 'add_header Cache-Control "no-cache";'
    assert_includes rendered, 'add_header Cache-Control "public, max-age=31536000, immutable";'
  end

  def test_public_https_nginx_has_redirect_and_separate_ssl_servers
    config = production_config('/tmp/mitsubachi-test')
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                 .render(mode: 'public_https')

    assert_includes rendered, 'return 301 https://$host$request_uri;'
    assert_includes rendered, 'server_name mitsubachi.shiosalt.com;'
    assert_includes rendered, 'server_name mitsubachi-api.shiosalt.com;'
    assert_includes rendered, '/etc/letsencrypt/live/mitsubachi.shiosalt.com/fullchain.pem'
    assert_includes rendered, '/etc/letsencrypt/live/mitsubachi-api.shiosalt.com/fullchain.pem'
    assert_includes rendered, 'proxy_pass http://127.0.0.1:3000;'
    assert_includes rendered, 'access_log /var/log/nginx/mitsubachi-api-diagnostic.log mitsubachi_diagnostic;'
    assert_includes rendered, 'location /internal/previews/'
    assert_includes rendered, 'alias /mnt/external-hdd/mitsubachi/files/previews/;'
    assert_includes rendered, 'add_header Access-Control-Allow-Origin "https://mitsubachi.shiosalt.com" always;'
    assert_includes rendered, 'add_header Access-Control-Allow-Credentials "true" always;'
    assert_includes rendered, 'add_header Access-Control-Expose-Headers "Content-Disposition" always;'
  end

  def test_公開HTTPSの再生用previewはstorageと同じCORSを返しinternalのまま配信する
    config = production_config('/tmp/mitsubachi-test')
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                     .render(mode: 'public_https')
    previews = rendered[%r{location /internal/previews/ \{.*?^    \}}m]

    assert_includes previews, 'internal;'
    assert_includes previews, 'add_header Access-Control-Allow-Origin "https://mitsubachi.shiosalt.com" always;'
    assert_includes previews, 'add_header Access-Control-Allow-Credentials "true" always;'
    assert_includes previews, 'add_header Vary "Origin" always;'
    refute_includes previews, 'Access-Control-Allow-Origin "*"'
  end

  def test_公開HTTPSのフロントエンドは全てのlocationにセキュリティヘッダーを付ける
    config = production_config('/tmp/mitsubachi-test')
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                     .render(mode: 'public_https')
    frontend = rendered.split(/^server \{/).find { |server| server.include?('/live/mitsubachi.shiosalt.com/') }
    # 停止中の画面だけは、CSP を HTML 自身が持つ。
    locations = frontend.split(/^    location /).drop(1).reject { |location| location.include?('internal;') }

    assert_equal 3, locations.size
    locations.each do |location|
      ['X-Content-Type-Options "nosniff"', 'X-Frame-Options "DENY"', 'Referrer-Policy "no-referrer"'].each do |header|
        assert_includes location, "add_header #{header} always;"
      end
      policy = location[/Content-Security-Policy-Report-Only "([^"]+)" always;/, 1]
      assert_includes policy, "connect-src 'self' https://mitsubachi-api.shiosalt.com blob:"
      assert_includes policy, "script-src 'self' 'wasm-unsafe-eval'"
    end
    refute_match(/add_header Content-Security-Policy /, rendered)
    refute_includes rendered, 'Strict-Transport-Security'
  end

  def test_HSTSは有効にしたときだけ指定した期間で付ける
    base = production_config('/tmp/mitsubachi-test').fetch('https')
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data(
      'deployment_mode' => 'public', 'https' => base.merge('email' => 'admin@example.com', 'enable_hsts' => true, 'hsts_max_age' => 300)
    ))
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                     .render(mode: 'public_https')

    assert_equal 3, rendered.scan('add_header Strict-Transport-Security "max-age=300" always;').size
  end

  def test_nginx_conf_template_preserves_ubuntu_baseline_with_configured_error_log_level
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data('nginx' => {
                                                                                 'error_log_level' => 'info'
                                                                               }))
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                 .render_nginx_conf

    assert_includes rendered, "worker_processes auto;\n"
    assert_includes rendered, "include /etc/nginx/modules-enabled/*.conf;\n"
    assert_includes rendered, "        # multi_accept on;\n"
    assert_includes rendered, "        gzip on;\n"
    assert_includes rendered, "        ssl_protocols TLSv1 TLSv1.1 TLSv1.2 TLSv1.3;\n"
    assert_includes rendered, "        include /etc/nginx/conf.d/*.conf;\n"
    assert_includes rendered, "        include /etc/nginx/sites-enabled/*;\n"
    assert_operator rendered.index('include /etc/nginx/conf.d/*.conf;'), :<,
                    rendered.index('access_log /var/log/nginx/access.log mitsubachi_access;')
    assert_includes rendered, "        error_log /var/log/nginx/error.log info;\n"
  end

  def test_nginx_logging_template_defines_diagnostic_format
    rendered = MitsubachiInfra::Nginx.new(config: production_config('/tmp/mitsubachi-test'),
                                         runner: RecordingRunner.new, repo_root: ROOT).render_logging_conf

    assert_includes rendered, 'log_format mitsubachi_diagnostic'
    assert_includes rendered, 'upstream_status="$upstream_status"'
    assert_includes rendered, 'upstream_response_time="$upstream_response_time"'
  end

  def test_certbot_obtains_frontend_and_api_certificates
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      write_fake_certs(live)
      runner = HttpsRunner.new(force_reissue: true)
      config = production_config(dir)
      certbot_for(config, runner: runner, live_root: live).enable

      frontend = runner.commands.find { |command| command.include?('--cert-name') && command.include?('mitsubachi.shiosalt.com') }
      api = runner.commands.find { |command| command.include?('--cert-name') && command.include?('mitsubachi-api.shiosalt.com') }
      assert_equal %w[certbot certonly], frontend[0, 2]
      assert_equal %w[certbot certonly], api[0, 2]
      assert_includes frontend, '--webroot-path'
      assert_includes frontend, '/var/lib/mitsubachi/acme'
      assert_includes api, '-d'
      refute_includes frontend, '--staging'
      refute_includes api, '--staging'
    end
  end

  def test_certbot_staging_argument_only_when_requested
    Dir.mktmpdir do |dir|
      write_fake_certs(File.join(dir, 'live'))
      staging_runner = HttpsRunner.new(issuer: 'issuer=(STAGING) Fake LE Intermediate X1')
      certbot_for(production_config(dir), runner: staging_runner, live_root: File.join(dir, 'live')).enable(staging: true)
      certbot_commands = staging_runner.commands.select { |command| command[0, 2] == %w[certbot certonly] }
      assert_equal 2, certbot_commands.length
      assert certbot_commands.all? { |command| command.include?('--staging') }

      write_fake_certs(File.join(dir, 'live2'))
      production_runner = HttpsRunner.new(force_reissue: true)
      certbot_for(production_config(dir), runner: production_runner, live_root: File.join(dir, 'live2')).enable
      production_commands = production_runner.commands.select { |command| command[0, 2] == %w[certbot certonly] }
      assert production_commands.all? { |command| !command.include?('--staging') }
    end
  end

  def test_certbot_reuses_valid_production_certificates
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      write_fake_certs(live)
      runner = HttpsRunner.new

      certbot_for(production_config(dir), runner: runner, live_root: live).enable

      assert runner.commands.none? { |command| command[0, 2] == %w[certbot certonly] }
    end
  end

  def test_certbot_does_not_reuse_staging_certificate_for_production
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      write_fake_certs(live)
      runner = HttpsRunner.new(issuer: 'issuer=(STAGING) Fake LE Intermediate X1', issuer_after_certbot: 'issuer=R3')

      certbot_for(production_config(dir), runner: runner, live_root: live).enable

      certbot_commands = runner.commands.select { |command| command[0, 2] == %w[certbot certonly] }
      assert_equal 2, certbot_commands.length
      assert certbot_commands.all? { |command| !command.include?('--staging') }
    end
  end

  def test_certbot_rejects_expired_or_san_mismatched_certificate
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      write_fake_certs(live)

      expired_runner = HttpsRunner.new(expired: true)
      error = assert_raises(MitsubachiInfra::Error) do
        certbot_for(production_config(dir), runner: expired_runner, live_root: live).send(:verify_certificate!,
                                                                                         'mitsubachi.shiosalt.com',
                                                                                         staging: false)
      end
      assert_includes error.message, 'certificate is expired'

      san_runner = HttpsRunner.new(san_hosts: ['other.example.com'])
      error = assert_raises(MitsubachiInfra::Error) do
        certbot_for(production_config(dir), runner: san_runner, live_root: live).send(:verify_certificate!,
                                                                                     'mitsubachi.shiosalt.com',
                                                                                     staging: false)
      end
      assert_includes error.message, 'certificate SAN does not include'
    end
  end

  def test_https_status_json_contains_both_hosts_and_timer_status
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      write_fake_certs(live)
      runner = HttpsRunner.new
      stdout = StringIO.new
      original_stdout = $stdout
      $stdout = stdout

      certbot_for(production_config(dir), runner: runner, live_root: live).status(json: true)

      data = JSON.parse(stdout.string)
      assert_equal 'mitsubachi.shiosalt.com', data.fetch('frontend_hostname')
      assert_equal 'mitsubachi-api.shiosalt.com', data.fetch('api_hostname')
      assert_equal true, data.fetch('certbot_timer').fetch('enabled')
    ensure
      $stdout = original_stdout
    end
  end

  def test_https_dry_run_does_not_write_or_require_certificates
    Dir.mktmpdir do |dir|
      live = File.join(dir, 'live')
      runner = HttpsRunner.new(dry_run: true)
      nginx = FakeNginxForHttps.new
      logger = StringIO.new

      certbot_for(production_config(dir), runner: runner, nginx: nginx, live_root: live, logger: logger).enable(staging: true)

      refute_path_exists live
      assert_equal %w[public_http_challenge public_https], nginx.installs
      assert_includes logger.string, '[DRY-RUN] verify certificate mitsubachi.shiosalt.com staging=true'
    end
  end

  def test_Certbot後の疎通確認は外向きURLではなくlocalhostを使用する
    config = production_config('/tmp/mitsubachi-test')
    health = FakeHealth.new
    certbot = certbot_for(config, runner: HttpsRunner.new, health: health)

    certbot.send(:https_health_check)

    assert_equal 'http://127.0.0.1/', health.calls[0][0]
    assert_equal 'mitsubachi.shiosalt.com', health.calls[0][1][:host]
    assert_equal 'http://127.0.0.1:3000/api/health/live', health.calls[1][0]
    assert_equal 'mitsubachi-api.shiosalt.com', health.calls[1][1][:host]
    assert_equal 'http://127.0.0.1:3000/api/health/ready', health.calls[2][0]
    assert_equal 'mitsubachi-api.shiosalt.com', health.calls[2][1][:host]
  end

  def test_Certbotのstatus表示もlocalhostへHost付きで接続する
    config = production_config('/tmp/mitsubachi-test')
    runner = HttpsRunner.new
    certbot = certbot_for(config, runner: runner)

    assert certbot.send(:local_api_health_result, 'live')

    command = runner.commands.last
    assert_equal %w[curl -fsS -o /dev/null -H], command[0, 5]
    assert_equal 'Host: mitsubachi-api.shiosalt.com', command[5]
    assert_equal 'http://127.0.0.1:3000/api/health/live', command[6]
    refute command.any? { |part| part.include?('http://mitsubachi-api.shiosalt.com') }
    refute command.any? { |part| part.include?('https://mitsubachi-api.shiosalt.com') }
  end

  def test_health_check_sends_public_host_header
    request = capture_health_request do |url|
      MitsubachiInfra::HealthCheck.new(logger: StringIO.new).check!(url, host: 'mitsubachi-api.shiosalt.com')
    end

    assert_equal 'mitsubachi-api.shiosalt.com', request['Host']
  end

  def test_health_check_sends_lan_host_header
    request = capture_health_request do |url|
      MitsubachiInfra::HealthCheck.new(logger: StringIO.new).check!(url, host: '192.168.1.50')
    end

    assert_equal '192.168.1.50', request['Host']
  end

  def test_health_check_requires_host_for_local_internal_url
    error = assert_raises(MitsubachiInfra::Error) do
      MitsubachiInfra::HealthCheck.new(logger: StringIO.new)
                                  .check!('http://127.0.0.1:3000/api/health/ready', attempts: 1, delay: 0)
    end

    assert_includes error.message, 'health check Host header is required'
  end

  def test_health_check_host_header_200_succeeds
    capture_health_sequence([200]) do |requests|
      assert MitsubachiInfra::HealthCheck.new(logger: StringIO.new)
                                        .check!('http://127.0.0.1:3000/api/health/ready',
                                                host: 'mitsubachi-api.shiosalt.com', attempts: 1, delay: 0)
      assert_equal 'mitsubachi-api.shiosalt.com', requests.first['Host']
    end
  end

  def test_health_checkは403を再試行して後続成功を許容する
    io = StringIO.new
    capture_health_sequence([403, 200]) do |requests|
      result = MitsubachiInfra::HealthCheck.new(logger: io)
                                           .check!('http://127.0.0.1:3000/api/health/ready',
                                                   host: 'mitsubachi-api.shiosalt.com', attempts: 2, delay: 0)

      assert_equal 2, requests.length
      assert_equal 2, result.attempts
      assert_includes io.string, 'result=http_403'
      assert_includes io.string, '[OK] health check passed 2/2'
    end
  end

  def test_health_checkはconnection_refusedを再試行する
    capture_health_sequence([Errno::ECONNREFUSED.new, 200]) do |requests|
      assert MitsubachiInfra::HealthCheck.new(logger: StringIO.new)
                                        .check!('http://127.0.0.1:3000/api/health/ready',
                                                host: 'mitsubachi-api.shiosalt.com', attempts: 2, delay: 0)
      assert_equal 1, requests.length
    end
  end

  def test_health_checkは全試行失敗後にだけ失敗する
    capture_health_sequence([503, 503]) do |requests|
      error = assert_raises(MitsubachiInfra::Error) do
        MitsubachiInfra::HealthCheck.new(logger: StringIO.new)
                                    .check!('http://127.0.0.1:3000/api/health/ready',
                                            host: 'mitsubachi-api.shiosalt.com', attempts: 2, delay: 0)
      end
      assert_equal 2, requests.length
      assert_includes error.message, 'after 2 attempts'
    end
  end

  def test_health_check_accepts_redirect_when_enabled
    capture_health_sequence([301]) do |requests|
      assert MitsubachiInfra::HealthCheck.new(logger: StringIO.new)
                                        .check!('http://127.0.0.1/',
                                                host: 'mitsubachi.shiosalt.com', attempts: 1, delay: 0,
                                                allow_redirect: true)
      assert_equal 'mitsubachi.shiosalt.com', requests.first['Host']
    end
  end

  def test_backend_deploy_health_check_uses_internal_url_and_api_host
    config = production_config('/tmp/mitsubachi-test')
    backend = MitsubachiInfra::Deployment::Backend.new(config: config, runner: RecordingRunner.new,
                                                       systemd: MitsubachiInfra::Systemd.new(runner: RecordingRunner.new),
                                                       health: FakeHealth.new)

    assert_equal 'http://127.0.0.1:3000/api/health/ready', backend.send(:backend_health_url)
    assert_equal 'mitsubachi-api.shiosalt.com', config.health_host
  end

  def test_rollback_backend_health_check_uses_internal_url
    config = production_config('/tmp/mitsubachi-test')
    rollback = MitsubachiInfra::Deployment::Rollback.new(config: config, runner: RecordingRunner.new,
                                                         systemd: MitsubachiInfra::Systemd.new(runner: RecordingRunner.new),
                                                         health: FakeHealth.new)

    assert_equal 'http://127.0.0.1:3000/api/health/ready', rollback.send(:backend_health_url)
  end

  def test_frontend切り戻しのhealth_checkはlocalhostとfrontend_hostを使用する
    config = production_config('/tmp/mitsubachi-test')
    rollback = MitsubachiInfra::Deployment::Rollback.new(config: config, runner: RecordingRunner.new,
                                                         systemd: MitsubachiInfra::Systemd.new(runner: RecordingRunner.new),
                                                         health: FakeHealth.new)

    assert_equal 'http://127.0.0.1/', rollback.send(:frontend_health_url)
    assert_equal 'mitsubachi.shiosalt.com', rollback.send(:frontend_health_host)
  end

  def test_production_backend_health_check_uses_internal_url
    config = production_config('/tmp/mitsubachi-test')
    production = MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: RecordingRunner.new,
                                                logger: StringIO.new)

    assert_equal 'http://127.0.0.1:3000/api/health/ready', production.send(:backend_health_url)
  end

  def test_production_checkの疎通確認もlocalhostと設定Hostを使用する
    config = production_config('/tmp/mitsubachi-test')
    production = MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: RecordingRunner.new,
                                                 logger: StringIO.new)

    request = capture_health_request do |_url|
      assert production.send(:http_ok?, 'http://127.0.0.1/', host: config.frontend_host)
    end

    assert_equal 'mitsubachi.shiosalt.com', request['Host']
  end

  def test_lan_health_host_uses_server_ip_with_internal_url
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data(
      'deployment_mode' => 'lan',
      'server_ip' => '192.168.10.151'
    ))
    backend = MitsubachiInfra::Deployment::Backend.new(config: config, runner: RecordingRunner.new,
                                                       systemd: MitsubachiInfra::Systemd.new(runner: RecordingRunner.new),
                                                       health: FakeHealth.new)

    assert_equal 'http://127.0.0.1:3000/api/health/ready', backend.send(:backend_health_url)
    assert_equal '192.168.10.151', config.health_host
  end

  def test_generated_files_do_not_reference_3001
    paths = %w[
      README.md
      docs/commands.md
      docs/environment-variables.md
      docs/mail-delivery.md
      docs/production-deployment.md
      docs/troubleshooting.md
      env/rails.env.example
      nginx/mitsubachi-local.conf
      scripts/deploy_api.sh
      scripts/rollback_api.sh
      scripts/verify_installation.sh
      templates/nginx/lan.conf.erb
      templates/nginx/public_http_challenge.conf.erb
      templates/nginx/public_https.conf.erb
      templates/systemd/mitsubachi-api.service.erb
    ]
    offenders = paths.select { |path| File.read(File.join(ROOT, path)).include?('3001') }

    assert_empty offenders
  end

  def test_systemd_commands_restart_and_enable_worker_now
    runner = RecordingRunner.new
    systemd = MitsubachiInfra::Systemd.new(runner: runner)
    systemd.restart('mitsubachi-api.service')
    systemd.enable_now('mitsubachi-worker.service')

    assert_includes runner.commands, %w[systemctl restart mitsubachi-api.service]
    assert_includes runner.commands, %w[systemctl enable --now mitsubachi-worker.service]
  end

  def test_production_rejects_active_caddy_before_nginx
    config = production_config('/tmp/mitsubachi-test')
    runner = RecordingRunner.new
    production = MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: runner, logger: StringIO.new)

    error = assert_raises(MitsubachiInfra::Error) { production.send(:reject_caddy_conflict!) }
    assert_includes error.message, 'Caddy is active'
  end

  def test_nginx_can_render_explicit_default_server
    config = MitsubachiInfra::Configuration.new('/missing', data: config_data('nginx' => {
                                                                                 'default_server' => true,
                                                                                 'remove_default_site' => false
                                                                               }))
    rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                 .render(mode: 'public_http_challenge')

    assert_equal 2, rendered.scan('default_server').length
  end

  def test_nginx_install_removes_ubuntu_default_before_test
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      default_available = File.join(dir, 'sites-available', 'default')
      FileUtils.mkdir_p(File.dirname(default_available))
      File.write(default_available, "server { listen 80 default_server; }\n")
      FileUtils.ln_sf(default_available, paths[:ubuntu_default])
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 0])
      build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge',
                                                                 remove_default_site: true)

      commands = runner.commands.map { |command| command.join(' ') }
      assert commands.any? { |command| command == "rm -f #{paths[:ubuntu_default]}" }
      assert commands.index { |command| command.start_with?("rm -f #{paths[:ubuntu_default]}") } <
             commands.rindex { |command| command == 'nginx -t' }
      assert commands.rindex { |command| command == 'nginx -t' } <
             commands.index { |command| command == 'systemctl reload nginx' }
      refute_path_exists paths[:ubuntu_default]
    end
  end

  def test_nginx_install_succeeds_with_existing_default_site_when_not_default
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      default_available = File.join(dir, 'sites-available', 'default')
      FileUtils.mkdir_p(File.dirname(default_available))
      File.write(default_available, "server { listen 80 default_server; }\n")
      FileUtils.ln_sf(default_available, paths[:ubuntu_default])
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 0])

      build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge')

      assert_path_exists paths[:ubuntu_default]
      assert_path_exists paths[:target]
      assert runner.commands.none? { |command| command == ['rm', '-f', paths[:ubuntu_default]] }
    end
  end

  def test_nginx_install_skips_write_backup_and_reload_when_rendered_content_matches
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      config = production_config(dir)
      nginx = build_nginx(config, RecordingRunner.new, paths)
      File.write(paths[:nginx_conf], nginx.render_nginx_conf)
      File.write(paths[:logging_conf], nginx.render_logging_conf)
      File.write(paths[:target], nginx.render(mode: 'public_http_challenge'))
      FileUtils.ln_sf(paths[:target], paths[:enabled])
      runner = NginxFilesystemRunner.new(nginx_statuses: [0])

      build_nginx(config, runner, paths).install(mode: 'public_http_challenge')

      assert_equal [%w[nginx -t]], runner.commands
      refute_path_exists paths[:backup_root]
    end
  end

  def test_nginx_install_backs_up_nginx_conf_and_tests_staged_config_before_rename
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 0, 0])

      build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge')

      commands = runner.commands.map { |command| command.join(' ') }
      backup = commands.index { |command| command.start_with?("cp -a #{paths[:nginx_conf]} #{paths[:backup_root]}/") }
      staged_test = commands.index { |command| command.start_with?("nginx -t -c #{paths[:nginx_conf]}.mitsubachi-") }
      rename = commands.index { |command| command.start_with?("mv -f #{paths[:nginx_conf]}.mitsubachi-") }
      reload = commands.index('systemctl reload nginx')

      refute_nil backup
      refute_nil staged_test
      refute_nil rename
      refute_nil reload
      assert backup < staged_test
      assert staged_test < rename
      assert rename < reload
      assert_path_exists Dir.glob(File.join(paths[:backup_root], '*', 'nginx.conf')).first
    end
  end

  def test_nginx_detects_default_server_in_other_file_when_candidate_is_default
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      File.write(File.join(paths[:conf_d], 'other.conf'), "server { listen 80 default_server; }\n")
      config = MitsubachiInfra::Configuration.new('/missing', data: config_data('nginx' => {
                                                                                 'default_server' => true,
                                                                                 'remove_default_site' => false
                                                                               }))

      error = assert_raises(MitsubachiInfra::Error) do
        build_nginx(config, NginxFilesystemRunner.new(nginx_statuses: [0]), paths).install(mode: 'public_http_challenge')
      end

      assert_includes error.message, 'default_server would be duplicated'
      assert_includes error.message, 'other.conf'
    end
  end

  def test_nginx_install_skips_missing_default_site
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 0])

      build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge',
                                                                 remove_default_site: true)

      assert runner.commands.none? { |command| command == ['rm', '-f', paths[:ubuntu_default]] }
    end
  end

  def test_nginx_rolls_back_when_nginx_test_fails
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      File.write(paths[:target], "old config\n")
      FileUtils.ln_sf(paths[:target], paths[:enabled])
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 1, 0])

      assert_raises(MitsubachiInfra::CommandError) do
        build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge')
      end

      assert_equal "old config\n", File.read(paths[:target])
      assert_equal paths[:target], File.readlink(paths[:enabled])
      assert_equal 3, runner.commands.count { |command| command[0, 2] == %w[nginx -t] }
      assert runner.commands.none? { |command| command == ['systemctl', 'reload', 'nginx'] }
    end
  end

  def test_nginx_reports_original_and_rollback_errors
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      File.write(paths[:target], "old config\n")
      FileUtils.ln_sf(paths[:target], paths[:enabled])
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 1, 1])

      error = assert_raises(MitsubachiInfra::Error) do
        build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge')
      end

      assert_includes error.message, 'nginx rollback failed'
      assert_includes error.message, 'original_error='
      assert_includes error.message, "restored #{paths[:target]}"
      assert_includes error.message, 'rollback_stderr=nginx: [emerg] duplicate default server'
    end
  end

  def test_nginx_refuses_to_start_when_initial_config_is_broken
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      runner = NginxFilesystemRunner.new(nginx_statuses: [1])

      error = assert_raises(MitsubachiInfra::Error) do
        build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge')
      end

      assert_includes error.message, 'existing Nginx configuration is broken'
      refute_path_exists paths[:target]
    end
  end

  def test_nginx_dry_run_does_not_change_files
    Dir.mktmpdir do |dir|
      paths = prepare_nginx_tree(dir)
      File.write(paths[:target], "old config\n")
      runner = NginxFilesystemRunner.new(nginx_statuses: [0, 0], dry_run: true)

      build_nginx(production_config(dir), runner, paths).install(mode: 'public_http_challenge',
                                                                 remove_default_site: true)

      assert_equal "old config\n", File.read(paths[:target])
    end
  end

  def test_release_manager_keeps_current_release
    Dir.mktmpdir do |dir|
      runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
      manager = MitsubachiInfra::Deployment::ReleaseManager.new(root: dir, runner: runner, keep: 1)
      FileUtils.mkdir_p(manager.releases_dir)
      old = File.join(manager.releases_dir, 'old')
      current = File.join(manager.releases_dir, 'current')
      FileUtils.mkdir_p(old)
      sleep 1
      FileUtils.mkdir_p(current)
      manager.activate(current)
      manager.cleanup
      assert_path_exists current
      refute_path_exists old
    end
  end

  def test_release_manager_atomically_replaces_current_symlink
    Dir.mktmpdir do |dir|
      runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
      manager = MitsubachiInfra::Deployment::ReleaseManager.new(root: dir, runner: runner, keep: 5)
      FileUtils.mkdir_p(manager.releases_dir)
      old = File.join(manager.releases_dir, 'old')
      new_release = File.join(manager.releases_dir, 'new')
      FileUtils.mkdir_p(old)
      FileUtils.mkdir_p(new_release)
      File.symlink(old, manager.current_link)

      manager.activate(new_release)

      assert File.symlink?(manager.current_link)
      assert_equal new_release, File.realpath(manager.current_link)
      assert_empty Dir.glob(File.join(dir, '.current.tmp.*'))
    end
  end

  def test_release_manager_rejects_current_directory
    Dir.mktmpdir do |dir|
      runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: false)
      manager = MitsubachiInfra::Deployment::ReleaseManager.new(root: dir, runner: runner, keep: 5)
      FileUtils.mkdir_p(manager.releases_dir)
      release = File.join(manager.releases_dir, 'new')
      FileUtils.mkdir_p(release)
      FileUtils.mkdir_p(manager.current_link)

      error = assert_raises(MitsubachiInfra::Error) { manager.activate(release) }

      assert_includes error.message, 'current path exists and is not a symlink'
      assert_path_exists manager.current_link
    end
  end

  def test_release_id_contains_sha_and_random_suffix
    Dir.mktmpdir do |dir|
      runner = MitsubachiInfra::CommandRunner.new(logger: StringIO.new, dry_run: true)
      manager = MitsubachiInfra::Deployment::ReleaseManager.new(root: dir, runner: runner, keep: 5)
      id = manager.release_id('abcdef1234567890')
      assert_match(/abcdef123456/, id)
      assert_match(/\d{8}T\d{6}Z-abcdef123456-\d+-[0-9a-f]{6}/, id)
    end
  end

  def production_config(root)
    MitsubachiInfra::Configuration.new('/missing', data: config_data(
      'deployment_mode' => 'public',
      'deploy' => MitsubachiInfra::Configuration::DEFAULT.fetch('deploy').merge('app_root' => File.join(root,
                                                                                                        'legacy')),
      'server' => {
        'deploy_user' => 'deploy',
        'server_id' => 'test-production'
      },
      'domains' => {
        'frontend' => 'mitsubachi.shiosalt.com',
        'api' => 'mitsubachi-api.shiosalt.com'
      },
      'paths' => {
        'rails_root' => File.join(root, 'rails'),
        'frontend_root' => File.join(root, 'frontend'),
        'rails_env' => File.join(root, 'etc', 'rails.env'),
        'frontend_env' => File.join(root, 'etc', 'frontend.env'),
        'server_id' => File.join(root, 'etc', 'server-id')
      },
      'ports' => {
        'rails' => 3000,
        'http' => 80,
        'https' => 443,
        'minecraft' => [25_565, 25_566]
      },
      'https' => {
        'frontend_host' => 'mitsubachi.shiosalt.com',
        'api_host' => 'mitsubachi-api.shiosalt.com',
        'email' => 'ops@example.com',
        'challenge' => 'http-01',
        'acme_webroot' => '/var/lib/mitsubachi/acme',
        'enable_hsts' => false
      },
      'release' => {
        'backup_root' => File.join(root, 'backups', 'releases'),
        'maintenance_flag' => File.join(root, 'var', 'lib', 'maintenance.enabled'),
        'update_marker' => File.join(root, 'run', 'update-in-progress'),
        'smoke_test' => {
          'command' => %w[npm run smoke:production],
          'credentials_file' => File.join(root, 'etc', 'smoke-test.env'),
          'removed_manifest' => File.join(root, 'etc', 'removed-routes.yml'),
          'timeout_seconds' => 900
        }
      }
    ))
  end

  def test_installはsmoke認証情報と廃止route_manifestを安全に自動生成する
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      installer = MitsubachiInfra::Installer.new(config: config, runner: RecordingRunner.new,
                                                 repo_root: ROOT, output: StringIO.new)

      installer.send(:install_env_files)

      credentials = config.fetch('release').fetch('smoke_test').fetch('credentials_file')
      manifest = config.fetch('release').fetch('smoke_test').fetch('removed_manifest')
      assert_path_exists credentials
      assert_equal 0o600, File.stat(credentials).mode & 0o777
      assert_includes File.read(credentials), 'MEMBER_TOKEN='
      assert_path_exists manifest
      assert_equal "removed_endpoints: []\nremoved_pages: []\n", File.read(manifest)
    end
  end

  def test_nginx_public_template_renders_frontend_and_api_domains
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      rendered = MitsubachiInfra::Nginx.new(config: config, runner: RecordingRunner.new, repo_root: ROOT)
                                  .render(mode: 'public_https')
      assert_includes rendered, 'mitsubachi.shiosalt.com'
      assert_includes rendered, 'mitsubachi-api.shiosalt.com'
      assert_includes rendered, 'error_page 404 =200 /index.html'
      assert_includes rendered, 'proxy_pass http://127.0.0.1:3000'
    end
  end

  def test_production_bootstrap_dry_run_does_not_use_ssh_or_write_real_paths
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      io = StringIO.new
      runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: true)
      production = MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: runner, logger: io)
      production.bootstrap
      refute_includes io.string, 'ssh '
      assert_includes io.string, 'apt-get install'
      assert_includes io.string, 'ufw allow 25565/tcp'
      assert_includes io.string, 'ufw allow 25566/tcp'
      refute_path_exists File.join(dir, 'etc', 'rails.env')
    end
  end

  def test_server_id_mismatch_stops_production_check
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      FileUtils.mkdir_p(File.join(dir, 'etc'))
      File.write(File.join(dir, 'etc', 'server-id'), "other\n")
      io = StringIO.new
      runner = MitsubachiInfra::CommandRunner.new(logger: io, dry_run: false)
      production = MitsubachiInfra::Production.new(config: config, repo_root: ROOT, runner: runner, logger: io)
      assert_raises(MitsubachiInfra::ValidationError) { production.production_check }
    end
  end

  def test_systemd_worker_template_uses_bin_jobs_and_rails_env
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      @config = config
      rendered = ERB.new(File.read(File.join(ROOT, 'templates', 'systemd', 'mitsubachi-jobs.service.erb')),
                         trim_mode: '-').result(binding)
      assert_includes rendered, "EnvironmentFile=#{File.join(dir, 'etc', 'rails.env')}"
      assert_includes rendered, "ExecStartPre=/usr/bin/test -f #{File.join(dir, 'rails', 'current', 'bin/jobs')}"
      assert_includes rendered, 'bundle exec bin/jobs'
    end
  end

  def test_systemd_api_template_checks_preview_cache_without_requiring_media_tools
    Dir.mktmpdir do |dir|
      config = production_config(dir)
      @config = config
      rendered = ERB.new(File.read(File.join(ROOT, 'templates', 'systemd', 'mitsubachi-api.service.erb')),
                         trim_mode: '-').result(binding)

      assert_includes rendered, 'Environment=PATH='
      assert_includes rendered, ':/usr/bin:'
      assert_includes rendered, 'ExecStartPre=/usr/bin/test -d /mnt/external-hdd/mitsubachi/files/previews'
      assert_includes rendered, 'ExecStartPre=/usr/bin/test -w /mnt/external-hdd/mitsubachi/files/previews'
      refute_match(/ExecStartPre=.*ffmpeg/, rendered)
      refute_match(/ExecStartPre=.*vips/, rendered)
    end
  end
end
