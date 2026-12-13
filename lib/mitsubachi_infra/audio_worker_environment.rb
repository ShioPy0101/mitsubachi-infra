# frozen_string_literal: true

require 'uri'
require_relative 'atomic_writer'
require_relative 'errors'

module MitsubachiInfra
  class AudioWorkerEnvironment
    PATH = '/etc/mitsubachi/audio-worker.env'
    KEYS = %w[
      MITSUBACHI_AI_DATABASE_URL
      MITSUBACHI_AI_GATEWAY_URL
      MITSUBACHI_AI_CLIENT_CERT
      MITSUBACHI_AI_CLIENT_KEY
    ].freeze
    VALUE = %r{\A[A-Za-z0-9._~:/?@!$&()*+,;=%\[\]-]+\z}

    def initialize(runner:, logger:, path: PATH)
      @runner = runner
      @logger = logger
      @path = path
    end

    def configure(source)
      values = read(source)
      validate!(values)
      @logger.puts "AI worker environment validated: #{@path} (root:root 0600)"
      return if @runner.dry_run

      content = KEYS.map { |key| "#{key}=#{values.fetch(key)}\n" }.join
      AtomicWriter.new(runner: @runner).write(@path, content, mode: '0600', backup: false)
    end

    private

    def read(source)
      File.open(source, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        unless stat.file? && stat.uid == Process.euid && (stat.mode & 0o077).zero? && stat.size <= 16_384
          raise ValidationError, 'AI environment input must be a private regular file owned by the current user (max 16 KiB)'
        end

        values = {}
        file.each_line.with_index(1) do |line, number|
          line = line.strip
          next if line.empty? || line.start_with?('#')

          key, value = line.split('=', 2)
          unless KEYS.include?(key) && !values.key?(key) && VALUE.match?(value.to_s)
            raise ValidationError, "invalid or duplicate AI environment assignment on line #{number}"
          end

          values[key] = value
        end
        values
      end
    rescue SystemCallError, IOError, ArgumentError
      raise ValidationError, 'could not read AI environment input as a private ENV file'
    end

    def validate!(values)
      missing = KEYS - values.keys
      raise ValidationError, "missing AI environment keys: #{missing.join(', ')}" unless missing.empty?

      database = parse_uri!(values, 'MITSUBACHI_AI_DATABASE_URL')
      unless %w[postgres postgresql].include?(database.scheme) && database.path.to_s.length > 1 && !database.fragment
        raise ValidationError, 'MITSUBACHI_AI_DATABASE_URL must be a PostgreSQL URL with a database name'
      end

      gateway = parse_uri!(values, 'MITSUBACHI_AI_GATEWAY_URL')
      unless gateway.scheme == 'https' && !gateway.host.to_s.empty? && !gateway.userinfo &&
             ['', '/'].include?(gateway.path) && !gateway.query && !gateway.fragment
        raise ValidationError, 'MITSUBACHI_AI_GATEWAY_URL must be an HTTPS origin'
      end

      KEYS.last(2).each do |key|
        unless values.fetch(key).start_with?('/') && !values.fetch(key).start_with?('/home/', '/root/')
          raise ValidationError, "#{key} must be an absolute path outside home directories"
        end
      end
    end

    def parse_uri!(values, key)
      URI.parse(values.fetch(key))
    rescue URI::InvalidURIError
      raise ValidationError, "#{key} must be a valid URL"
    end
  end
end
