# frozen_string_literal: true

module MitsubachiInfra
  module Deployment
    # phase は、その工程が利用者を止めずに実行されたか（preparation）、停止中に実行されたか（maintenance）を表す。
    StepResult = Struct.new(:name, :succeeded, :started_at, :completed_at, :output_files, :details, :phase,
                            keyword_init: true) do
      def to_h
        {
          name: name,
          phase: phase,
          succeeded: succeeded,
          started_at: started_at&.iso8601,
          completed_at: completed_at&.iso8601,
          elapsed_seconds: elapsed_seconds,
          output_files: Array(output_files),
          details: details || {}
        }
      end

      def elapsed_seconds
        (completed_at - started_at).round(3) if started_at && completed_at
      end
    end
  end
end
