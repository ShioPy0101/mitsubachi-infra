# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'
require_relative '../errors'

module MitsubachiInfra
  module Deployment
    # 本番へ配置したコミットを GitHub の Deployment として記録する。
    # 記録はデプロイ完了後の付帯処理であり、失敗してもリリース自体は失敗させない。
    class GithubDeployments
      API_ROOT = 'https://api.github.com'
      REPOSITORY_PATTERNS = [
        %r{\Agit@github\.com:(?<owner>[\w.-]+)/(?<repo>[\w.-]+?)(?:\.git)?\z},
        %r{\Assh://git@github\.com/(?<owner>[\w.-]+)/(?<repo>[\w.-]+?)(?:\.git)?\z},
        %r{\Ahttps://github\.com/(?<owner>[\w.-]+)/(?<repo>[\w.-]+?)(?:\.git)?/?\z}
      ].freeze

      class HttpClient
        def initialize(token:, timeout: 10)
          @token = token
          @timeout = timeout
        end

        def post(path, body)
          uri = URI.join(API_ROOT, path)
          request = Net::HTTP::Post.new(uri)
          request['Authorization'] = "Bearer #{@token}"
          request['Accept'] = 'application/vnd.github+json'
          request['X-GitHub-Api-Version'] = '2022-11-28'
          request['User-Agent'] = 'mitsubachi-infra'
          request['Content-Type'] = 'application/json'
          request.body = JSON.generate(body)
          response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: @timeout,
                                                         read_timeout: @timeout) do |http|
            http.request(request)
          end
          parsed = begin
            JSON.parse(response.body.to_s)
          rescue JSON::ParserError
            {}
          end
          [response.code.to_i, parsed]
        end
      end

      def initialize(config:, logger: $stderr, dry_run: false, client: nil)
        @config = config
        @logger = logger
        @dry_run = dry_run
        @client = client
      end

      # components: { 'backend' => { repository:, sha:, ref: }, ... }
      # 戻り値は release.json に保存できる Hash の配列。トークンは含めない。
      def record(components:, release_id:)
        return [] if components.empty?
        return skip_all(components, 'disabled') unless settings.fetch('enabled', true)

        if @dry_run
          components.each { |name, item| @logger.puts("[DRY-RUN] GitHub deployment: #{name} #{item[:sha]}") }
          return skip_all(components, 'dry_run')
        end

        client = @client || build_client
        return skip_all(components, @skip_reason) unless client

        components.map do |name, item|
          record_one(client, name, item, release_id)
        end
      end

      private

      def record_one(client, name, item, release_id)
        result = { component: name, repository: item[:repository], sha: item[:sha] }
        slug = repository_slug(item[:repository])
        return result.merge(status: 'skipped', reason: 'not a GitHub repository') unless slug
        unless item[:sha].to_s.match?(/\A[0-9a-f]{40}\z/i)
          return result.merge(status: 'skipped', reason: 'commit SHA is unknown')
        end

        code, body = client.post("/repos/#{slug}/deployments", {
          ref: item[:sha], task: 'deploy', auto_merge: false, required_contexts: [],
          environment: environment, production_environment: environment == 'production',
          description: "mitsubachi-infra release #{release_id}"[0, 140],
          payload: { release_id: release_id, requested_ref: item[:ref] }.compact
        })
        raise Error, "create deployment returned HTTP #{code}: #{body['message']}" unless code == 201

        deployment_id = body.fetch('id')
        code, body = client.post("/repos/#{slug}/deployments/#{deployment_id}/statuses", {
          state: 'success', environment: environment, auto_inactive: true,
          description: "deployed by mitsubachi-infra (#{release_id})"[0, 140]
        })
        raise Error, "create deployment status returned HTTP #{code}: #{body['message']}" unless code == 201

        @logger.puts("[GITHUB] recorded deployment #{slug}@#{item[:sha][0, 12]} environment=#{environment}")
        result.merge(status: 'recorded', deployment_id: deployment_id)
      rescue StandardError => e
        @logger.puts("[GITHUB] WARN could not record deployment for #{name}: #{e.message}")
        result.merge(status: 'failed', error: e.message)
      end

      def build_client
        path = settings.fetch('token_file')
        unless File.file?(path)
          @logger.puts("[GITHUB] token file not found; skip deployment records: #{path}")
          @skip_reason = 'token file not found'
          return nil
        end
        if (File.stat(path).mode & 0o077).positive?
          @logger.puts("[GITHUB] WARN token file must not be readable by group or others; skip: #{path}")
          @skip_reason = 'token file permissions are too open'
          return nil
        end
        token = File.read(path).strip
        if token.empty?
          @skip_reason = 'token file is empty'
          return nil
        end
        HttpClient.new(token: token)
      rescue SystemCallError => e
        @logger.puts("[GITHUB] WARN could not read token file: #{e.message}")
        @skip_reason = 'token file is unreadable'
        nil
      end

      def skip_all(components, reason)
        components.map do |name, item|
          { component: name, repository: item[:repository], sha: item[:sha], status: 'skipped', reason: reason }
        end
      end

      def repository_slug(repository)
        REPOSITORY_PATTERNS.each do |pattern|
          match = pattern.match(repository.to_s)
          return "#{match[:owner]}/#{match[:repo]}" if match
        end
        nil
      end

      def environment
        settings.fetch('environment')
      end

      def settings
        @config.data.fetch('github_deployments', {})
      end
    end
  end
end
