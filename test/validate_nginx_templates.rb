# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'socket'
require 'stringio'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__)
$LOAD_PATH.unshift(File.join(ROOT, 'lib'))

require 'mitsubachi_infra/configuration'
require 'mitsubachi_infra/command_runner'
require 'mitsubachi_infra/deployment/maintenance'
require 'mitsubachi_infra/nginx'

IPV6 = Socket.ip_address_list.any?(&:ipv6?)
# 停止中もサーバー内（127.0.0.1）からの要求は通すので、外からの要求は別のループバックアドレスで再現する。
OUTSIDE = '127.0.0.2'

nginx_binary = ENV.fetch('NGINX_BINARY', 'nginx')
mime_types = ENV['NGINX_MIME_TYPES'] || ['/etc/nginx/mime.types', '/opt/homebrew/etc/nginx/mime.types'].find { |path| File.file?(path) }
abort 'Nginxのmime.typesが見つかりません' unless mime_types

def run!(*command)
  stdout, stderr, status = Open3.capture3(*command)
  return if status.success?

  warn stdout unless stdout.empty?
  warn stderr unless stderr.empty?
  abort "失敗: #{command.join(' ')}"
end

def replace_runtime_paths(content, directory, certificate, certificate_key)
  content = content.gsub(/^\s*listen \[::\].*\n/, '') unless IPV6
  content
    .gsub(%r{/var/log/nginx/[a-zA-Z0-9_.-]+}, File.join(directory, 'nginx-test.log'))
    .gsub(%r{/etc/letsencrypt/live/[^/]+/fullchain\.pem}, certificate)
    .gsub(%r{/etc/letsencrypt/live/[^/]+/privkey\.pem}, certificate_key)
    .gsub(/listen 80(?=[ ;])/, 'listen 18080')
    .gsub(/listen \[::\]:80(?=[ ;])/, 'listen [::]:18080')
    .gsub(/listen 443(?=[ ;])/, 'listen 18443')
    .gsub(/listen \[::\]:443(?=[ ;])/, 'listen [::]:18443')
end

# デプロイのヘルスチェックと同じく、127.0.0.1 から front の Host で 80 番へ要求し、
# サーバー内の確認用経路が index.html を 200 で返すことを確かめる。
def verify_local_frontend_health(nginx_binary, config, directory, site)
  frontend_root = File.join(config.fetch('paths').fetch('frontend_root'), 'current',
                            config.fetch('frontend').fetch('output_directory'))
  served_root = File.join(directory, 'frontend')
  FileUtils.mkdir_p(File.join(served_root, 'assets'))
  File.write(File.join(served_root, 'index.html'), 'mitsubachi-index')
  File.write(File.join(served_root, 'assets', 'app.js'), 'mitsubachi-asset')
  File.write(File.join(directory, 'site.conf'), site.gsub(frontend_root, served_root))
  with_nginx(nginx_binary, directory) do
    { '/' => 'mitsubachi-index', '/sign-up?invite=code' => 'mitsubachi-index',
      '/assets/app.js' => 'mitsubachi-asset' }.each do |path, body|
      response = request(path, config.frontend_host)
      next if response.code == '200' && response.body == body

      abort "失敗: 127.0.0.1#{path}（Host: #{config.frontend_host}）が #{response.code} を返しました"
    end
  end
end

# 停止中の画面と API の応答を、フロントエンドも Rails も無い状態で確かめる。
def verify_maintenance(nginx_binary, config, directory, mode)
  maintenance = MitsubachiInfra::Deployment::Maintenance.new(
    path: config.fetch('release').fetch('maintenance_flag'),
    update_marker: config.fetch('release').fetch('update_marker'),
    runner: MitsubachiInfra::CommandRunner.new(logger: StringIO.new), logger: StringIO.new
  )
  tls = mode == 'public_https'
  api_host = config.public? ? config.api_host : config.frontend_host
  with_nginx(nginx_binary, directory) do
    { 'update' => 'アップデート中です。', 'maintenance' => 'メンテナンス中です。' }.each do |kind, heading|
      kind == 'update' ? maintenance.begin_update('ci') : maintenance.enable
      %w[/ /index.html /assets/app.js /organizations/1/drive].each do |path|
        page = request(path, config.frontend_host, from: OUTSIDE, tls: tls)
        expect("#{mode} #{kind} #{path}", page, '503', 'text/html; charset=utf-8')
        abort "失敗: #{mode} #{path} が #{kind} の画面を返しません" unless page.body.force_encoding('UTF-8').include?("<h1>#{heading}</h1>")
      end

      %w[GET POST].each do |method|
        api = request('/api/v1/me', api_host, from: OUTSIDE, tls: tls, method: method)
        expect("#{mode} #{kind} API #{method}", api, '503', 'application/json')
        code = JSON.parse(api.body).dig('error', 'code')
        abort "失敗: API の code が #{code} です" unless code == "service_#{kind}"
        expect_cors(config, api) if config.public?
      end

      if config.public?
        preflight = request('/api/v1/me', api_host, from: OUTSIDE, tls: tls, method: 'OPTIONS')
        abort "失敗: 停止中の preflight が #{preflight.code} です" unless preflight.code == '204'
        expect_cors(config, preflight)
      end

      bypass = request('/api/v1/me', api_host, tls: tls)
      abort "失敗: サーバー内からの要求が停止中の応答を受け取りました（#{bypass.code}）" unless bypass.code == '502'
      ready = request('/api/health/ready', api_host, from: OUTSIDE, tls: tls)
      abort "失敗: 停止中の readiness が #{ready.code} です" unless ready.code == '502'
      hidden = request('/.mitsubachi-maintenance/update.html', config.frontend_host, tls: tls)
      abort '失敗: 停止中の画面へ直接アクセスできます' if hidden.body.include?(heading)

      maintenance.disable
    end
    down = request('/api/v1/me', api_host, from: OUTSIDE, tls: tls)
    abort "失敗: 停止していないときの障害が #{down.code} です" unless down.code == '502' && !down.body.include?('service_')
  end
end

def expect(label, response, code, type)
  actual = [response.code, response['Content-Type'], response['Cache-Control'], response['Retry-After']]
  return if actual == [code, type, 'no-store', '10']

  abort "失敗: #{label} の応答が #{actual.inspect} です"
end

def expect_cors(config, response)
  return if response['Access-Control-Allow-Origin'] == "https://#{config.frontend_host}" &&
            response['Access-Control-Allow-Credentials'] == 'true'

  abort '失敗: 停止中の API の応答をフロントエンドから読めません'
end

def with_nginx(nginx_binary, directory)
  log = File.join(directory, 'nginx-runtime.log')
  pid = Process.spawn(nginx_binary, '-e', 'stderr', '-c', File.join(directory, 'nginx.conf'), '-p', directory,
                      '-g', 'daemon off;', out: log, err: log)
  yield
ensure
  if pid
    Process.kill('TERM', pid)
    Process.wait(pid)
  end
end

def request(path, host, from: '127.0.0.1', tls: false, method: 'GET')
  20.times do
    http = Net::HTTP.new(tls ? host : '127.0.0.1', tls ? 18443 : 18080, nil)
    http.ipaddr = '127.0.0.1'
    http.local_host = from
    http.use_ssl = tls
    http.verify_mode = OpenSSL::SSL::VERIFY_NONE if tls
    message = Net::HTTPGenericRequest.new(method, method != 'HEAD', true, path)
    message['Host'] = host
    return http.start { |connection| connection.request(message) }
  rescue Errno::ECONNREFUSED
    sleep 0.1
  end
  abort '失敗: Nginx が応答しません'
end

Dir.mktmpdir('mitsubachi-nginx-ci-') do |root|
  certificate = File.join(root, 'certificate.pem')
  certificate_key = File.join(root, 'certificate-key.pem')
  run!('openssl', 'req', '-x509', '-nodes', '-newkey', 'rsa:2048', '-days', '1',
       '-subj', '/CN=localhost', '-keyout', certificate_key, '-out', certificate)

  cases = {
    'lan' => ['config.lan.yml', 'lan'],
    'public_http_challenge' => ['config.public.yml', 'public_http_challenge'],
    'public_https' => ['config.public.yml', 'public_https']
  }

  cases.each do |name, (fixture, mode)|
    directory = File.join(root, name)
    FileUtils.mkdir_p(directory)
    config = MitsubachiInfra::Configuration.new(File.join(ROOT, 'test', 'fixtures', fixture))
    config.set('release.maintenance_flag', File.join(directory, 'maintenance.enabled'))
    config.set('release.update_marker', File.join(directory, 'run', 'update'))
    # Nginx の worker は別のユーザーで動くため、画面を置く一時ディレクトリを読めるようにする。
    [root, directory].each { |path| File.chmod(0o755, path) }
    MitsubachiInfra::MaintenancePage.new(
      repo_root: ROOT, runner: MitsubachiInfra::CommandRunner.new(logger: StringIO.new), logger: StringIO.new
    ).install(MitsubachiInfra::MaintenancePage.directory(config))
    renderer = MitsubachiInfra::Nginx.new(config: config, runner: nil, repo_root: ROOT)
    logging = replace_runtime_paths(renderer.render_logging_conf, directory, certificate, certificate_key)
    site = replace_runtime_paths(renderer.render(mode: mode), directory, certificate, certificate_key)
    File.write(File.join(directory, 'logging.conf'), logging)
    File.write(File.join(directory, 'site.conf'), site)
    File.write(File.join(directory, 'nginx.conf'), <<~NGINX)
      worker_processes 1;
      pid #{File.join(directory, 'nginx.pid')};
      error_log stderr notice;
      events { worker_connections 64; }
      http {
        include #{mime_types};
        default_type application/octet-stream;
        access_log off;
        include #{File.join(directory, 'logging.conf')};
        include #{File.join(directory, 'site.conf')};
      }
    NGINX
    run!(nginx_binary, '-t', '-e', 'stderr', '-c', File.join(directory, 'nginx.conf'), '-p', directory)
    verify_local_frontend_health(nginx_binary, config, directory, site) if name == 'public_https'
    verify_maintenance(nginx_binary, config, directory, mode)
    puts "OK: #{name}"
  end
end
