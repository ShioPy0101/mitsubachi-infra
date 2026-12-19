# frozen_string_literal: true

require 'fileutils'
require 'net/http'
require 'open3'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__)
$LOAD_PATH.unshift(File.join(ROOT, 'lib'))

require 'mitsubachi_infra/configuration'
require 'mitsubachi_infra/nginx'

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
  log = File.join(directory, 'nginx-runtime.log')
  pid = Process.spawn(nginx_binary, '-e', 'stderr', '-c', File.join(directory, 'nginx.conf'), '-p', directory,
                      '-g', 'daemon off;', out: log, err: log)
  begin
    { '/' => 'mitsubachi-index', '/sign-up?invite=code' => 'mitsubachi-index',
      '/assets/app.js' => 'mitsubachi-asset' }.each do |path, body|
      response = local_get(path, config.frontend_host)
      next if response.code == '200' && response.body == body

      abort "失敗: 127.0.0.1#{path}（Host: #{config.frontend_host}）が #{response.code} を返しました"
    end
  ensure
    Process.kill('TERM', pid)
    Process.wait(pid)
  end
end

def local_get(path, host)
  20.times do
    request = Net::HTTP::Get.new(path)
    request['Host'] = host
    return Net::HTTP.start('127.0.0.1', 18080) { |http| http.request(request) }
  rescue Errno::ECONNREFUSED
    sleep 0.1
  end
  abort '失敗: Nginx が 18080 で応答しません'
end

Dir.mktmpdir('mitsubachi-nginx-ci-') do |root|
  certificate = File.join(root, 'certificate.pem')
  certificate_key = File.join(root, 'certificate-key.pem')
  run!('openssl', 'req', '-x509', '-nodes', '-newkey', 'rsa:2048', '-days', '1',
       '-subj', '/CN=localhost', '-keyout', certificate_key, '-out', certificate)

  cases = {
    'lan' => ['config.lan.yml', 'lan'],
    'public_http_challenge' => ['config.public.yml', 'public_http_challenge'],
    'public_https' => ['config.public.yml', 'public_https'],
    'demo_http_challenge' => ['config.public.yml', 'public_http_challenge'],
    'demo_https' => ['config.public.yml', 'public_https']
  }

  cases.each do |name, (fixture, mode)|
    directory = File.join(root, name)
    FileUtils.mkdir_p(directory)
    config = MitsubachiInfra::Configuration.new(File.join(ROOT, 'test', 'fixtures', fixture))
    config.data.fetch('demo')['enabled'] = true if name.start_with?('demo_')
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
    puts "OK: #{name}"
  end
end
