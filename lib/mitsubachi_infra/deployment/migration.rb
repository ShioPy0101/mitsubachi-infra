# frozen_string_literal: true

require 'json'
require_relative '../errors'

module MitsubachiInfra
  module Deployment
    class Migration
      ZERO_KEYS = %w[users_without_membership duplicate_memberships organization_mismatches
                     unmigrated_count duplicate_count mismatch_count].freeze

      # 本番の Rails は標準出力へログも書くため、印のある行だけを結果として読む。
      PENDING_PREFIX = 'MITSUBACHI_PENDING_MIGRATIONS='
      PENDING_SCRIPT = <<~RUBY
        require "json"
        configs = ActiveRecord::Base.configurations.configs_for(env_name: Rails.env)
        raise "no database configurations" if configs.empty?
        pending = configs.select do |config|
          ActiveRecord::Base.establish_connection(config)
          pool = ActiveRecord::Base.connection_pool
          !pool.schema_migration.table_exists? || pool.migration_context.needs_migration?
        end
        puts "\n#{PENDING_PREFIX}\#{JSON.generate(pending.map(&:name))}"
      RUBY

      def initialize(rails_command:, runner:)
        @rails_command = rails_command
        @runner = runner
      end

      def snapshot!(release:, output:)
        task!('deployment:pre_migration_snapshot', release: release, output: output)
        parse_json!(output)
      end

      # 未適用の migration を持つ接続名を返す。判定だけを行い、DB は変更しない。
      # schema_migrations の無い DB は、db:migrate が schema を読み込む対象なので未適用に含める。
      def pending(release:)
        output = @rails_command.runner(PENDING_SCRIPT, release: release, timeout: 300).stdout
        line = output.lines.reverse.find { |text| text.start_with?(PENDING_PREFIX) }
        raise Error, 'could not determine pending migrations' unless line

        JSON.parse(line.delete_prefix(PENDING_PREFIX))
      end

      def migrate!(release:)
        @rails_command.rails('db:migrate', release: release, timeout: 1800)
        true
      end

      def verify!(release:, output:)
        task!('deployment:verify_migration', release: release, output: output)
        report = parse_json!(output)
        raise Error, 'migration verification reported valid=false' unless report['valid'] == true

        count_keys = report.keys.select { |key| key.match?(/without|unmigrated|duplicate|mismatch|invalid|orphan/i) }
        failures = (ZERO_KEYS + count_keys).uniq.select { |key| report.key?(key) && report[key].to_i != 0 }
        raise Error, "migration verification has non-zero counters: #{failures.join(', ')}" unless failures.empty?

        report
      end

      def prepare_smoke_credentials!(release:, output:, task:)
        task!(task, release: release, output: output)
        report = parse_json!(output, mode: 0o600)
        raise Error, 'smoke credential task generated no users' unless report['users'].is_a?(Hash) && report['users'].any?

        report
      end

      private

      def task!(name, release:, output:)
        @rails_command.rails(name, release: release, timeout: 1800, env: { 'OUTPUT' => output })
      end

      def parse_json!(path, mode: 0o640)
        return {} if @runner.dry_run
        raise Error, "deployment task did not create JSON: #{path}" unless File.file?(path)

        parsed = JSON.parse(File.read(path))
        File.chmod(mode, path)
        parsed
      rescue JSON::ParserError => e
        raise Error, "deployment task generated invalid JSON: #{path}: #{e.message}"
      end
    end
  end
end
