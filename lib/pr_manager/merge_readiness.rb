# frozen_string_literal: true

module PRManager
  class MergeReadiness
    METHODS = {"merge" => "Merge commit", "squash" => "Squash and merge", "rebase" => "Rebase and merge"}.freeze
    CHECKS = {
      "SUCCESS" => "Passing", "FAILURE" => "Failing", "ERROR" => "Failing",
      "EXPECTED" => "Waiting for checks", "PENDING" => "Pending"
    }.freeze
    REVIEWS = {
      "APPROVED" => "Approved", "REVIEW_REQUIRED" => "Review required", "CHANGES_REQUESTED" => "Changes requested"
    }.freeze
    STATES = {
      "CLEAN" => "Ready", "HAS_HOOKS" => "Ready, subject to repository hooks",
      "UNSTABLE" => "Mergeable, with non-passing checks",
      "BLOCKED" => "Blocked by repository requirements", "BEHIND" => "Branch is behind the base",
      "DIRTY" => "Merge conflicts", "DRAFT" => "Draft", "UNKNOWN" => "GitHub is still calculating mergeability"
    }.freeze

    attr_reader :pull, :methods

    def initialize(pull, writable:, methods:, archived: false)
      @pull = pull
      @writable = writable
      @methods = methods.freeze
      @archived = archived
    end

    def merged?
      @pull["state"] == "MERGED"
    end

    def ready?
      @pull["state"] == "OPEN" && @writable && !@archived && !@pull["isDraft"] &&
        !@pull["isMergeQueueEnabled"] && !@pull["isInMergeQueue"] && @pull["mergeable"] == "MERGEABLE" && !@methods.empty? &&
        %w[CLEAN HAS_HOOKS UNSTABLE].include?(@pull["mergeStateStatus"])
    end

    def status
      return "Already merged" if merged?
      return "Pull request is closed" if @pull["state"] == "CLOSED"
      return "Repository is archived" if @archived
      return "This account lacks repository write access" unless @writable
      return "Already in the merge queue" if @pull["isInMergeQueue"]
      return "This branch requires GitHub’s merge queue" if @pull["isMergeQueueEnabled"]
      return "Draft pull request" if @pull["isDraft"]
      return "Merge conflicts" if @pull["mergeable"] == "CONFLICTING"
      return "GitHub is still calculating mergeability" if @pull["mergeable"] == "UNKNOWN"
      return "No merge methods are enabled" if @methods.empty?

      STATES.fetch(@pull["mergeStateStatus"], "Merge status unavailable")
    end

    def ci
      state = @pull.dig("statusCheckRollup", "state")
      state ? CHECKS.fetch(state, state) : "No checks reported"
    end

    def approvals
      decision = @pull["reviewDecision"]
      decision ? REVIEWS.fetch(decision, decision) : "No review requirement reported"
    end
  end
end
