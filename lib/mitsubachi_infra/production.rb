# frozen_string_literal: true

require 'English'
require 'erb'
require 'etc'
require 'fileutils'
require 'json'
require 'net/http'
require 'securerandom'
require 'time'
require 'tmpdir'
require 'uri'
require_relative 'certbot'
require_relative 'deploy_user'
require_relative 'deployment/github_deployments'
require_relative 'deployment/host_configuration'
require_relative 'env_templates'
require_relative 'errors'
require_relative 'frontend_env'
require_relative 'health_check'
require_relative 'nginx'
require_relative 'node_runtime'
require_relative 'rails_command'
require_relative 'ruby_runtime'
require_relative 'server_identity'
require_relative 'systemd'

module MitsubachiInfra
  class Production
    API_SERVICE = 'mitsubachi-api.service'
    JOBS_SERVICE = 'mitsubachi-worker.service'

    def initialize(config:, repo_root:, runner:, logger:, host_configuration: nil, github_deployments: nil)
      @config = config
      @repo_root = repo_root
      @runner = runner
      @logger = logger
      @host_configuration = host_configuration
      @github_deployments = github_deployments
    end

    def bootstrap
      warn_dirty_infra_tree
      check_server_id(allow_create: true)
      install_packages
      ensure_deploy_user
      NodeRuntime.new(config: @config, runner: @runner).ensure!
      RubyRuntime.new(config: deploy_config, runner: @runner).ensure!
      install_directories
      install_env_files
      install_systemd_units
      install_nginx
      configure_ufw
      verify_install
      production_check
    end

    def verify_server!
      check_server_id
    end

    def deploy(target, backend_ref: nil, frontend_ref: nil)
      warn_dirty_infra_tree
      check_server_id
      case target
      when 'backend' then deploy_backend(ref: backend_ref)
      when 'frontend' then deploy_frontend(ref: frontend_ref)
      when 'all'
        deploy_backend(ref: backend_ref)
        deploy_frontend(ref: frontend_ref)
      else
        raise ValidationError, 'deploy target must be all, backend, or frontend'
      end
    end

    def rollback(target)
      check_server_id
      case target
      when 'backend' then rollback_root(@config.fetch('paths').fetch('rails_root'),
                                        restart: [API_SERVICE, JOBS_SERVICE])
      when 'frontend' then rollback_root(@config.fetch('paths').fetch('frontend_root'), restart: [])
      when 'all'
        rollback_root(@config.fetch('paths').fetch('rails_root'), restart: [API_SERVICE, JOBS_SERVICE])
        rollback_root(@config.fetch('paths').fetch('frontend_root'), restart: [])
      else
        raise ValidationError, 'rollback target must be all, backend, or frontend'
      end
    end

    def production_check(register_identity: true)
      check_server_id(allow_create: register_identity) unless @runner.dry_run && !register_identity
      @logger.puts('[LOCAL] Running on production host')
      @logger.puts("[LOCAL] Deploy user: #{success?('id', deploy_user) ? 'ok' : 'missing'}")
      @logger.puts("[LOCAL] Nginx active: #{if privileged_success?('systemctl', 'is-active', '--quiet',
                                                                   'nginx')
                                              'yes'
                                            else
                                              'no'
                                            end}")
      @logger.puts("[LOCAL] Rails API service: #{if privileged_success?('systemctl', 'is-active', '--quiet',
                                                                        API_SERVICE)
                                                   'active'
                                                 else
                                                   'inactive'
                                                 end}")
      @logger.puts("[LOCAL] Solid Queue worker: #{if privileged_success?('systemctl', 'is-active', '--quiet',
                                                                         JOBS_SERVICE)
                                                    'active'
                                                  else
                                                    'inactive'
                                                  end}")
      frontend_doctor_lines.each { |line| @logger.puts(line) }
      @logger.puts("[LOCAL] Nginx validation: #{privileged_success?('nginx', '-t') ? 'ok' : 'failed'}")
      @logger.puts("[LOCAL] Minecraft ports preserved in configuration: #{minecraft_ports.join(', ')}")
      @logger.puts("[LOCAL] Frontend via Nginx: #{http_ok?('http://127.0.0.1/', host: @config.frontend_host) ? 'OK' : 'not verified'}")
      @logger.puts("[LOCAL] API readiness: #{http_ok?(backend_health_url, host: @config.api_host) ? 'OK' : 'not verified'}")
    end

    def doctor
      @logger.puts("[LOCAL] Ruby: #{RUBY_VERSION}")
      @logger.puts("[LOCAL] Git: #{success?('git', '--version') ? 'ok' : 'missing'}")
      @logger.puts("[LOCAL] Nginx: #{success?('which', 'nginx') ? 'ok' : 'missing'}")
      production_check(register_identity: false)
    end

    def doctor_frontend
      frontend_doctor_lines.each { |line| @logger.puts(line) }
    end

    def mail_test(to:)
      raise ValidationError, '--to is required' if to.to_s.empty?

      check_server_id
      script = <<~RUBY
        raise "MAIL_FROM is not configured" if ENV["MAIL_FROM"].to_s.empty?
        raise "RESEND_API_KEY is not configured" if ENV["RESEND_API_KEY"].to_s.empty?
        ActionMailer::Base.mail(to: #{to.inspect}, from: ENV.fetch("MAIL_FROM"), subject: "Mitsubachi production mail test", body: "Mitsubachi production mail test.").deliver_now
        puts "mail-test delivered"
      RUBY
      rails_command.runner(script, release: File.join(@config.fetch('paths').fetch('rails_root'), 'current'),
                                   timeout: 300)
    end

    private

    def deploy_backend(ref: nil)
      root = @config.fetch('paths').fetch('rails_root')
      app = @config.fetch('backend')
      release = create_git_release(root: root, repository: app.fetch('repository'), ref: ref || app.fetch('ref'),
                                   label: 'backend')
      previous = current_release(root)
      audio = Deployment::AudioWorker.new(config: @config, runner: @runner, logger: @logger)
      restart_audio = audio.active?
      begin
        install_backend(release)
        host_configuration.apply(backend: true, audio: restart_audio)
        activate(root, release)
        privileged('systemctl', 'restart', API_SERVICE)
        privileged('systemctl', 'restart', JOBS_SERVICE)
        privileged('systemctl', 'is-active', '--quiet', API_SERVICE)
        privileged('systemctl', 'is-active', '--quiet', JOBS_SERVICE)
        check_backend_health!
        audio.restart if restart_audio
        cleanup(root, keep: app.fetch('keep_releases'), protected_paths: [previous].compact)
        record_github_deployment('backend', app, release, ref || app.fetch('ref'))
      rescue StandardError => deploy_error
        FileUtils.rm_rf(release) unless @runner.dry_run || current_release(root) == release
        if previous && current_release(root) == release
          begin
            # systemd の WorkingDirectory=current により、旧 .ruby-version と Gem に同時に戻る。
            # 片方の復旧失敗でももう片方の再起動は試み、両サービスの復旧を検査する。
            activate(root, previous)
            privileged('systemctl', 'restart', API_SERVICE, allow_failure: true)
            privileged('systemctl', 'restart', JOBS_SERVICE, allow_failure: true)
            privileged('systemctl', 'is-active', '--quiet', API_SERVICE)
            privileged('systemctl', 'is-active', '--quiet', JOBS_SERVICE)
            check_backend_health!
            audio.restart if restart_audio
          rescue StandardError => rollback_error
            raise Error, "backend deploy failed: #{deploy_error.message}; rollback failed: #{rollback_error.message}"
          end
        end
        raise
      end
    end

    def deploy_frontend(ref: nil)
      root = @config.fetch('paths').fetch('frontend_root')
      app = @config.fetch('frontend')
      release = create_git_release(root: root, repository: app.fetch('repository'), ref: ref || app.fetch('ref'),
                                   label: 'frontend')
      previous = current_release(root)
      begin
        @runner.deploy('npm', 'ci', config: deploy_config, chdir: release, timeout: 1800)
        env = FrontendEnv.new(config: @config, logger: @logger)
        env.log_summary(build_dir: release)
        @runner.deploy(*app.fetch('build_command'), config: deploy_config, chdir: release, timeout: 1800,
                                                    env: env.build_env)
        verify_frontend_build_output(release, env: env)

        @logger.puts("[SWITCH] frontend current -> #{release}")
        activate(root, release)
        host_configuration.apply(frontend: true)
        privileged('nginx', '-t')
        privileged('systemctl', 'reload', 'nginx')
        HealthCheck.new(logger: @logger).check!(frontend_health_url, dry_run: @runner.dry_run,
                                                                     host: frontend_health_host,
                                                                     allow_redirect: @config.public?)
        cleanup(root, keep: app.fetch('keep_releases'))
        record_github_deployment('frontend', app, release, ref || app.fetch('ref'))
      rescue StandardError
        if previous && current_release(root) == release
          activate(root, previous)
          privileged('systemctl', 'reload', 'nginx')
        end
        FileUtils.rm_rf(release) unless @runner.dry_run || current_release(root) == release
        raise
      end
    end

    def host_configuration
      @host_configuration ||= Deployment::HostConfiguration.new(config: @config, runner: @runner,
                                                                 repo_root: @repo_root, logger: @logger)
    end

    # 単体デプロイ成功後の付帯処理。記録の失敗でデプロイを失敗扱いにしない。
    def record_github_deployment(component, app, release, ref)
      return if @runner.dry_run

      revision = File.join(release, 'REVISION')
      sha = File.file?(revision) ? File.read(revision).strip : nil
      recorder = @github_deployments || Deployment::GithubDeployments.new(config: @config, logger: @logger)
      recorder.record(components: { component => { repository: app.fetch('repository'), sha: sha, ref: ref } },
                      release_id: File.basename(release))
    rescue StandardError => e
      @logger.puts("[GITHUB] WARN could not record #{component} deployment: #{e.message}")
    end

    def create_git_release(root:, repository:, ref:, label:)
      unless ref.match?(/\A[0-9a-f]{7,40}\z/i)
        @runner.deploy('git', 'ls-remote', '--exit-code', repository, ref, config: deploy_config, timeout: 120)
      end
      release = File.join(root, 'releases', release_name(label))
      @runner.deploy('git', 'clone', '--no-checkout', repository, release, config: deploy_config, timeout: 1800)
      @runner.deploy('git', 'fetch', '--prune', 'origin', ref, config: deploy_config, chdir: release, timeout: 1800)
      sha = @runner.deploy('git', 'rev-parse', '--verify', 'FETCH_HEAD^{commit}', config: deploy_config,
                                                                                  chdir: release).stdout.strip
      @runner.deploy('git', 'checkout', '--detach', sha, config: deploy_config, chdir: release)
      write_release_info(release, repository: repository, requested_ref: ref, resolved_sha: sha)
      release
    end

    def install_backend(release)
      ensure_required_rails_env!
      # Ruby ビルド・Gem 導入・Rails 起動検査は current と稼働中の Puma に触れる前に完了させる。
      RubyRuntime.new(config: deploy_config, runner: @runner).ensure!(release: release)
      install_bundler(release)
      @runner.deploy('bundle', 'config', 'set', '--local', 'deployment', 'true', config: deploy_config, chdir: release)
      @runner.deploy('bundle', 'config', 'set', '--local', 'without', 'development test', config: deploy_config,
                                                                                          chdir: release)
      @runner.deploy('bundle', 'install', config: deploy_config, chdir: release, timeout: 1800)
      rails_command.runner("ActiveRecord::Base.connection.execute('SELECT 1')", release: release, timeout: 300)
      rails_command.runner('Rails.application.eager_load!', release: release, timeout: 300)
      rails_command.rails('db:migrate', release: release, timeout: 1800)
      @runner.deploy('test', '-f', 'bin/jobs', config: deploy_config, chdir: release)
      rails_command.rails('zeitwerk:check', release: release, timeout: 300)
      rails_command.runner(
        "abort 'queue adapter is not solid_queue' unless Rails.application.config.active_job.queue_adapter.to_s == 'solid_queue'",
        release: release,
        timeout: 300
      )
    end

    def install_bundler(release)
      RubyRuntime.new(config: deploy_config, runner: @runner).ensure_bundler!(release: release)
    end

    def install_packages
      privileged('apt-get', 'update', timeout: 1800)
      privileged('apt-get', 'install', '-y', 'git', 'curl', 'ca-certificates', 'build-essential', 'ruby-full',
                 'postgresql-client', 'nginx', 'ufw', 'certbot', 'python3-certbot-nginx', 'rsync',
                 'autoconf', 'bison', 'patch', 'pkg-config', 'libssl-dev', 'libyaml-dev', 'zlib1g-dev',
                 'libreadline-dev', 'libffi-dev', 'libgmp-dev', 'libpq-dev',
                 timeout: 1800)
    end

    def ensure_deploy_user
      DeployUser.new(config: deploy_config, runner: @runner).ensure!
    end

    def install_directories
      [@config.fetch('paths').fetch('rails_root'), @config.fetch('paths').fetch('frontend_root')].each do |root|
        privileged('install', '-d', '-o', deploy_user, '-g', deploy_user, '-m', '0755', root,
                   File.join(root, 'releases'), File.join(root, 'shared'))
      end
      privileged('install', '-d', '-o', 'root', '-g', deploy_user, '-m', '0750', '/etc/mitsubachi')
    end

    def install_env_files
      rails_path = @config.fetch('paths').fetch('rails_env')
      frontend_path = @config.fetch('paths').fetch('frontend_env')
      smoke = @config.fetch('release').fetch('smoke_test')
      credentials_path = smoke.fetch('credentials_file')
      manifest_path = smoke.fetch('removed_manifest')
      unless File.exist?(rails_path) || @runner.dry_run
        atomic_write(rails_path, EnvTemplates.rails_env(@config), owner: 'root', group: deploy_user,
                                                                  mode: '0640')
      end
      if File.exist?(frontend_path)
        @logger.puts("[LOCAL] keeping existing #{frontend_path}")
      elsif @runner.dry_run
        @logger.puts("[DRY-RUN] write #{frontend_path}")
      else
        atomic_write(frontend_path, EnvTemplates.frontend_env(@config), owner: 'root', group: deploy_user,
                                                                  mode: '0640')
      end
      unless File.exist?(credentials_path)
        atomic_write(credentials_path,
                     "# 統合releaseではbackendが短寿命認証を自動生成するため未設定で構いません。\n",
                     owner: 'root', group: 'root', mode: '0600')
      end
      unless File.exist?(manifest_path)
        atomic_write(manifest_path, "removed_endpoints: []\nremoved_pages: []\n",
                     owner: 'root', group: 'root', mode: '0644')
      end
    end

    def install_systemd_units
      {
        API_SERVICE => 'mitsubachi-api.service.erb',
        JOBS_SERVICE => 'mitsubachi-jobs.service.erb'
      }.each do |unit, template|
        content = ERB.new(File.read(File.join(@repo_root, 'templates', 'systemd', template)),
                          trim_mode: '-').result(binding)
        atomic_write("/etc/systemd/system/#{unit}", content, owner: 'root', group: 'root', mode: '0644')
      end
      privileged('systemctl', 'daemon-reload')
      privileged('systemctl', 'enable', API_SERVICE)
      privileged('systemctl', 'restart', API_SERVICE, allow_failure: true)
      privileged('systemctl', 'enable', '--now', JOBS_SERVICE)
    end

    def install_nginx
      reject_caddy_conflict!
      nginx = Nginx.new(config: @config, runner: @runner, repo_root: @repo_root)
      nginx.install(mode: @config.public? ? 'public_http_challenge' : 'lan')
      return unless @config.public?

      Certbot.new(config: @config, runner: @runner, nginx: nginx,
                  health: HealthCheck.new(logger: @logger), logger: @logger).enable(staging: false)
    rescue Error => e
      @logger.puts("warning: HTTPS enable failed; keeping HTTP configuration: #{e.message}")
    end

    def reject_caddy_conflict!
      return if @runner.dry_run
      return unless privileged_success?('systemctl', 'is-active', '--quiet', 'caddy')

      raise Error, 'Caddy is active; stop/disable Caddy before installing Nginx on 80/443'
    end

    def verify_install
      privileged('nginx', '-t')
      privileged('systemctl', 'is-active', '--quiet', API_SERVICE)
      privileged('systemctl', 'is-active', '--quiet', JOBS_SERVICE)
      check_backend_health!
      nginx_health_url = "http://127.0.0.1#{@config.fetch('backend').fetch('health_path')}/ready"
      privileged('curl', '-fsS', '-H', "Host: #{@config.health_host}", nginx_health_url)
      privileged('ss', '-ltn')
      @runner.deploy('ruby', '-e',
                     "abort RUBY_VERSION unless RUBY_VERSION == #{@config.fetch('runtime').fetch('ruby_version').inspect}",
                     config: deploy_config)
    end

    def configure_ufw
      privileged('ufw', 'allow', "#{@config.fetch('ports').fetch('http')}/tcp")
      privileged('ufw', 'allow', "#{@config.fetch('ports').fetch('https')}/tcp")
      privileged('ufw', 'allow', '22/tcp')
      minecraft_ports.each { |port| privileged('ufw', 'allow', "#{port}/tcp") }
    end

    def check_server_id(allow_create: false)
      if allow_create
        return ServerIdentity.new(config: @config, runner: @runner, logger: @logger).ensure!
      end

      expected = @config.fetch('server')['server_id'].to_s
      raise ValidationError, 'server.server_id is required' if expected.empty?

      path = @config.fetch('paths').fetch('server_id')
      actual = File.exist?(path) ? File.read(path).strip : ''
      return if actual == expected

      raise ValidationError,
            "server ID mismatch: expected #{expected}, got #{actual.empty? ? '(missing)' : actual}"
    end

    def ensure_required_rails_env!
      path = @config.fetch('paths').fetch('rails_env')
      text = File.exist?(path) ? File.read(path) : ''
      required = %w[DATABASE_URL DATABASE_CACHE_URL DATABASE_QUEUE_URL DATABASE_CABLE_URL RAILS_MASTER_KEY
                    SECRET_KEY_BASE RESEND_API_KEY MAIL_FROM]
      missing = required.reject { |key| text.match?(/^#{Regexp.escape(key)}=.+/) }
      raise Error, "missing Rails env keys: #{missing.join(', ')}" unless missing.empty? || @runner.dry_run
    end

    def rails_command
      @rails_command ||= RailsCommand.new(config: deploy_config, runner: @runner)
    end

    def verify_frontend_build_output(release, env:)
      env.verify_build_output!(release: release,
                               output_directory: @config.fetch('frontend').fetch('output_directory'),
                               dry_run: @runner.dry_run)
    end

    def frontend_health_url
      @config.public? ? 'http://127.0.0.1/' : "http://#{@config.fetch('server_ip')}/"
    end

    def frontend_health_host
      @config.public? ? @config.frontend_host : nil
    end

    def check_backend_health!
      HealthCheck.new(logger: @logger).check!(backend_health_url, dry_run: @runner.dry_run, host: @config.health_host)
    end

    def backend_health_url
      "http://127.0.0.1:#{@config.fetch('ports').fetch('rails')}#{@config.fetch('backend').fetch('health_path')}/ready"
    end

    def frontend_doctor_lines
      env_path = @config.fetch('paths').fetch('frontend_env')
      current = File.join(@config.fetch('paths').fetch('frontend_root'), 'current')
      index = File.join(current, @config.fetch('frontend').fetch('output_directory'), 'index.html')
      source = current_release(@config.fetch('paths').fetch('frontend_root')) || @config.frontend_repository_cache
      package_json = File.join(source, 'package.json')
      env = FrontendEnv.new(config: @config, logger: @logger)
      [
        "[FRONTEND] env file: #{File.exist?(env_path) ? 'ok' : 'missing'} #{env_path}",
        "[FRONTEND] env owner/mode: #{frontend_env_mode(env_path)}",
        "[FRONTEND] VITE_API_BASE_URL: #{env.vite_api_base_url.empty? ? 'missing' : env.vite_api_base_url}",
        "[FRONTEND] node: #{success?('node', '--version') ? 'ok' : 'missing'}",
        "[FRONTEND] npm: #{success?('npm', '--version') ? 'ok' : 'missing'}",
        "[FRONTEND] source package.json: #{File.exist?(package_json) ? 'ok' : "missing #{package_json}"}",
        "[FRONTEND] current symlink: #{File.symlink?(current) ? 'ok' : "missing #{current}"}",
        "[FRONTEND] public index.html: #{File.exist?(index) ? 'ok' : "missing #{index}"}",
        "[FRONTEND] nginx root: #{File.join(@config.fetch('paths').fetch('frontend_root'), 'current', @config.fetch('frontend').fetch('output_directory'))}"
      ]
    rescue Error => e
      ["[FRONTEND] configuration error: #{e.message}"]
    end

    def frontend_env_mode(path)
      return 'missing' unless File.exist?(path)

      stat = File.stat(path)
      "#{Etc.getpwuid(stat.uid).name}:#{Etc.getgrgid(stat.gid).name} #{format('%<mode>04o', mode: stat.mode & 0o777)}"
    rescue StandardError => e
      "unknown (#{e.message})"
    end

    def rollback_root(root, restart:)
      current = current_release(root)
      target = (release_paths(root) - [current]).last
      raise Error, "rollback target release is missing under #{root}" unless target

      activate(root, target)
      restart.each { |unit| privileged('systemctl', 'restart', unit) }
    end

    def activate(root, release)
      tmp = File.join(root, ".current.tmp.#{$PROCESS_ID}")
      current = File.join(root, 'current')
      return if @runner.dry_run

      assert_replaceable_current!(current)
      FileUtils.rm_f(tmp)
      File.symlink(release, tmp)
      File.rename(tmp, current)
    ensure
      FileUtils.rm_f(tmp) if tmp
    end

    def assert_replaceable_current!(current)
      return unless File.exist?(current) || File.symlink?(current)
      return if File.symlink?(current)

      raise Error, "current path exists and is not a symlink: #{current}"
    end

    def cleanup(root, keep:, protected_paths: [])
      protected = ([current_release(root)] + protected_paths).compact.map do |path|
        File.realpath(path)
      rescue StandardError
        path
      end
      candidates = release_paths(root)
      candidates[0, [candidates.length - keep.to_i, 0].max].each do |path|
        real = begin
          File.realpath(path)
        rescue StandardError
          path
        end
        next if protected.include?(real)

        FileUtils.rm_rf(path) unless @runner.dry_run
      end
    end

    def release_paths(root)
      Dir.glob(File.join(root, 'releases', '*')).select do |path|
        File.directory?(path)
      end.sort_by { |path| File.mtime(path) }
    end

    def current_release(root)
      link = File.join(root, 'current')
      File.symlink?(link) ? File.realpath(link) : nil
    rescue Errno::ENOENT
      nil
    end

    def write_release_info(release, repository:, requested_ref:, resolved_sha:)
      return if @runner.dry_run

      File.write(File.join(release, 'REVISION'), "#{resolved_sha}\n")
      File.write(File.join(release, 'release.json'), {
        repository: repository,
        requested_ref: requested_ref,
        resolved_commit_sha: resolved_sha,
        deployed_by: Etc.getlogin || ENV.fetch('USER', 'unknown'),
        deploy_started_at: Time.now.utc.iso8601
      }.to_json)
    end

    def atomic_write(path, content, owner:, group:, mode:)
      return @logger.puts("[DRY-RUN] write #{path}") if @runner.dry_run

      dir = File.dirname(path)
      tmp = File.join(Dir.tmpdir, ".#{File.basename(path)}.#{$PROCESS_ID}.tmp")
      File.write(tmp, content)
      File.chmod(mode.to_i(8), tmp)
      privileged('install', '-d', '-m', '0755', dir)
      privileged('cp', '-a', path, "#{path}.backup.#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}") if File.exist?(path)
      privileged('install', '-o', owner, '-g', group, '-m', mode, tmp, path)
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    def warn_dirty_infra_tree
      result = @runner.run('git', 'status', '--short', allow_failure: true)
      return if result.stdout.strip.empty?

      @logger.puts('[LOCAL] warning: mitsubachi-infra working tree has uncommitted changes')
    end

    def success?(*command)
      @runner.run(*command, allow_failure: true).success?
    end

    def privileged_success?(*command)
      privileged(*command, allow_failure: true).success?
    end

    def privileged(*command, **options)
      if Process.euid.zero?
        @runner.run(*command, **options)
      else
        @runner.run('sudo', '-n', *command, **options)
      end
    end

    def http_ok?(url, host: nil)
      return true if @runner.dry_run

      uri = URI(url)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5,
                                                    read_timeout: 5) do |http|
        request = Net::HTTP::Get.new(uri.request_uri)
        request['Host'] = host if host
        http.request(request)
      end
      response.code.to_i == 200
    rescue StandardError
      false
    end

    def release_name(label)
      "#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{label}-#{$PROCESS_ID}-#{SecureRandom.hex(3)}"
    end

    def deploy_config
      @deploy_config ||= Configuration.new(@config.path, data: @config.data.merge('deploy' => {
                                                                                    'user' => deploy_user,
                                                                                    'home' => "/home/#{deploy_user}",
                                                                                    'app_root' => File.dirname(@config.fetch('paths').fetch('rails_root'))
                                                                                  }))
    end

    def deploy_user
      @config.fetch('server').fetch('deploy_user')
    end

    def minecraft_ports
      @config.fetch('ports').fetch('minecraft')
    end
  end
end
