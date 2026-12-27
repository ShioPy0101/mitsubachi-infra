# frozen_string_literal: true

require 'English'
require 'erb'
require 'fileutils'
require 'rbconfig'
require 'securerandom'
require 'time'
require 'yaml'
require_relative 'atomic_writer'
require_relative 'audio_worker_environment'
require_relative 'certbot'
require_relative 'deploy_user'
require_relative 'env_templates'
require_relative 'health_check'
require_relative 'nginx'
require_relative 'node_runtime'
require_relative 'postgresql'
require_relative 'ruby_runtime'
require_relative 'server_identity'
require_relative 'systemd'

module MitsubachiInfra
  class Installer
    CLI_ROOT = '/opt/mitsubachi-infra'
    CLI_LINK = '/usr/local/bin/mitsubachi-infra'
    SELF_UPDATE_ENV = 'MITSUBACHI_INFRA_SELF_UPDATED'
    REQUIRED_CLI_RELEASE_FILES = %w[
      bin/mitsubachi-infra
      exe/mitsubachi-infra
      lib/mitsubachi_infra.rb
      lib/mitsubachi_infra/cli.rb
      lib/mitsubachi_infra/installer.rb
      lib/mitsubachi_infra/audio_worker_environment.rb
      lib/mitsubachi_infra/nginx.rb
      lib/mitsubachi_infra/maintenance_page.rb
      lib/mitsubachi_infra/systemd.rb
      lib/mitsubachi_infra/frontend_env.rb
      lib/mitsubachi_infra/health_check.rb
      lib/mitsubachi_infra/lock.rb
      lib/mitsubachi_infra/server_identity.rb
      lib/mitsubachi_infra/rails_command.rb
      lib/mitsubachi_infra/deployment/database_backup.rb
      lib/mitsubachi_infra/deployment/audio_jobs.rb
      lib/mitsubachi_infra/deployment/audio_worker.rb
      lib/mitsubachi_infra/deployment/build_record.rb
      lib/mitsubachi_infra/deployment/host_configuration.rb
      lib/mitsubachi_infra/deployment/diagnostics.rb
      lib/mitsubachi_infra/deployment/maintenance.rb
      lib/mitsubachi_infra/deployment/migration.rb
      lib/mitsubachi_infra/deployment/preflight.rb
      lib/mitsubachi_infra/deployment/prepared_release.rb
      lib/mitsubachi_infra/deployment/release.rb
      lib/mitsubachi_infra/deployment/release_manager.rb
      lib/mitsubachi_infra/deployment/release_report.rb
      lib/mitsubachi_infra/deployment/service_state.rb
      lib/mitsubachi_infra/deployment/smoke_tester.rb
      lib/mitsubachi_infra/deployment/step_result.rb
      templates/nginx/nginx.conf.erb
      templates/nginx/conf.d/mitsubachi-logging.conf.erb
      templates/nginx/lan.conf.erb
      templates/nginx/public_http_challenge.conf.erb
      templates/nginx/public_https.conf.erb
      templates/maintenance/page.html.erb
      templates/maintenance/bee.webp
      templates/maintenance/wash.webp
      templates/maintenance/zen-kaku-gothic-new-500.woff2
      templates/maintenance/zen-kaku-gothic-new-700.woff2
      templates/env/frontend.env.erb
      templates/systemd/mitsubachi-api.service.erb
      templates/systemd/mitsubachi-jobs.service.erb
      templates/systemd/mitsubachi-ai-internal.service.erb
      templates/systemd/mitsubachi-audio-worker.service.erb
      templates/systemd/mitsubachi-audio-export.service.erb
      templates/caddy/Caddyfile.erb
      env/config.yml.example
      env/audio-worker.env.example
      config/local.env.example
    ].freeze
    PACKAGES = %w[
      git curl ca-certificates build-essential postgresql postgresql-contrib
      nginx ufw certbot python3-certbot-nginx ruby-full rsync jq
      autoconf bison patch pkg-config libssl-dev libyaml-dev zlib1g-dev
      libreadline-dev libffi-dev libgmp-dev libpq-dev
    ].freeze

    def initialize(config:, runner:, repo_root:, input: $stdin, output: $stderr, cli_root: CLI_ROOT, cli_link: CLI_LINK,
                   health: HealthCheck.new(logger: $stderr))
      @config = config
      @runner = runner
      @repo_root = repo_root
      @input = input
      @output = output
      @cli_root = cli_root
      @cli_link = cli_link
      @health = health
      @config_changed = false
    end

    def install(interactive: false, remove_nginx_default_site: nil)
      @remove_nginx_default_site = remove_nginx_default_site
      prepare_configuration(interactive: interactive)
      @runner.run('apt-get', 'update')
      @runner.run('apt-get', 'install', '-y', *PACKAGES)
      NodeRuntime.new(config: @config, runner: @runner).ensure!
      DeployUser.new(config: @config, runner: @runner).ensure!
      save_config_if_changed
      ServerIdentity.new(config: @config, runner: @runner, logger: @output).ensure!
      RubyRuntime.new(config: @config, runner: @runner).ensure!
      cli_result = install_cli
      return cli_result if cli_result[:reexec]

      install_directories
      install_env_files
      install_templates
      verify_install
      print_completion_summary
      { reexec: false }
    end

    private

    def install_cli
      return { reexec: false, release: @repo_root } if self_update_already_applied?

      stamp = "#{$PROCESS_ID}-#{SecureRandom.hex(3)}"
      release = File.join(@cli_root, 'releases',
                          "#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{stamp}")
      tmp = "#{release}.tmp"
      current_path = File.join(@cli_root, 'current')
      current_tmp = File.join(@cli_root, ".current.tmp.#{stamp}")
      link_tmp = "#{@cli_link}.tmp.#{stamp}"
      previous_current_target = readlink(current_path)
      previous_cli_link_target = readlink(@cli_link)
      release_created = false
      current_switched = false
      cli_link_switched = false

      if @runner.dry_run
        @runner.run('install', '-d', '-o', 'root', '-g', 'root', '-m', '0755', File.dirname(@cli_root), @cli_root,
                    File.join(@cli_root, 'releases'))
        @runner.run('ln', '-sfn', File.join(@cli_root, 'current', 'bin', 'mitsubachi-infra'), @cli_link)
        return { reexec: false }
      end

      FileUtils.rm_rf(tmp)
      FileUtils.mkdir_p(tmp)
      copy_cli_release(tmp)
      validate_cli_release!(tmp)
      FileUtils.chmod(0o755, File.join(tmp, 'bin', 'mitsubachi-infra'))
      FileUtils.mv(tmp, release)
      release_created = true
      @runner.run('chown', '-R', 'root:root', release) if Process.euid.zero?
      assert_replaceable_cli_link!(current_path, label: 'CLI current')
      assert_replaceable_cli_link!(@cli_link, label: 'CLI executable')
      atomic_replace_symlink(current_tmp, current_path, release, label: 'CLI current')
      current_switched = true
      atomic_replace_symlink(link_tmp, @cli_link, File.join(@cli_root, 'current', 'bin', 'mitsubachi-infra'),
                             label: 'CLI executable')
      cli_link_switched = true
      { reexec: should_reexec_after_cli_install?, executable: @cli_link, release: release }
    rescue StandardError
      FileUtils.rm_rf(tmp) if tmp
      unless cli_link_switched
        restore_symlink(current_path, previous_current_target, current_tmp) if current_switched
        FileUtils.rm_rf(release) if release_created && !symlink_points_to?(current_path, release)
      end
      FileUtils.rm_f(current_tmp) if current_tmp
      FileUtils.rm_f(link_tmp) if link_tmp
      raise
    end

    def copy_cli_release(tmp)
      %w[bin exe lib templates].each do |name|
        source = File.join(@repo_root, name)
        FileUtils.cp_r(source, tmp) if File.exist?(source)
      end
      %w[env config].each do |name|
        source = File.join(@repo_root, name)
        FileUtils.cp_r(source, tmp) if File.directory?(source)
      end
    end

    def validate_cli_release!(release)
      missing = REQUIRED_CLI_RELEASE_FILES.reject { |path| File.file?(File.join(release, path)) }
      raise Error, "CLI release is missing required files: #{missing.join(', ')}" unless missing.empty?

      template_files = Dir.glob(File.join(release, 'templates', '**', '*')).select { |path| File.file?(path) }
      raise Error, 'CLI release is missing templates files' if template_files.empty?

      find = system('find', File.join(release, 'templates'), '-type', 'f', out: File::NULL, err: File::NULL)
      raise Error, 'CLI release templates failed find validation' unless find

      help = system(RbConfig.ruby, File.join(release, 'bin', 'mitsubachi-infra'), '--help',
                    out: File::NULL, err: File::NULL)
      raise Error, 'CLI release executable failed --help validation' unless help
    end

    def should_reexec_after_cli_install?
      ENV[SELF_UPDATE_ENV].to_s.empty?
    end

    def self_update_already_applied?
      ENV[SELF_UPDATE_ENV] == '1' && installed_release_root?(@repo_root)
    end

    def installed_release_root?(path)
      real = File.realpath(path)
      releases = File.join(File.realpath(@cli_root), 'releases')
      real.start_with?("#{releases}/")
    rescue Errno::ENOENT
      false
    end

    def atomic_replace_symlink(temporary_link, path, target, label:)
      assert_replaceable_cli_link!(path, label: label)
      FileUtils.rm_f(temporary_link)
      File.symlink(target, temporary_link)
      File.rename(temporary_link, path)
    ensure
      FileUtils.rm_f(temporary_link) if temporary_link
    end

    def assert_replaceable_cli_link!(path, label:)
      return unless File.exist?(path) || File.symlink?(path)
      return if File.symlink?(path)

      raise Error, "#{label} path exists and is not a symlink: #{path}. Move it aside manually before reinstalling."
    end

    def readlink(path)
      File.symlink?(path) ? File.readlink(path) : nil
    end

    def restore_symlink(path, target, temporary_link)
      FileUtils.rm_f(temporary_link)
      if target
        File.symlink(target, temporary_link)
        File.rename(temporary_link, path)
      else
        FileUtils.rm_f(path)
      end
    ensure
      FileUtils.rm_f(temporary_link) if temporary_link
    end

    def symlink_points_to?(path, target)
      File.symlink?(path) && File.readlink(path) == target
    end

    def install_directories
      deploy_user = @config.fetch('deploy').fetch('user')
      @runner.run('install', '-d', '-o', deploy_user, '-g', deploy_user, '-m', '0755',
                  @config.backend_root, File.join(@config.backend_root, 'releases'), @config.backend_repository_cache,
                  @config.frontend_root, File.join(@config.frontend_root, 'releases'),
                  @config.frontend_repository_cache)
      @runner.run('install', '-d', '-o', 'root', '-g', 'root', '-m', '0755', '/var/lib/mitsubachi/acme')
      @runner.run('install', '-d', '-o', 'root', '-g', @config.fetch('deploy').fetch('user'), '-m', '0750',
                  '/etc/mitsubachi')
    end

    def install_env_files
      rails_path = @config.fetch('paths').fetch('rails_env')
      frontend_path = @config.fetch('paths').fetch('frontend_env')
      smoke = @config.fetch('release').fetch('smoke_test')
      credentials_path = smoke.fetch('credentials_file')
      manifest_path = smoke.fetch('removed_manifest')
      if @runner.dry_run
        return @output.puts("[DRY-RUN] ensure #{rails_path}, #{frontend_path}, #{credentials_path}, and #{manifest_path}")
      end

      writer = AtomicWriter.new(runner: @runner)
      writer.write(rails_path, EnvTemplates.rails_env(@config), owner: 'root',
                   group: @config.fetch('deploy').fetch('user'), mode: '0640') unless File.exist?(rails_path)
      writer.write(frontend_path, EnvTemplates.frontend_env(@config), owner: 'root',
                   group: @config.fetch('deploy').fetch('user'), mode: '0640') unless File.exist?(frontend_path)
      writer.write(credentials_path, smoke_credentials_template, owner: 'root', group: 'root',
                   mode: '0600', backup: false) unless File.exist?(credentials_path)
      writer.write(manifest_path, removed_routes_template, owner: 'root', group: 'root',
                   mode: '0644', backup: false) unless File.exist?(manifest_path)
    end

    def smoke_credentials_template
      <<~ENV
        # 統合releaseではbackendが短寿命認証を自動生成するため、このファイルは未設定で構いません。
        # 単独 smoke-test production で使う場合だけ以下を設定してください。
        # MEMBER_TOKEN=
        # ORGANIZATION_ADMIN_TOKEN=
        # SYSTEM_ADMIN_TOKEN=
        # PRIMARY_ORGANIZATION_ID=
        # SECONDARY_ORGANIZATION_ID=
      ENV
    end

    def removed_routes_template
      <<~YAML
        removed_endpoints: []
        removed_pages: []
      YAML
    end

    def install_templates
      systemd = Systemd.new(runner: @runner)
      nginx = Nginx.new(config: @config, runner: @runner, repo_root: @repo_root)
      nginx.install(mode: @config.public? ? 'public_http_challenge' : 'lan',
                    remove_default_site: remove_nginx_default_site?)
      install_systemd_unit('mitsubachi-api.service', 'mitsubachi-api.service.erb')
      install_systemd_unit('mitsubachi-worker.service', 'mitsubachi-jobs.service.erb')
      install_systemd_unit('mitsubachi-ai-internal.service', 'mitsubachi-ai-internal.service.erb')
      install_systemd_unit('mitsubachi-audio-worker.service', 'mitsubachi-audio-worker.service.erb')
      install_systemd_unit('mitsubachi-audio-export.service', 'mitsubachi-audio-export.service.erb')
      systemd.daemon_reload
      systemd.enable('mitsubachi-api.service')
      systemd.restart('mitsubachi-api.service')
      systemd.enable_now('mitsubachi-worker.service')
      enable_https_if_possible(nginx) if @config.public?
    end

    def install_systemd_unit(unit_name, template)
      unit = ERB.new(File.read(File.join(@repo_root, 'templates', 'systemd', template)),
                     trim_mode: '-').result(binding)
      tmp = "/tmp/#{unit_name}.#{$PROCESS_ID}"
      File.write(tmp, unit)
      @runner.run('install', '-o', 'root', '-g', 'root', '-m', '0644', tmp,
                  "/etc/systemd/system/#{unit_name}")
    ensure
      FileUtils.rm_f(tmp) if tmp
    end

    def enable_https_if_possible(nginx)
      Certbot.new(config: @config, runner: @runner, nginx: nginx,
                  health: HealthCheck.new(logger: $stderr)).enable(staging: false)
    rescue Error => e
      warn "warning: HTTPS enable failed; keeping HTTP configuration: #{e.message}"
    end

    def remove_nginx_default_site?
      return @remove_nginx_default_site unless @remove_nginx_default_site.nil?

      @config.fetch('nginx').fetch('remove_default_site')
    end

    def verify_install
      @runner.run('nginx', '-t')
      check_service_active('mitsubachi-api.service')
      check_service_active('mitsubachi-worker.service')
      health_url = "http://127.0.0.1:#{@config.fetch('ports').fetch('rails')}#{@config.fetch('backend').fetch('health_path')}/ready"
      begin
        @health.check!(health_url, attempts: 30, delay: 1, dry_run: @runner.dry_run, host: @config.health_host,
                                  open_timeout: 2, read_timeout: 5)
      rescue Error
        service_diagnostics('mitsubachi-api.service')
        raise
      end
      @runner.run('ss', '-ltn')
      @runner.deploy('ruby', '-e', "abort RUBY_VERSION unless RUBY_VERSION == #{@config.fetch('runtime').fetch('ruby_version').inspect}",
                     config: @config)
    end

    def prepare_configuration(interactive:)
      interactive ? prompt_missing_settings : reject_missing_settings!
      @config.validate!
      print_summary
      confirm! if interactive
    rescue ValidationError => e
      raise ValidationError, "#{e.message}\n#{configuration_hint}"
    end

    def reject_missing_settings!
      missing = @config.missing_required_settings
      return if missing.empty?

      raise ValidationError, "missing required configuration: #{missing.join(', ')}"
    end

    def prompt_missing_settings
      ask_choice('deployment_mode', 'Deployment mode', %w[lan public]) unless %w[lan public].include?(@config.fetch('deployment_mode').to_s)
      if @config.lan?
        ask_value('server_ip', 'LAN server private IPv4') if @config.fetch('server_ip').to_s.empty?
      else
        ask_value('https.frontend_host', 'Frontend domain') if @config.fetch('https').fetch('frontend_host').to_s.empty?
        ask_value('https.api_host', 'API domain') if @config.fetch('https').fetch('api_host').to_s.empty?
        ask_value('https.email', 'Certbot email') if @config.fetch('https').fetch('email').to_s.empty?
      end
      ask_value('ports.rails', 'Rails internal port') if @config.fetch('ports').fetch('rails').to_s.empty?
      ask_value('runtime.ruby_version', 'Ruby version') if @config.fetch('runtime').fetch('ruby_version').to_s.empty?
      ask_value('runtime.node_major', 'Node.js major version') if @config.fetch('runtime').fetch('node_major').to_s.empty?
      ask_value('backend.repository', 'Backend repository') if @config.fetch('backend').fetch('repository').to_s.empty?
      ask_value('frontend.repository', 'Frontend repository') if @config.fetch('frontend').fetch('repository').to_s.empty?
      ask_value('backend.ref', 'Backend deploy ref') if @config.fetch('backend').fetch('ref').to_s.empty?
      ask_value('frontend.ref', 'Frontend deploy ref') if @config.fetch('frontend').fetch('ref').to_s.empty?
    end

    def ask_choice(path, label, choices)
      loop do
        value = ask_value(path, "#{label} (#{choices.join('/')})", validate: false)
        return if choices.include?(value)

        @output.puts("invalid #{path}: choose #{choices.join(' or ')}")
      end
    end

    def ask_value(path, label, validate: true)
      current = nested_value(path)
      loop do
        @output.print("#{label}#{current.to_s.empty? ? '' : " [#{current}]"}: ")
        line = @input.gets
        raise ValidationError, "interactive input ended before #{path} was provided" if line.nil?

        value = line.strip
        value = current if value.empty? && !current.to_s.empty?
        if value.to_s.empty?
          @output.puts("#{path} is required")
          next
        end
        @config.set(path, coerce_value(path, value))
        @config_changed = true
        @config.validate! if validate
        return value
      rescue ValidationError => e
        @output.puts(e.message)
      end
    end

    def nested_value(path)
      path.split('.').reduce(@config.data) { |acc, key| acc.fetch(key) }
    end

    def coerce_value(path, value)
      path.start_with?('ports.', 'runtime.node_major') ? Integer(value) : value
    rescue ArgumentError
      value
    end

    def print_summary
      @output.puts('Install summary:')
      @output.puts("  mode: #{@config.fetch('deployment_mode')}")
      @output.puts("  server_ip: #{@config.fetch('server_ip') || '(not used)'}")
      @output.puts("  frontend domain: #{@config.frontend_host}")
      @output.puts("  api domain: #{@config.api_host}")
      @output.puts("  rails port: #{@config.fetch('ports').fetch('rails')}")
      @output.puts("  ruby: #{@config.fetch('runtime').fetch('ruby_version')}")
      @output.puts("  node major: #{@config.fetch('runtime').fetch('node_major')}")
      @output.puts("  backend: #{@config.fetch('backend').fetch('repository')} #{@config.fetch('backend').fetch('ref')}")
      @output.puts("  frontend: #{@config.fetch('frontend').fetch('repository')} #{@config.fetch('frontend').fetch('ref')}")
      @output.puts("  config: #{@config.path}")
    end

    def confirm!
      @output.print('Continue install? [y/N]: ')
      answer = @input.gets
      raise ValidationError, 'interactive input ended before confirmation' if answer.nil?
      return if answer.strip.downcase == 'y'

      raise ValidationError, 'install cancelled'
    end

    def save_config_if_changed
      return unless @config_changed
      return @output.puts("[DRY-RUN] write #{@config.path}") if @runner.dry_run

      writer = AtomicWriter.new(runner: @runner)
      writer.write(@config.path, @config.data.to_yaml, owner: 'root', group: @config.fetch('deploy').fetch('user'),
                   mode: '0640')
    end

    def check_service_active(unit)
      @runner.run('systemctl', 'is-active', '--quiet', unit)
    rescue Error
      service_diagnostics(unit)
      raise
    end

    def service_diagnostics(unit)
      @runner.run('systemctl', 'status', unit, '--no-pager', allow_failure: true)
      @runner.run('journalctl', '-u', unit, '-n', '100', '--no-pager', allow_failure: true)
      @runner.run('ss', '-ltnp', allow_failure: true)
    end

    def configuration_hint
      <<~HINT.chomp
        Configure /etc/mitsubachi/config.yml. Example:
          deployment_mode: lan
          server_ip: 192.168.10.151
      HINT
    end

    def print_completion_summary
      @output.puts('Install completed. PostgreSQL role/database initialization is not part of this Ruby install phase.')
      @output.puts('Next: create/update /etc/mitsubachi/rails.env secrets, deploy backend/frontend, then check services.')
    end
  end
end
