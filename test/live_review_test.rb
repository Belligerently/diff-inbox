# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/review_threads"

class LiveReviewTest < Minitest::Test
  PR = {"repo" => "org/repo", "number" => 42, "head_sha" => "head", "base_sha" => "base"}.freeze

  def test_review_comment_pagination_keeps_replies_and_outdated_comments
    calls = []
    transport = lambda do |uri|
      calls << uri.request_uri
      case uri.path
      when "/repos/org/repo/pulls/42" then response(Net::HTTPOK, revision)
      when "/repos/org/repo/pulls/42/comments"
        response(Net::HTTPOK, [
          raw_comment(1, "Reviewer", line: 5, side: "LEFT", position: 7),
          raw_comment(2, "Author", in_reply_to_id: 1)
        ], '<https://api.github.com/repositories/88/pulls/42/comments?page=2>; rel="next"')
      when "/repositories/88/pulls/42/comments"
        response(Net::HTTPOK, [
          raw_comment(3, "Reviewer", original_line: 5, position: nil),
          raw_comment(4, "Reviewer", subject_type: "file", side: "RIGHT", line: 1)
        ])
      else flunk("Unexpected request #{uri}")
      end
    end
    threads = PRManager::ReviewThreads.group(PRManager::GitHub.new(transport: transport).review_comments(PR))
    assert_equal 4, calls.length
    assert_equal ["worker.rb", "LEFT", 5], threads[0].anchor.deconstruct
    assert_match(/Author/, threads[0].text)
    assert_nil threads[1].anchor
    assert_match(/Outdated line 5/, threads[1].location)
    assert_nil threads[2].anchor
    assert_match(/File comment/, threads[2].location)
  end

  def test_submission_sends_one_commit_pinned_request_with_both_sides
    calls = []
    client = client_for do |uri, payload|
      calls << [uri.host, uri.path, payload]
      response(Net::HTTPOK, {"id" => 97, "state" => "CHANGES_REQUESTED"})
    end
    drafts = [draft("LEFT", 7), draft("RIGHT", 8)]
    review = client.submit_review(PR, event: "request_changes", summary: "Review summary", drafts: drafts)
    assert_equal 97, review.fetch("id")
    assert_equal 1, calls.size
    host, path, payload = calls.first
    assert_equal "api.github.com", host
    assert_equal "/repos/org/repo/pulls/42/reviews", path
    assert_equal ["head", "REQUEST_CHANGES", "Review summary"], payload.values_at("commit_id", "event", "body")
    assert_equal [
      {"path" => "worker.rb", "side" => "LEFT", "line" => 7, "body" => "Please revise."},
      {"path" => "worker.rb", "side" => "RIGHT", "line" => 8, "body" => "Please revise."}
    ], payload.fetch("comments")
  end

  def test_stale_revision_or_empty_required_summary_never_posts
    client = client_for(revision_data: revision.merge("base" => {"sha" => "other"})) { flunk("Unexpected POST") }
    assert_match(/head or base changed/, assert_raises(PRManager::GitHub::Error) do
      client.submit_review(PR, event: "approve", summary: "", drafts: [draft("RIGHT", 1)])
    end.message)
    assert_match(/review summary/, assert_raises(PRManager::GitHub::Error) do
      client.submit_review(PR, event: "comment", summary: "", drafts: [draft("RIGHT", 1)])
    end.message)
  end

  def test_uncertain_response_is_distinguished_from_validation_rejection
    failure = client_for do
      response(Net::HTTPUnprocessableEntity, {"message" => "Validation Failed", "errors" => [{"message" => "Line moved"}]})
    end
    error = assert_raises(PRManager::GitHub::Error) do
      failure.submit_review(PR, event: "approve", summary: "", drafts: [draft("RIGHT", 1)])
    end
    assert_instance_of PRManager::GitHub::Error, error
    assert_match(/Line moved/, error.message)

    timeout = client_for { raise Net::ReadTimeout }
    assert_raises(PRManager::GitHub::SubmissionUncertain) do
      timeout.submit_review(PR, event: "approve", summary: "", drafts: [draft("RIGHT", 1)])
    end
  end

  def test_confirmed_submission_removes_only_the_drafts_sent
    Dir.mktmpdir do |folder|
      store = PRManager::ReviewStore.new(File.join(folder, "reviews.sqlite3"))
      first = draft("RIGHT", 1)
      second = draft("RIGHT", 2)
      store.save(PR, first.anchor, first.body)
      store.save(PR, second.anchor, second.body)
      expected = store.drafts(PR)
      token = store.begin_live(PR, expected: expected)
      assert_raises(ArgumentError) { store.begin_live(PR, expected: expected) }
      assert_nil store.recoverable_live_attempt(PR)
      store.mark_live_uncertain(PR, token)
      assert_equal token, store.recoverable_live_attempt(PR)
      store.save(PR, second.anchor, "Edited while posting")
      store.confirm_live(PR, token, sent: expected)
      assert_nil store.live_attempt(PR)
      assert_equal ["Edited while posting"], store.drafts(PR).map(&:body)
    ensure
      store&.close
    end
  end

  private

  def client_for(revision_data: revision, &write)
    PRManager::GitHub.new(token: "fixture", transport: ->(_uri) { response(Net::HTTPOK, revision_data) },
                         write_transport: write)
  end

  def revision
    {"state" => "open", "head" => {"sha" => "head"}, "base" => {"sha" => "base"}}
  end

  def raw_comment(id, author, **attributes)
    {"id" => id, "path" => "worker.rb", "user" => {"login" => author}, "body" => "Example"}.merge(
      attributes.transform_keys(&:to_s)
    )
  end

  def draft(side, line)
    anchor = PRManager::ReviewStore::Anchor.new("worker.rb", side, line)
    PRManager::ReviewStore::Comment.new(anchor, "Please revise.")
  end

  def response(type, payload, link = nil)
    result = type.new("1.1", type == Net::HTTPOK ? "200" : "422", "fixture")
    result.body = JSON.generate(payload)
    result.instance_variable_set(:@read, true)
    result["Link"] = link if link
    result
  end
end
