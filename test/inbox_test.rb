# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/store"
require_relative "../lib/pr_manager/review_store"
require_relative "../lib/pr_manager/export"
require_relative "../lib/pr_manager/demo"

class InboxTest < Minitest::Test
  def test_github_lists_all_pages_and_keeps_repository_identity
    calls = []
    transport = lambda do |uri|
      calls << uri.request_uri
      case uri.path
      when "/repos/org/repo/pulls"
        ok([pull(1)], link: '<https://api.github.com/repositories/123/pulls?page=2>; rel="next"')
      when "/repositories/123/pulls"
        ok([pull(2)])
      else
        flunk("Unexpected request #{uri}")
      end
    end
    rows = PRManager::GitHub.new(transport: transport).pulls("org/repo")
    assert_equal([1, 2], rows.map { |row| row.fetch("number") })
    assert_equal ["org/repo"], rows.map { |row| row.fetch("repo") }.uniq
    assert_equal 2, calls.size
  end

  def test_overlapping_github_reads_share_one_request
    entered = Queue.new
    release = Queue.new
    client = PRManager::GitHub.new(transport: lambda do |_uri|
      entered << true
      release.pop
      ok([pull(1)])
    end)

    first = Thread.new { client.pulls("org/repo") }
    Timeout.timeout(2) { entered.pop }
    second = Thread.new { client.pulls("org/repo") }
    Timeout.timeout(2) { Thread.pass until second.status == "sleep" }
    release << true
    release << true
    assert_equal first.value, second.value
    assert_empty entered
  ensure
    [first, second].compact.each { |thread| thread.kill if thread.alive? }
  end

  def test_pull_refresh_reuses_cached_pages_and_fetches_changed_pages
    next_page = '<https://api.github.com/repositories/123/pulls?page=2>; rel="next"'
    calls = []
    responses = [
      ok([pull(1)], link: next_page, etag: 'W/"first"'), ok([pull(2)], etag: '"second"'),
      not_modified, ok([pull(3)], etag: '"changed"'), not_modified, not_modified
    ]
    client = PRManager::GitHub.new(transport: lambda do |uri, headers: {}|
      calls << [uri.path, headers["If-None-Match"]]
      responses.shift
    end)

    initial = client.pulls("org/repo")
    assert_equal([1, 2], initial.map { |pr| pr.fetch("number") })
    initial.first.fetch("title").replace("Changed by the caller")
    updated = client.pulls("org/repo")
    assert_equal([1, 3], updated.map { |pr| pr.fetch("number") })
    assert_equal "Example #1", updated.first.fetch("title")
    assert_equal updated, client.pulls("org/repo")
    assert_equal [
      ["/repos/org/repo/pulls", nil], ["/repositories/123/pulls", nil],
      ["/repos/org/repo/pulls", 'W/"first"'], ["/repositories/123/pulls", '"second"'],
      ["/repos/org/repo/pulls", 'W/"first"'], ["/repositories/123/pulls", '"changed"']
    ], calls
  end

  def test_full_terminal_pull_page_is_reloaded_to_discover_new_pages
    full_page = (1..100).map { |number| pull(number) }
    next_page = '<https://api.github.com/repositories/123/pulls?page=2>; rel="next"'
    replies = [ok(full_page, etag: '"same"'), ok(full_page, link: next_page, etag: '"same"'), ok([pull(101)])]
    client = PRManager::GitHub.new(transport: lambda do |_uri, headers: {}|
      assert_empty headers
      replies.shift
    end)

    assert_equal 100, client.pulls("org/repo").size
    assert_equal 101, client.pulls("org/repo").size
  end

  def test_failed_pull_refresh_keeps_the_previous_complete_page_validators
    next_page = '<https://api.github.com/repositories/123/pulls?page=2>; rel="next"'
    replies = [
      ok([pull(1)], link: next_page, etag: '"initial"'), ok([pull(2)], etag: '"second"'),
      ok([pull(3)], link: next_page, etag: '"interrupted"'), IOError.new,
      not_modified, not_modified
    ]
    validators = []
    client = PRManager::GitHub.new(transport: lambda do |_uri, headers: {}|
      validators << headers["If-None-Match"]
      reply = replies.shift
      raise reply if reply.is_a?(Exception)

      reply
    end)

    original = client.pulls("org/repo")
    assert_raises(PRManager::GitHub::Error) { client.pulls("org/repo") }
    assert_equal original, client.pulls("org/repo")
    assert_equal [nil, nil, '"initial"', '"second"', '"initial"', '"second"'], validators
  end

  def test_github_does_not_send_credentials_to_a_pagination_host
    calls = []
    transport = lambda do |uri|
      calls << uri.host
      ok([], link: '<https://github.example/repositories/123/pulls?page=2>; rel="next"')
    end
    client = PRManager::GitHub.new(token: "example", transport: transport)
    assert_raises(PRManager::GitHub::Error) { client.pulls("org/repo") }
    assert_equal ["api.github.com"], calls
  end

  def test_github_rejects_files_if_the_head_changed_during_pagination
    sha = "a" * 40
    next_sha = "b" * 40
    base = "f" * 40
    heads = [sha, next_sha]
    transport = lambda do |uri|
      if uri.path.end_with?("/files")
        ok([{"filename" => "README.md"}])
      else
        ok({"head" => {"sha" => heads.shift}, "base" => {"sha" => base}, "changed_files" => 1})
      end
    end
    client = PRManager::GitHub.new(transport: transport)
    pr = {"repo" => "org/repo", "number" => 1, "head_sha" => sha, "base_sha" => base}
    assert_match(/head or base changed/, assert_raises(PRManager::GitHub::Error) { client.files(pr) }.message)
  end

  def test_sqlite_persists_repository_snapshots_and_keeps_diffs_scoped_to_the_head
    demo = PRManager::Demo.new
    repo = PRManager::Demo::REPOSITORIES.first
    pr = demo.pulls(repo).first
    diff = demo.files(pr)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "cache.sqlite3")
      store = PRManager::Store.new(path)
      store.repositories = [repo]
      store.save_inbox(repo, [pr])
      store.save_detail(pr, "files", diff)
      store.close
      store = PRManager::Store.new(path)
      begin
        assert_equal [repo], store.repositories
        assert_equal [pr], store.inbox(repo).first
        assert_equal diff, store.detail(pr, "files").first
        assert_nil store.detail(pr.merge("head_sha" => "new-head"), "files")
        assert_nil store.detail(pr.merge("base_sha" => "new-base"), "files")
        store.save_inbox(repo, [])
        assert_empty store.inbox(repo).first
        assert_equal 0o600, File.stat(path).mode & 0o777
      ensure
        store.close
      end
    end
  end

  def test_review_bundle_is_byte_limited_and_oversized_records_leave_no_partial_export
    demo = PRManager::Demo.new
    pr = demo.pulls(PRManager::Demo::REPOSITORIES.first).first
    diff = demo.files(pr)
    diff["files"].first["patch"] = ("+Café\n" * 50)
    Dir.mktmpdir do |directory|
      expect = ["+Café\n"] * 50
      path = PRManager::Export.write(parent: directory, pr: pr, diff: diff, checks: demo.checks(pr), max_bytes: 512)
      parts = Dir.glob(File.join(path, "*.json"))
      assert_operator parts.size, :>, 1
      assert(parts.all? { |part| File.size(part) <= 512 })
      records = parts.flat_map { |part| JSON.parse(File.read(part)) }
      readme_lines = records.select { |record| record["type"] == "patch_line" && record["path"] == "README.md" }
      assert_equal(expect, readme_lines.map { |record| record.fetch("text") })
      assert_equal "pull_request", records.first.fetch("type")

      diff["files"].first["patch"] += ("x" * 1_000)
      assert_raises(ArgumentError) do
        PRManager::Export.write(parent: directory, pr: pr, diff: diff, checks: [], max_bytes: 512)
      end
      assert_equal [File.basename(path)], Dir.children(directory)
    end
  end

  def test_an_empty_repository_selection_does_not_restore_the_sample_defaults
    Dir.mktmpdir do |directory|
      store = PRManager::Store.new(File.join(directory, "repos.sqlite3"))
      assert_equal PRManager::Demo::REPOSITORIES, store.repositories(default: PRManager::Demo::REPOSITORIES)
      store.repositories = []
      assert_empty store.repositories(default: PRManager::Demo::REPOSITORIES)
    ensure
      store&.close
    end
  end

  def test_repository_selection_survives_cache_replacement_and_preserves_empty_choices
    Dir.mktmpdir do |directory|
      first_cache = PRManager::Store.new(File.join(directory, "previous-cache.sqlite3"))
      workspace = File.join(directory, "reviews.sqlite3")
      reviews = PRManager::ReviewStore.new(workspace)
      assert_nil reviews.restore_repositories(first_cache, default: nil)

      first_cache.repositories = %w[org/one org/two]
      assert_equal %w[org/one org/two], reviews.restore_repositories(first_cache, default: [])
      first_cache.close
      first_cache = nil
      reviews.close
      reviews = nil

      fresh_cache = PRManager::Store.new(File.join(directory, "fresh-cache.sqlite3"))
      reviews = PRManager::ReviewStore.new(workspace)
      assert_equal %w[org/one org/two], reviews.restore_repositories(fresh_cache, default: [])

      reviews.repositories = []
      fresh_cache.repositories = %w[org/old]
      assert_empty reviews.restore_repositories(fresh_cache, default: %w[org/default])
    ensure
      first_cache&.close
      fresh_cache&.close
      reviews&.close
    end
  end

  private

  def pull(number)
    {
      "number" => number, "title" => "Example ##{number}", "user" => {"login" => "maintainer"},
      "head" => {"sha" => "e" * 40}, "base" => {"sha" => "f" * 40}, "updated_at" => "2026-11-27T13:00:00Z"
    }
  end

  def not_modified
    Net::HTTPNotModified.new("1.1", "304", "Not Modified")
  end

  def ok(payload, link: nil, etag: nil)
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response.body = JSON.generate(payload)
    response.instance_variable_set(:@read, true)
    response["Link"] = link if link
    response["ETag"] = etag if etag
    response
  end
end
