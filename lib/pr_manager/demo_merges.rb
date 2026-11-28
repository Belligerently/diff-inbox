# frozen_string_literal: true

require_relative "demo"
require_relative "merge_readiness"

module PRManager
  class DemoMerges
    def initialize(store)
      @store = store
    end

    def merge_readiness(pr)
      ready = pr.fetch("number") == 42
      merged = @store.demo_merged_pulls.include?(pr.values_at("repo", "number"))
      pull = {
        "state" => merged ? "MERGED" : "OPEN", "isDraft" => pr.fetch("draft"),
        "headRefName" => "feature-#{pr.fetch('number')}", "baseRefName" => "main", "mergeable" => "MERGEABLE",
        "mergeStateStatus" => ready ? "CLEAN" : "BLOCKED", "reviewDecision" => ready ? "APPROVED" : "REVIEW_REQUIRED",
        "statusCheckRollup" => {"state" => Demo.ci_state(pr)}
      }
      MergeReadiness.new(pull, writable: true, methods: MergeReadiness::METHODS.keys)
    end

    def merge_pull(pr, method:)
      readiness = merge_readiness(pr)
      return {"merged" => true} if readiness.merged?

      raise ArgumentError, readiness.status unless readiness.ready?
      raise ArgumentError, "Choose an available merge method." unless readiness.methods.include?(method)

      @store.save_demo_merge(pr, method)
      {"merged" => true}
    end
  end
end
