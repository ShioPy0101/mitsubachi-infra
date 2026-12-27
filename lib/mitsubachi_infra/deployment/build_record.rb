# frozen_string_literal: true

require 'digest'
require 'json'

module MitsubachiInfra
  module Deployment
    # 準備が済んだリリースに、成果物を決めた入力を残す。次のデプロイは、入力がすべて同じときだけ成果物を使い回す。
    # 入力はコミット SHA ではなく、ソースの tree と、ビルドに渡した設定・ツールのバージョン。
    class BuildRecord
      FILE = '.mitsubachi-build.json'

      def self.write(release, inputs, artifacts: {})
        path = File.join(release, FILE)
        temp = "#{path}.tmp.#{Process.pid}"
        data = { inputs: digest_values(inputs), artifacts: artifacts }
        File.write(temp, JSON.pretty_generate(data) + "\n", mode: 'w', perm: 0o644)
        File.rename(temp, path)
      end

      def self.read(release)
        data = release && JSON.parse(File.read(File.join(release, FILE)))
        data.is_a?(Hash) && data['inputs'].is_a?(Hash) ? data : nil
      rescue SystemCallError, JSON::ParserError
        nil
      end

      # 使い回せない理由を返す。使い回せるなら nil。
      def self.rebuild_reason(release, inputs)
        return 'no current release' unless release

        record = read(release)
        return 'current release has no build record' unless record

        return 'source tree is unknown' unless inputs[:tree].to_s.match?(/\A[0-9a-f]{40,64}\z/)

        wanted = digest_values(inputs)
        changed = (wanted.keys | record['inputs'].keys).reject { |key| wanted[key] == record['inputs'][key] }
        changed.empty? ? nil : "changed: #{changed.join(', ')}"
      end

      # 値には接続先などが入りうるので、ハッシュだけを残す。
      def self.digest_values(inputs)
        inputs.to_h { |key, value| [key.to_s, Digest::SHA256.hexdigest(JSON.generate(value))] }
      end
      private_class_method :digest_values
    end
  end
end
