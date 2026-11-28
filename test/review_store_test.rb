# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/patch"
require_relative "../lib/pr_manager/review_store"

class ReviewStoreTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir
    @path = File.join(@directory, "reviews.sqlite3")
    @store = PRManager::ReviewStore.new(@path)
    @pr = {"repo" => "org/repo", "number" => 3, "head_sha" => "head1", "base_sha" => "base1"}
    @anchor = PRManager::ReviewStore::Anchor.new("lib/code.rb", "RIGHT", 14)
  end

  def teardown
    @store.close
    FileUtils.remove_entry(@directory)
  end

  def test_diff_line_anchors_distinguish_sides_and_skip_noncode
    document = PRManager::Patch.parse("lib/code.rb", "@@ -4,2 +14,2 @@\n-old\n+new\n context")
    anchors = document.lines.map { |line| PRManager::ReviewStore::Anchor.for_line("lib/code.rb", line) }

    assert_nil anchors[0]
    assert_equal ["lib/code.rb", "LEFT", 4], anchors[1].deconstruct
    assert_equal @anchor, anchors[2]
    assert_equal ["lib/code.rb", "RIGHT", 15], anchors[3].deconstruct
  end

  def test_draft_edits_persist_and_old_revision_is_kept_separate
    @store.save(@pr, @anchor, " First draft ")
    @store.save(@pr, @anchor, "Edited draft")
    @store.close
    @store = PRManager::ReviewStore.new(@path)

    assert_equal ["Edited draft"], @store.drafts(@pr).map(&:body)
    new_pr = @pr.merge("base_sha" => "base2")
    assert_empty @store.drafts(new_pr)
    assert_equal "Edited draft", @store.older_drafts(new_pr).first.last
    @store.delete(@pr, @anchor)
    assert_empty @store.drafts(@pr)
  end

  def test_submitting_moves_a_verified_batch_to_history_atomically
    @store.save(@pr, @anchor, "Please revise")
    pending = @store.drafts(@pr)
    @store.save(@pr, @anchor, "Please revise the name")
    assert_raises(ArgumentError) { @store.submit_demo(@pr, event: "approve", summary: "", expected: pending) }
    assert_empty @store.submitted(@pr)

    @store.submit_demo(@pr, event: "request_changes", summary: "Naming", expected: @store.drafts(@pr))
    assert_empty @store.drafts(@pr)
    review = @store.submitted(@pr).fetch(0)
    assert_equal "request_changes", review.fetch("event")
    assert_equal "Naming", review.fetch("summary")
    assert_equal ["lib/code.rb", "RIGHT", 14, "Please revise the name"],
                 review.fetch("comments").first.values_at("path", "side", "line", "body")
  end
end
