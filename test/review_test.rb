# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/diagnostics"
require_relative "../lib/pr_manager/github"
require_relative "../lib/pr_manager/preferences"

class ReviewTest < Minitest::Test
  def test_language_detection_and_hunk_coordinates
    patch = "@@ -8,3 +12,3 @@\n def worker\n-  1\n+  2\n end"
    document = PRManager::Patch.parse("src/worker.rb", patch)

    assert_equal "ruby", document.lexer.tag
    assert_equal([
      [:hunk, nil, nil], [:context, 8, 12], [:removed, 9, nil],
      [:added, nil, 13], [:context, 10, 14]
    ], document.lines.map { |line| [line.kind, line.old_line, line.new_line] })
    tokens = PRManager::Patch.tokens(document)
    assert_equal [["Keyword", "def"], ["Text", " "], ["Name.Function", "worker"]],
                 tokens.fetch(document.lines[1])
    assert_equal "shell", PRManager::Patch.parse("entrypoint", "@@ -0,0 +1 @@\n+#!/bin/sh").lexer.tag
    assert_equal "plaintext", PRManager::Patch.parse("file.unsupported-xyz", nil).lexer.tag
  end

  def test_streaming_tokens_preserve_multiline_strings_on_both_sides
    patch = <<~DIFF
      @@ -1,4 +1,4 @@
       message = <<~TEXT
      -old body
      +new body
       TEXT
       puts message
    DIFF
    document = PRManager::Patch.parse("example.rb", patch)
    stream = PRManager::Patch.token_rows(document.lexer, document.hunks.first)
    removed, old_tokens = stream.next
    assert_equal :removed, removed.kind
    assert_equal "old body", old_tokens.map(&:last).join
    assert(old_tokens.all? { |kind, _| kind.start_with?("Literal.String") })

    remaining = {}
    loop do
      line, tokens = stream.next
      remaining[line] = tokens
    end
    changed = document.lines.find { |line| line.kind == :added }
    assert_equal "new body", remaining.fetch(changed).map(&:last).join
    assert(remaining.fetch(changed).all? { |kind, _| kind.start_with?("Literal.String") })
  end

  def test_diagnostics_parse_only_complete_new_ruby_files
    file = {
      "filename" => "worker.rb", "status" => "added", "additions" => 2,
      "patch" => "@@ -0,0 +1,2 @@\n+def worker\n+  (  "
    }
    complete = PRManager::Diagnostics.local([file])
    incomplete = PRManager::Diagnostics.local([file.merge("additions" => 3)])
    assert(complete.any? { |finding| finding.fetch("level") == "failure" })
    assert_equal(["warning"], incomplete.map { |finding| finding.fetch("level") })
    assert_equal 2, incomplete.first.fetch("start_line")
  end

  def test_preferences_round_trip_and_ignore_invalid_values
    Dir.mktmpdir do |folder|
      path = File.join(folder, "config", "settings.json")
      preferences = PRManager::Preferences.new(path)
      assert_equal "system", preferences["theme"]
      preferences.save("theme" => "dark", "font_size" => 14, "wrap" => true, "export_kib" => 0)
      reopened = PRManager::Preferences.new(path)
      assert_equal "dark", reopened["theme"]
      assert_equal 14, reopened["font_size"]
      assert_equal true, reopened["wrap"]
      assert_equal 256, reopened["export_kib"]
      assert_equal 0o600, File.stat(path).mode & 0o777
    end
  end

  def test_github_annotations_keep_file_line_and_severity
    transport = lambda do |uri|
      assert_equal "/repos/org/repo/check-runs/42/annotations", uri.path
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.body = JSON.generate([
        {"path" => "worker.rb", "start_line" => 2, "end_line" => 3, "annotation_level" => "warning",
         "title" => "Example lint", "message" => "Consider renaming."}
      ])
      response.instance_variable_set(:@read, true)
      response
    end
    checks = PRManager::GitHub.new(transport: transport)
    actual = checks.annotations({"repo" => "org/repo"}, "42").first
    assert_equal ["worker.rb", 2, 3, "warning", "Example lint"], actual.values_at("path", "start_line", "end_line", "level", "title")
  end
end
