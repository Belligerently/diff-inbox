# frozen_string_literal: true

require "time"

module PRManager
  module Timestamp
    FORMATS = {
      "24h" => "24-hour (local)",
      "12h" => "12-hour (local)",
      "relative" => "Relative",
      "iso" => "ISO 8601 (UTC)"
    }.freeze
    RELATIVE_UNITS = [["day", 86_400], ["hour", 3600], ["minute", 60]].freeze

    def self.display(value, format, now: Time.now)
      text = value.to_s
      return if text.empty?

      time = Time.iso8601(text)
      case format
      when "12h" then time.localtime.strftime("%b %-d, %Y, %-I:%M %p %Z")
      when "relative" then relative(time, now)
      when "iso" then time.utc.iso8601
      else time.localtime.strftime("%b %-d, %Y, %H:%M %Z")
      end
    rescue ArgumentError
      text
    end

    def self.relative(time, now)
      difference = (now - time).to_i
      unit, size = RELATIVE_UNITS.find { |_, seconds| difference.abs >= seconds }
      return "just now" unless unit

      count = difference.abs / size
      amount = "#{count} #{count == 1 ? unit : "#{unit}s"}"
      difference.negative? ? "in #{amount}" : "#{amount} ago"
    end
    private_class_method :relative
  end
end
