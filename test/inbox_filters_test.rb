# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/demo"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/store"

class InboxFiltersTest < Minitest::Test
  def test_review_filter_uses_repo_rows_and_only_loads_teams_when_needed
    direct = row("alpha/one", "A", users: ["OCTOCAT"], teams: [99])
    team = row("beta/two", "B", teams: [12])
    draft = row("beta/two", "C", number: 2, users: ["octocat"]).merge("draft" => true)
    legacy = row("beta/two", "old", number: 3).reject { |key, _| key == "requested_reviewers" }
    requests = []
    roster = ->(uri) do
      requests << uri.request_uri
      response([{"id" => 12}])
    end
    source = PRManager::GitHub.new(token: "fixture", viewer_login: "octocat", transport: roster,
                                  write_transport: ->(*) { flunk "review filter must not query GraphQL" })

    result = source.inbox_filter("my_review", [direct, draft, legacy])
    assert_equal({filter_key(direct) => true, filter_key(draft) => false}, result.matches)
    assert_equal 1, result.missing
    assert_empty requests

    result = source.inbox_filter("my_review", [direct, team])
    assert_equal ["/user/teams?per_page=100"], requests
    assert_equal({filter_key(direct) => true, filter_key(team) => true}, result.matches)
    assert_empty result.issues
  end

  def test_manual_token_resolves_identity_and_team_error_preserves_direct_requests
    direct = row("alpha/one", "A", users: ["octocat"])
    team = row("beta/two", "B", teams: [99])
    requests = []
    transport = ->(uri) do
      requests << uri.path
      if uri.path == "/user"
        response({"login" => "octocat"})
      else
        response({"message" => "Forbidden"}, status: Net::HTTPForbidden)
      end
    end
    source = PRManager::GitHub.new(token: "fixture", transport: transport)
    result = source.inbox_filter("my_review", [direct, team])

    assert_equal({filter_key(direct) => true}, result.matches)
    assert_equal 1, result.missing
    assert_equal 1, result.issues.size
    assert_equal ["/user", "/user/teams"], requests
  end

  def test_ci_and_merge_fetch_only_the_fields_for_the_selected_filter
    failure = row("alpha/one", "A")
    passing = row("beta/two", "B")
    restricted = row("beta/two", "C", number: 2)
    stale = row("beta/two", "D", number: 3)
    records = [failure, passing, restricted, stale]
    graph = lambda do |uri, payload|
      assert_equal "/graphql", uri.path
      query = payload.fetch("query")
      if query.include?("query InboxMergeAccess")
        next response({"data" => {}})
      end

      assert_equal %w[A B C D], payload.dig("variables", "ids")
      nodes = [node(failure, ci: "ERROR"), node(passing), node(restricted, permission: "READ"),
               node(stale).merge("baseRefOid" => "new-base")]
      if query.include?("query InboxCI")
        assert_includes query, "statusCheckRollup"
        refute_includes query, "mergeStateStatus"
        nodes.each { |entry| entry.delete("repository") }
      else
        assert_includes query, "mergeStateStatus"
        refute_includes query, "statusCheckRollup"
        refute_includes query, "reviewDecision"
      end
      graph_response(nodes)
    end
    source = PRManager::GitHub.new(token: "fixture", transport: ->(*) { flunk "unexpected REST request" }, write_transport: graph)

    ci = source.inbox_filter("failing_ci", records)
    assert_equal({filter_key(failure) => true, filter_key(passing) => false, filter_key(restricted) => false}, ci.matches)
    assert_equal 1, ci.missing

    ready = source.inbox_filter("ready", records)
    assert_equal({filter_key(failure) => true, filter_key(passing) => true, filter_key(restricted) => false}, ready.matches)
    assert_equal 1, ready.missing
  end

  def test_ready_filter_only_queries_prs_in_repositories_that_might_allow_merging
    writable = row("alpha/one", "A")
    read_only = row("beta/two", "B")
    archived = row("beta/archive", "C")
    disabled = row("beta/disabled", "D")
    unknown = row("beta/unknown", "E")
    prs = [writable, read_only, archived, disabled, unknown]
    queries = []
    graph = lambda do |_uri, payload|
      query = payload.fetch("query")
      queries << query
      if query.include?("query InboxMergeAccess")
        refute_includes query, "mergeable"
        refute_includes query, "pullRequest"
        assert_equal "alpha", payload.dig("variables", "owner0")
        assert_equal "two", payload.dig("variables", "name1")
        next response({"errors" => [{"message" => "Repository unavailable", "path" => ["repo4"]}], "data" => {
          "repo0" => {"viewerPermission" => "WRITE", "squashMergeAllowed" => true},
          "repo1" => {"viewerPermission" => "TRIAGE"},
          "repo2" => {"isArchived" => true},
          "repo3" => {"mergeCommitAllowed" => false, "squashMergeAllowed" => false, "rebaseMergeAllowed" => false},
          "repo4" => nil
        }})
      end

      assert_equal %w[A E], payload.dig("variables", "ids")
      graph_response([node(writable), node(unknown, permission: "READ")])
    end
    source = PRManager::GitHub.new(token: "fixture", write_transport: graph)
    result = source.inbox_filter("ready", prs)

    assert_equal 2, queries.size
    assert_equal [filter_key(writable)], result.matches.select { |_, matched| matched }.keys
    assert_equal 5, result.matches.size
    assert_equal 0, result.missing
    assert_empty result.issues
  end

  def test_ready_filter_skips_entire_mergeability_query_for_read_only_repositories
    records = [row("alpha/one", "A"), row("beta/two", "B")]
    graph = lambda do |_uri, payload|
      assert_includes payload.fetch("query"), "query InboxMergeAccess"
      response({"data" => {
        "repo0" => {"viewerPermission" => "READ"},
        "repo1" => {"viewerPermission" => "TRIAGE"}
      }})
    end
    result = PRManager::GitHub.new(token: "fixture", write_transport: graph).inbox_filter("ready", records)

    assert_equal records.to_h { |pr| [filter_key(pr), false] }, result.matches
    assert_equal 0, result.missing
  end

  def test_ready_filter_falls_back_when_the_repository_permission_query_fails
    pr = row("alpha/one", "A")
    graph = lambda do |_uri, payload|
      if payload.fetch("query").include?("query InboxMergeAccess")
        next response({"errors" => [{"message" => "Temporary failure"}]})
      end

      assert_equal ["A"], payload.dig("variables", "ids")
      graph_response([node(pr)])
    end
    result = PRManager::GitHub.new(token: "fixture", write_transport: graph).inbox_filter("ready", [pr])

    assert result.matches.fetch(filter_key(pr))
    assert_empty result.issues
  end

  def test_ci_partial_batch_keeps_successful_results
    records = Array.new(41) { |index| row("alpha/repo", "node-#{index}", number: index + 1) }
    sizes = []
    graph = lambda do |_uri, payload|
      ids = payload.dig("variables", "ids")
      sizes << ids.length
      next response({"errors" => [{"message" => "Batch unavailable"}]}) if ids.length == 1

      graph_response(records.first(ids.length).map { |pr| node(pr, ci: "FAILURE") })
    end
    source = PRManager::GitHub.new(token: "fixture", write_transport: graph)
    result = source.inbox_filter("failing_ci", records)

    assert_equal [40, 1], sizes
    assert_equal 1, result.missing
    assert result.matches.fetch(filter_key(records.first))
    assert_equal ["Batch unavailable"], result.issues
  end

  def test_cache_persists_per_filter_and_revision_and_keeps_unrefreshed_rows
    Dir.mktmpdir do |directory|
      path = File.join(directory, "inbox.sqlite3")
      first = filter_key(row("alpha/one", "A"))
      second = filter_key(row("beta/two", "B"))
      revision = first.dup
      revision[-1] = "new-base"
      old = "2026-11-27T12:00:00.000000Z"
      recent = "2026-11-27T12:01:00.000000Z"
      store = PRManager::Store.new(path)
      store.save_inbox_filter_status("failing_ci", {first => true, second => true}, checked_at: old)
      store.save_inbox_filter_status("ready", {first => false}, checked_at: old)
      store.save_inbox_filter_status("failing_ci", {revision => false}, checked_at: recent)
      store.save_inbox_filter_status("failing_ci", {first => true}, checked_at: old)
      store.close

      store = PRManager::Store.new(path)
      ci = store.inbox_filter_status(%w[alpha/one beta/two], "failing_ci")
      refute ci.key?(first)
      assert_equal PRManager::InboxFilters::Cached.new(false, recent), ci.fetch(revision)
      assert_equal PRManager::InboxFilters::Cached.new(true, old), ci.fetch(second)
      assert_equal [second], store.inbox_filter_status(["beta/two"], "failing_ci").keys
      refute store.inbox_filter_status(["alpha/one"], "ready").fetch(first).match
      store.close
    end
  end

  def test_demo_filters_follow_selected_rows_and_a_completed_sample_review
    demo = PRManager::Demo.new
    rows = PRManager::Demo::REPOSITORIES.flat_map { |repo| demo.pulls(repo) }
    ready = filter_key(rows.find { |pr| pr["number"] == 42 })
    review = filter_key(rows.find { |pr| pr["number"] == 43 })

    assert demo.inbox_filter("ready", rows).fetch(ready)
    assert demo.inbox_filter("failing_ci", rows).fetch(review)
    assert demo.inbox_filter("my_review", rows).fetch(review)
    refute demo.inbox_filter("my_review", rows, reviewed: [review]).fetch(review)
  end

  private

  def filter_key(pr)
    PRManager::InboxFilters.key(pr)
  end

  def row(repo, id, number: 1, users: [], teams: [])
    {
      "repo" => repo, "number" => number, "node_id" => id, "head_sha" => "head", "base_sha" => "base",
      "requested_reviewers" => users, "requested_team_ids" => teams
    }
  end

  def node(pr, ci: "SUCCESS", permission: "WRITE")
    {
      "id" => pr.fetch("node_id"), "headRefOid" => "head", "baseRefOid" => "base",
      "state" => "OPEN", "isDraft" => false, "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN",
      "statusCheckRollup" => {"state" => ci}, "repository" => {
        "viewerPermission" => permission, "squashMergeAllowed" => true
      }
    }
  end

  def graph_response(nodes)
    response({"data" => {"nodes" => nodes}})
  end

  def response(payload, status: Net::HTTPOK)
    result = status.new("1.1", status == Net::HTTPOK ? "200" : "403", "fixture")
    result.body = JSON.generate(payload)
    result.instance_variable_set(:@read, true)
    result
  end
end
