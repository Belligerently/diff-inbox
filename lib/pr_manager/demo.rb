# frozen_string_literal: true

require_relative "inbox_filters"

module PRManager
  class Demo
    REPOSITORIES = %w[example-tools/packaging example-labs/build-runner].freeze
    TITLES = [
      ["Test package upgrades on AArch64", "maya", false],
      ["Recognize repository mirrors in build logs", "sam", false],
      ["Document the Wayland smoke test", "alex", true]
    ].freeze

    def pulls(repo)
      return [] unless REPOSITORIES.include?(repo)

      TITLES.each_with_index.filter_map do |(title, author, draft), index|
        next unless REPOSITORIES[index % REPOSITORIES.length] == repo

        {
          "repo" => repo, "number" => 42 + index, "title" => title, "author" => author,
          "draft" => draft, "updated_at" => format("2026-11-%02dT12:00:00Z", 24 - index),
          "head_sha" => format("%040x", index + 1), "base_sha" => "f" * 40,
          "body" => "## What changed\n\nThis sample pull request shows how to triage work across repositories.\n\n" \
                    "- [x] Review **x86_64** results\n- [ ] Check the `aarch64` runner"
        }
      end
    end

    def self.ci_state(pr)
      return "SUCCESS" if pr.fetch("number") == 42

      pr.fetch("draft") ? "PENDING" : "FAILURE"
    end

    def inbox_filter(mode, prs, reviewed: [])
      prs.to_h do |pr|
        number = pr.fetch("number")
        key = InboxFilters.key(pr)
        matches = case mode
                  when "my_review" then number == 43 && !reviewed.include?(key)
                  when "failing_ci" then InboxFilters.failing_ci?(self.class.ci_state(pr))
                  when "ready" then number == 42 && !pr.fetch("draft")
                  end
        [key, matches]
      end
    end

    def files(_pr)
      {
        "complete" => true,
        "files" => [
          {"filename" => "README.md", "status" => "modified", "additions" => 2, "deletions" => 1,
           "patch" => "@@ -1,2 +1,3 @@\n # Tests\n-Run the suite locally.\n+Run the suite before merging.\n+Check both x86_64 and AArch64."},
          {"filename" => "lib/build_runner.rb", "status" => "modified", "additions" => 4, "deletions" => 1,
           "patch" => "@@ -1,5 +1,8 @@\n class BuildRunner\n   def workers(arch)\n-    2\n+    return 8 if arch == \"aarch64\"\n+\n+    @default_workers  \n+    puts \"Using default workers\"\n   end\n end"},
          {"filename" => "ci/build.sh", "status" => "added", "additions" => 3, "deletions" => 0,
           "patch" => "@@ -0,0 +1,3 @@\n+#!/bin/sh\n+set -eu\n+printf '%s\\n' \"Building for $ARCH\""},
          {"filename" => "lib/worker_config.rb", "status" => "added", "additions" => 2, "deletions" => 0,
           "patch" => "@@ -0,0 +1,2 @@\n+def worker_config\n+  { workers: 4 "},
          {"filename" => "test/fixtures/icon.png", "status" => "modified", "additions" => 0, "deletions" => 0}
        ]
      }
    end

    def checks(pr)
      ci = self.class.ci_state(pr)
      arm_state = ci == "PENDING" ? "queued" : ci.downcase
      lint_state = ci == "SUCCESS" ? "neutral" : arm_state
      [
        {"name" => "Tests / x86_64", "state" => "success"},
        {"name" => "Ruby lint", "state" => lint_state, "id" => 101, "annotations_count" => 1},
        {"name" => "Tests / AArch64", "state" => arm_state}
      ]
    end

    def annotations(_pr, _check_id)
      [
        {"path" => "lib/build_runner.rb", "start_line" => 5, "end_line" => 5,
         "level" => "failure", "title" => "Lint/Void",
         "message" => "This expression is unused. Ruby returns the final expression in the method."}
      ]
    end
  end
end
