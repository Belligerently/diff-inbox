# frozen_string_literal: true

require_relative "review_store"
require_relative "timestamp"

module PRManager
  module ReviewThreads
    Thread = Data.define(:anchor, :root, :comments) do
      def location
        if anchor
          first = root["start_line"]
          return anchor.label unless first.is_a?(Integer) && first != anchor.line && root["start_side"] == anchor.side

          side = anchor.side == "LEFT" ? "Old" : "New"
          return "#{anchor.path} · #{side} lines #{first}–#{anchor.line}"
        end

        path = root.fetch("path")
        return "#{path} · File comment" if root["subject_type"] == "file"

        line = root["original_line"]
        line ? "#{path} · Outdated line #{line}" : "#{path} · No current line"
      end

      def status
        case root["resolved"]
        when true then "Resolved"
        when false then "Open"
        else "Status unavailable"
        end
      end

      def caption
        "#{status} · #{root.fetch('author')} · #{location}"
      end

      def text
        sections(nil).map { |caption, body| "#{caption}\n#{body}" }.join("\n\n")
      end

      def sections(format)
        comments.map do |comment|
          date = Timestamp.display(comment["created_at"], format) if format
          [[comment.fetch("author"), date].compact.join(" · "), comment.fetch("body")]
        end
      end
    end

    def self.group(comments)
      index = comments.to_h { |comment| [comment.fetch("id"), comment] }
      comments.group_by { |comment| root_for(comment, index).fetch("id") }.map do |id, members|
        root = index.fetch(id)
        Thread.new(anchor_for(root), root, [root] + members.reject { |comment| comment.equal?(root) })
      end
    end

    def self.root_for(comment, index)
      visited = {}
      while (parent = index[comment["in_reply_to_id"]])
        return comment if visited[comment.fetch("id")]

        visited[comment.fetch("id")] = true
        comment = parent
      end
      comment
    end

    def self.anchor_for(comment)
      line = comment["line"]
      side = comment["side"]
      return unless line.is_a?(Integer) && line.positive? && %w[LEFT RIGHT].include?(side)
      return if comment["outdated"] || comment["subject_type"] == "file" || (comment.key?("position") && comment["position"].nil?)

      ReviewStore::Anchor.new(comment.fetch("path"), side, line)
    end

    private_class_method :root_for, :anchor_for
  end
end
