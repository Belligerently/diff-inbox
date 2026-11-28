# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/demo_threads"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/review_threads"

class ThreadActionsTest < Minitest::Test
  PR = {"repo" => "org/repo", "number" => 7, "head_sha" => "head", "base_sha" => "base"}.freeze
  ROOT_ID = 3_500_000_001

  def test_paginates_graphql_thread_metadata_and_matches_large_rest_id
    pages = []
    source = github do |uri, payload|
      assert_equal "/graphql", uri.path
      cursor = payload.fetch("variables").fetch("after")
      pages << cursor
      page = if cursor
               connection([graphql_node(resolved: true).merge("comments" => {"nodes" => [{"fullDatabaseId" => ROOT_ID.to_s}]})])
             else
               connection([], after: "page-2")
             end
      response(Net::HTTPOK, {"data" => {"repository" => {"pullRequest" => {"reviewThreads" => page}}}})
    end

    thread = PRManager::ReviewThreads.group(source.review_comments(PR)).first
    assert_equal [nil, "page-2"], pages
    assert_equal "thread-node", thread.root.fetch("thread_id")
    assert_equal "Resolved", thread.status
    assert_equal true, thread.root.fetch("can_reopen")
    assert_equal 5, thread.anchor.line
  end

  def test_graphql_failure_preserves_readable_threads
    source = github do |_uri, _payload|
      response(Net::HTTPOK, {"errors" => [{"message" => "Resource not accessible"}]})
    end

    thread = PRManager::ReviewThreads.group(source.review_comments(PR)).first
    assert_equal "Status unavailable", thread.status
    assert_equal "Resource not accessible", thread.root.fetch("thread_status_error")
    assert_match(/Original text/, thread.text)
  end

  def test_posts_a_reply_to_the_root_comment
    source = github do |uri, payload|
      assert_equal "/repos/org/repo/pulls/7/comments/#{ROOT_ID}/replies", uri.path
      assert_equal({"body" => "Agreed."}, payload)
      response(Net::HTTPCreated, root.merge("id" => ROOT_ID + 1, "body" => "Agreed.",
                                          "in_reply_to_id" => ROOT_ID, "user" => {"login" => "reviewer"}))
    end

    result = source.reply_to_thread(PR, fixture_thread, "  Agreed.  ")
    assert_equal ["reviewer", "Agreed.", ROOT_ID], result.values_at("author", "body", "in_reply_to_id")
  end

  def test_resolves_and_reopens_the_graphql_node_with_matching_permissions
    source = github do |uri, payload|
      assert_equal "/graphql", uri.path
      assert_equal({"input" => {"threadId" => "thread-node"}}, payload.fetch("variables"))
      query = payload.fetch("query")
      resolved = query.include?("ResolveReviewThreadInput")
      operation = resolved ? "resolveReviewThread" : "unresolveReviewThread"
      assert_includes query, "#{operation}(input: $input)"
      response(Net::HTTPOK, {"data" => {operation => {"thread" => graphql_node(resolved: resolved)}}})
    end

    first = fixture_thread
    result = source.set_thread_resolved(PR, first, resolved: true)
    assert_equal true, result.fetch("resolved")
    second = first.with(root: first.root.merge(result))
    assert_equal false, source.set_thread_resolved(PR, second, resolved: false).fetch("resolved")
    assert_raises(PRManager::GitHub::Error) { source.set_thread_resolved(PR, second, resolved: true) }
  end

  def test_demo_keeps_reply_and_resolution_local_across_database_reopen
    Dir.mktmpdir do |folder|
      path = File.join(folder, "demo.sqlite3")
      db = PRManager::ReviewStore.new(path)
      demo = PRManager::DemoThreads.new(db)
      original = PRManager::ReviewThreads.group(demo.comments(PR)).first
      demo.reply_to_thread(PR, original, "Let's do that.")
      demo.set_thread_resolved(PR, original, resolved: true)
      db.close
      db = PRManager::ReviewStore.new(path)
      demo = PRManager::DemoThreads.new(db)
      reread = PRManager::ReviewThreads.group(demo.comments(PR)).first
      assert_equal "Resolved", reread.status
      assert_match(/Let's do that\./, reread.text)
      another = PRManager::ReviewThreads.group(demo.comments(PR.merge("number" => 8))).first
      assert_equal "Open", another.status
      assert_equal 1, another.comments.length
      demo.set_thread_resolved(PR, reread, resolved: false)
      assert_equal "Open", PRManager::ReviewThreads.group(demo.comments(PR)).first.status
    ensure
      db&.close
    end
  end

  private

  def source_transport(uri)
    if uri.path.end_with?("/comments")
      response(Net::HTTPOK, [root])
    else
      response(Net::HTTPOK, {"head" => {"sha" => "head"}, "base" => {"sha" => "base"}})
    end
  end

  def github(&write)
    PRManager::GitHub.new(token: "fixture", transport: method(:source_transport), write_transport: write)
  end

  def root
    {"id" => ROOT_ID, "path" => "worker.rb", "line" => 5, "side" => "RIGHT",
     "position" => 9, "body" => "Original text", "user" => {"login" => "author"}}
  end

  def fixture_thread
    comment = root.merge("author" => "author", "resolved" => false, "thread_id" => "thread-node",
                         "can_reply" => true, "can_resolve" => true, "can_reopen" => false)
    PRManager::ReviewThreads.group([comment]).first
  end

  def graphql_node(resolved:)
    {"id" => "thread-node", "isResolved" => resolved, "isOutdated" => false,
     "viewerCanReply" => true, "viewerCanResolve" => !resolved, "viewerCanUnresolve" => resolved}
  end

  def connection(nodes, after: nil)
    {"nodes" => nodes, "pageInfo" => {"hasNextPage" => !after.nil?, "endCursor" => after}}
  end

  def response(type, payload)
    result = type.new("1.1", type == Net::HTTPCreated ? "201" : "200", "fixture")
    result.body = JSON.generate(payload)
    result.instance_variable_set(:@read, true)
    result
  end
end
