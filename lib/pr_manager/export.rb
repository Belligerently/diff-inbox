# frozen_string_literal: true

require "byte_batcher"
require "fileutils"
require "securerandom"
require "tmpdir"

module PRManager
  module Export
    def self.write(parent:, pr:, diff:, checks:, max_bytes:)
      prefix = "#{pr.fetch('repo').tr('/', '-')}-#{pr.fetch('number')}-review"
      destination = File.join(parent, "#{prefix}-#{SecureRandom.hex(6)}")
      staging = Dir.mktmpdir(".review-", parent)
      batches = ByteBatcher.json(records(pr, diff, checks), max_bytes: max_bytes)
      batches.each_with_index do |payload, index|
        path = File.join(staging, format("part-%05d.json", index + 1))
        File.open(path, "wb", 0o600) { |file| file.write(payload) }
      end
      File.rename(staging, destination)
      destination
    rescue ByteBatcher::OversizedItemError => error
      raise ArgumentError, "A review record needs #{error.framed_bytes} bytes. Increase the file limit."
    ensure
      FileUtils.remove_entry(staging) if staging && File.directory?(staging)
    end

    def self.records(pr, diff, checks)
      Enumerator.new do |stream|
        stream << pr.merge(
          "type" => "pull_request", "files_complete" => diff.fetch("complete"), "checks_available" => !checks.nil?
        )
        checks&.each { |check| stream << check.merge("type" => "check") }
        diff.fetch("files").each do |file|
          path = file.fetch("filename")
          patch = file["patch"]
          stream << file.slice("status", "additions", "deletions", "previous_filename").merge(
            "type" => "file", "path" => path, "patch_available" => !patch.nil?
          )
          next unless patch

          patch.each_line.with_index(1) do |line, offset|
            stream << {"type" => "patch_line", "path" => path, "offset" => offset, "text" => line}
          end
        end
      end
    end

    private_class_method :records
  end
end
