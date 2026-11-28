# frozen_string_literal: true

module PRManager
  class Patch
    HUNK = /\A@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/
    KINDS = {"+" => :added, "-" => :removed, " " => :context}.freeze
    HIGHLIGHT_LIMIT = 200_000
    Line = Data.define(:kind, :text, :old_line, :new_line)
    Document = Data.define(:lexer, :lines, :hunks)

    def self.parse(path, patch)
      require "rouge"

      before = after = nil
      hunks = []
      lines = patch.to_s.each_line.map do |text|
        text = text.delete_suffix("\n").delete_suffix("\r")
        if (header = HUNK.match(text))
          before, after = header.captures.map(&:to_i)
          hunks << []
          Line.new(:hunk, text, nil, nil)
        elsif before && (kind = KINDS[text[0]])
          old_line = kind == :added ? nil : before
          new_line = kind == :removed ? nil : after
          before += 1 if old_line
          after += 1 if new_line
          Line.new(kind, text[1..], old_line, new_line).tap { |line| hunks.last << line }
        else
          Line.new(:metadata, text, nil, nil)
        end
      end
      first_hunk = hunks.first || []
      shebang = first_hunk.find { |line| line.new_line == 1 && line.text.start_with?("#!") }&.text
      lexer = Rouge::Lexer.guess(filename: File.basename(path), source: shebang)
      Document.new(lexer, lines, hunks)
    rescue Rouge::Guesser::Ambiguous
      Document.new(Rouge::Lexers::PlainText, lines, hunks)
    end

    def self.tokens(document)
      return {} unless highlightable?(document)

      document.hunks.each_with_object({}) do |hunk, output|
        token_rows(document.lexer, hunk).each { |line, tokens| output[line] = tokens }
      end
    end

    def self.highlightable?(document)
      document.lexer != Rouge::Lexers::PlainText && document.lines.sum { |line| line.text.bytesize } <= HIGHLIGHT_LIMIT
    end

    def self.token_rows(lexer, hunk)
      return enum_for(__method__, lexer, hunk) unless block_given?

      if hunk.any? { |line| line.kind == :removed }
        tokenize(lexer, hunk.reject { |line| line.kind == :added }) do |line, tokens|
          yield line, tokens if line.kind == :removed
        end
      end
      tokenize(lexer, hunk.reject { |line| line.kind == :removed }) { |line, tokens| yield line, tokens }
    end

    def self.tokenize(lexer, lines)
      return if lines.empty?

      source = lines.map(&:text).join("\n") + "\n"
      line_index = 0
      tokens = []
      lexer.new.lex(source).each do |token, value|
        value.each_line do |piece|
          line = lines[line_index]
          break unless line

          text = piece.delete_suffix("\n")
          tokens << [token.qualname, text] unless text.empty?
          if piece.end_with?("\n")
            yield line, tokens
            line_index += 1
            tokens = []
          end
        end
      end
    end

    private_class_method :tokenize
  end
end
