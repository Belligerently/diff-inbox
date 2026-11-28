# frozen_string_literal: true

require_relative "patch"

module PRManager
  module Diagnostics
    def self.local(files)
      files.flat_map do |file|
        next [] unless file["patch"]

        path = file.fetch("filename")
        document = Patch.parse(path, file.fetch("patch"))
        added = document.lines.select { |line| line.kind == :added }
        whitespace = added.filter_map do |line|
          next unless /[ \t]\z/.match?(line.text)

          finding(path, line.new_line, "warning", "Trailing whitespace on an added line")
        end
        whitespace + ruby_syntax(file, document, added)
      end
    end

    def self.ruby_syntax(file, document, added)
      return [] unless document.lexer == Rouge::Lexers::Ruby && file.fetch("status") == "added"
      return [] if file.fetch("patch").bytesize > Patch::HIGHLIGHT_LIMIT
      return [] unless added.length == file.fetch("additions") &&
                       added.each_with_index.all? { |line, index| line.new_line == index + 1 }

      require "prism"

      code = added.map(&:text).join("\n")
      Prism.parse(code).errors.map do |error|
        finding(file.fetch("filename"), error.location.start_line, "failure", error.message)
      end
    end

    def self.finding(path, line, level, message)
      {"path" => path, "start_line" => line, "level" => level, "message" => message}
    end

    private_class_method :ruby_syntax, :finding
  end
end
