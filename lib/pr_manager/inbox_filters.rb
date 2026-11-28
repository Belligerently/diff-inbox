# frozen_string_literal: true

module PRManager
  module InboxFilters
    LABELS = {
      "all" => "All open PRs", "my_review" => "Needs my review",
      "failing_ci" => "Failing CI", "ready" => "Ready to merge"
    }.freeze
    FAILING_CI = %w[ERROR FAILURE].freeze

    Result = Data.define(:matches, :missing, :issues)
    Cached = Data.define(:match, :checked_at)

    def self.key(pr)
      pr.values_at("repo", "number", "head_sha", "base_sha")
    end

    def self.failing_ci?(state)
      FAILING_CI.include?(state)
    end
  end
end
