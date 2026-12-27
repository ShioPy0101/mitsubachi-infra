# frozen_string_literal: true

module MitsubachiInfra
  module Deployment
    # 準備が済んだリリース。rebuild_reason が nil のものは、稼働中のリリースをそのまま使う。
    PreparedRelease = Struct.new(:path, :revision, :rebuild_reason, :schema_changed, keyword_init: true) do
      def reused?
        rebuild_reason.nil?
      end
    end
  end
end
