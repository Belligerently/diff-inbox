# frozen_string_literal: true

require "fileutils"
require "json"
require "tempfile"
require_relative "timestamp"

module PRManager
  class Preferences
    DEFAULTS = {
      "theme" => "system", "font_size" => 11, "line_numbers" => true, "wrap" => false,
      "syntax_colors" => true, "export_kib" => 256, "time_format" => "24h"
    }.freeze
    THEMES = %w[system light dark].freeze

    def self.open(demo:)
      root = ENV["XDG_CONFIG_HOME"]
      root = File.join(Dir.home, ".config") unless root&.start_with?("/")
      filename = demo ? "demo-settings.json" : "settings.json"
      new(File.join(root, "pr-mgr-ruby", filename))
    end

    def initialize(path)
      @path = path
      @values = normalize(read)
    end

    def [](key)
      @values.fetch(key)
    end

    def save(values)
      replacement = normalize(values)
      directory = File.dirname(@path)
      FileUtils.mkdir_p(directory, mode: 0o700)
      Tempfile.create(".settings-", directory) do |file|
        file.write(JSON.pretty_generate(replacement) + "\n")
        file.flush
        File.rename(file.path, @path)
      end
      @values = replacement
    end

    private

    def read
      JSON.parse(File.read(@path))
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def normalize(values)
      values = {} unless values.is_a?(Hash)
      DEFAULTS.to_h do |key, fallback|
        value = values[key]
        valid = case key
                when "theme" then THEMES.include?(value)
                when "time_format" then Timestamp::FORMATS.key?(value)
                when "font_size" then value.is_a?(Integer) && (8..24).cover?(value)
                when "export_kib" then value.is_a?(Integer) && (1..8192).cover?(value)
                else value == true || value == false
                end
        [key, valid ? value : fallback]
      end
    end
  end
end
