# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/pr_manager/preferences"

class TimestampTest < Minitest::Test
  def test_formats_the_same_timestamp_in_local_time_relative_time_and_utc
    time = Time.local(2026, 11, 24, 15, 25)
    value = time.iso8601

    assert_match(/15:25/, PRManager::Timestamp.display(value, "24h"))
    assert_match(/3:25 PM/, PRManager::Timestamp.display(value, "12h"))
    assert_equal "2 hours ago", PRManager::Timestamp.display(value, "relative", now: time + 7200)
    assert_equal "in 1 minute", PRManager::Timestamp.display(value, "relative", now: time - 60)
    assert_equal time.getutc.iso8601, PRManager::Timestamp.display(value, "iso")
    assert_nil PRManager::Timestamp.display(nil, "iso")
  end

  def test_existing_settings_use_24_hour_time_and_new_preference_is_saved
    Dir.mktmpdir do |directory|
      path = File.join(directory, "settings.json")
      File.write(path, '{"theme":"dark"}')

      preferences = PRManager::Preferences.new(path)
      assert_equal "24h", preferences["time_format"]
      preferences.save({"theme" => "dark", "time_format" => "relative"})

      reopened = PRManager::Preferences.new(path)
      assert_equal "relative", reopened["time_format"]
      assert_equal "dark", reopened["theme"]
    end
  end
end
