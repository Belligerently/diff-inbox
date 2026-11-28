# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/demo"
require_relative "../lib/pr_manager/demo_merges"
require_relative "../lib/pr_manager/review_store"
require_relative "../lib/pr_manager/store"

class MergeTest < Minitest::Test
  PR = {"repo" => "org/repo", "number" => 42, "head_sha" => "head", "base_sha" => "base"}.freeze

  def test_discovery_pages_and_filters_for_ownership_or_read_write
    transport = lambda do |uri|
      if uri.path == "/user"
        response({"id" => 8})
      elsif uri.path == "/user/repos" && uri.query == "page=2"
        response([repository("Org/Writable", pull: true, push: true), repository("Org/PushOnly", push: true),
                  repository("me/owned", owner: 8)])
      elsif uri.path == "/user/repos"
        response([repository("Me/Owned", owner: 8), repository("Org/ReadOnly", pull: true)],
                 link: '<https://api.github.com/user/repos?page=2>; rel="next"')
      else
        flunk("Unexpected request #{uri}")
      end
    end
    client = PRManager::GitHub.new(token: "fixture", transport: transport)
    assert_equal [
      {"name" => "Me/Owned", "owned" => true, "archived" => false},
      {"name" => "Org/Writable", "owned" => false, "archived" => false}
    ], client.accessible_repositories
  end

  def test_merge_is_one_put_with_the_selected_method_and_expected_head
    writes = []
    client = github do |uri, payload|
      writes << [uri.path, payload]
      response({"merged" => true, "sha" => "merged", "message" => "Merged"})
    end
    readiness = client.merge_readiness(PR)
    assert readiness.ready?
    assert_equal "Passing", readiness.ci
    assert_equal "Approved", readiness.approvals
    assert_equal %w[merge squash], readiness.methods
    assert_equal "merged", client.merge_pull(PR, method: "squash").fetch("sha")
    assert_equal [["/repos/org/repo/pulls/42/merge", {"sha" => "head", "merge_method" => "squash"}]], writes
  end

  def test_stale_head_blocked_queue_and_disabled_method_do_not_write
    fixtures = [
      [pull("headRefOid" => "new"), "squash", /head or base changed/],
      [pull("mergeStateStatus" => "BLOCKED", "reviewDecision" => "REVIEW_REQUIRED"), "squash", /Blocked/],
      [pull("isMergeQueueEnabled" => true), "squash", /merge queue/],
      [pull, "rebase", /no longer allows/]
    ]
    fixtures.each do |state, method, reason|
      client = github(state: state) { flunk("Unexpected merge write") }
      error = assert_raises(PRManager::GitHub::Error) { client.merge_pull(PR, method: method) }
      assert_match reason, error.message
    end
  end

  def test_uncertain_merge_checks_status_without_a_second_write
    reads = 0
    writes = 0
    graphql = lambda do |_uri, _payload|
      reads += 1
      readiness_response(reads == 1 ? pull : pull("state" => "MERGED"))
    end
    client = PRManager::GitHub.new(token: "fixture", write_transport: graphql, merge_transport: lambda do |*|
      writes += 1
      raise Net::ReadTimeout
    end)
    assert_equal true, client.merge_pull(PR, method: "merge").fetch("merged")
    assert_equal 2, reads
    assert_equal 1, writes
  end

  def test_demo_merge_is_persistent_and_open_cache_can_be_updated
    demo = PRManager::Demo.new
    repo = PRManager::Demo::REPOSITORIES.first
    ready = demo.pulls(repo).first
    blocked = demo.pulls(PRManager::Demo::REPOSITORIES.last).first
    Dir.mktmpdir do |directory|
      path = File.join(directory, "reviews.sqlite3")
      reviews = PRManager::ReviewStore.new(path)
      store = PRManager::Store.new(File.join(directory, "inbox.sqlite3"))
      store.save_inbox(repo, demo.pulls(repo))
      local = PRManager::DemoMerges.new(reviews)
      assert local.merge_readiness(ready).ready?
      assert_raises(ArgumentError) { local.merge_pull(blocked, method: "merge") }
      local.merge_pull(ready, method: "rebase")
      store.remove_open_pull(ready)
      assert_equal([44], store.inbox(repo).first.map { |pr| pr.fetch("number") })
      reviews.close
      reviews = PRManager::ReviewStore.new(path)
      assert PRManager::DemoMerges.new(reviews).merge_readiness(ready).merged?
    ensure
      reviews&.close
      store&.close
    end
  end

  private

  def repository(name, owner: 99, pull: false, push: false)
    {"full_name" => name, "owner" => {"id" => owner}, "permissions" => {"pull" => pull, "push" => push}}
  end

  def github(state: pull, &merge)
    graph = ->(_uri, _payload) { readiness_response(state) }
    PRManager::GitHub.new(token: "fixture", write_transport: graph, merge_transport: merge)
  end

  def pull(overrides = {})
    {
      "state" => "OPEN", "isDraft" => false, "headRefOid" => "head", "baseRefOid" => "base",
      "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN", "reviewDecision" => "APPROVED",
      "isMergeQueueEnabled" => false, "statusCheckRollup" => {"state" => "SUCCESS"}
    }.merge(overrides)
  end

  def readiness_response(state)
    response({"data" => {"repository" => {
      "viewerPermission" => "WRITE", "mergeCommitAllowed" => true, "squashMergeAllowed" => true,
      "rebaseMergeAllowed" => false, "pullRequest" => state
    }}})
  end

  def response(payload, link: nil)
    item = Net::HTTPOK.new("1.1", "200", "fixture")
    item.body = JSON.generate(payload)
    item.instance_variable_set(:@read, true)
    item["Link"] = link if link
    item
  end
end
