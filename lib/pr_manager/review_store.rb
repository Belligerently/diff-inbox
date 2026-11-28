# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "sqlite3"
require "time"

module PRManager
  class ReviewStore
    Anchor = Data.define(:path, :side, :line) do
      def self.for_line(path, line)
        return unless line.new_line || line.old_line

        line.new_line ? new(path, "RIGHT", line.new_line) : new(path, "LEFT", line.old_line)
      end

      def label
        "#{path} · #{side == 'LEFT' ? 'Old' : 'New'} line #{line}"
      end
    end

    Comment = Data.define(:anchor, :body)
    EVENTS = {"comment" => "Comment", "approve" => "Approve", "request_changes" => "Request changes"}.freeze

    def self.open(scope)
      root = ENV["XDG_DATA_HOME"]
      root = File.join(Dir.home, ".local", "share") unless root&.start_with?("/")
      directory = File.join(root, "pr-mgr-ruby")
      FileUtils.mkdir_p(directory, mode: 0o700)
      new(File.join(directory, "reviews-#{scope}.sqlite3"))
    end

    def initialize(path)
      File.open(path, File::WRONLY | File::CREAT, 0o600).close
      @db = SQLite3::Database.new(path)
      @db.busy_timeout = 2_000
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS workspace_settings (
          key TEXT PRIMARY KEY, value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS drafts (
          repo TEXT NOT NULL, number INTEGER NOT NULL, head TEXT NOT NULL, base TEXT NOT NULL,
          path TEXT NOT NULL, side TEXT NOT NULL, line INTEGER NOT NULL, body TEXT NOT NULL,
          PRIMARY KEY (repo, number, head, base, path, side, line)
        );
        CREATE TABLE IF NOT EXISTS submitted_reviews (
          id INTEGER PRIMARY KEY, repo TEXT NOT NULL, number INTEGER NOT NULL,
          head TEXT NOT NULL, base TEXT NOT NULL, payload TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS live_review_attempts (
          repo TEXT NOT NULL, number INTEGER NOT NULL, token TEXT NOT NULL,
          process_id INTEGER NOT NULL, uncertain INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (repo, number)
        );
        CREATE TABLE IF NOT EXISTS demo_thread_resolutions (
          repo TEXT NOT NULL, number INTEGER NOT NULL, thread_id TEXT NOT NULL, resolved INTEGER NOT NULL,
          PRIMARY KEY (repo, number, thread_id)
        );
        CREATE TABLE IF NOT EXISTS demo_thread_replies (
          id INTEGER PRIMARY KEY, repo TEXT NOT NULL, number INTEGER NOT NULL,
          thread_id TEXT NOT NULL, body TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS demo_merges (
          repo TEXT NOT NULL, number INTEGER NOT NULL, method TEXT NOT NULL,
          PRIMARY KEY (repo, number)
        );
      SQL
    end

    def restore_repositories(cache, default:)
      current = repositories
      return current unless current.nil?

      legacy = cache.repositories(default: nil)
      return default if legacy.nil?

      @db.execute("INSERT OR IGNORE INTO workspace_settings VALUES ('repositories', ?)", [JSON.generate(legacy)])
      repositories
    end

    def repositories
      value = @db.get_first_value("SELECT value FROM workspace_settings WHERE key = 'repositories'")
      JSON.parse(value) if value
    end

    def repositories=(names)
      @db.execute("INSERT OR REPLACE INTO workspace_settings VALUES ('repositories', ?)", [JSON.generate(names)])
    end

    def drafts(pr)
      @db.execute(<<~SQL, revision(pr)).map { |path, side, line, body| Comment.new(Anchor.new(path, side, line), body) }
        SELECT path, side, line, body FROM drafts
        WHERE repo = ? AND number = ? AND head = ? AND base = ?
        ORDER BY path, line, side
      SQL
    end

    def older_drafts(pr)
      @db.execute(<<~SQL, revision(pr))
        SELECT head, base, path, side, line, body FROM drafts
        WHERE repo = ? AND number = ? AND (head != ? OR base != ?)
        ORDER BY head, base, path, line, side
      SQL
    end

    def save(pr, anchor, text)
      body = text.strip
      raise ArgumentError, "Enter a comment before saving." if body.empty?

      @db.execute("INSERT OR REPLACE INTO drafts VALUES (?, ?, ?, ?, ?, ?, ?, ?)", revision(pr) + anchor.deconstruct + [body])
    end

    def delete(pr, anchor)
      @db.execute(<<~SQL, revision(pr) + anchor.deconstruct)
        DELETE FROM drafts
        WHERE repo = ? AND number = ? AND head = ? AND base = ? AND path = ? AND side = ? AND line = ?
      SQL
    end

    def submit_demo(pr, event:, summary:, expected:)
      raise ArgumentError, "Choose a review type." unless EVENTS.key?(event)

      @db.transaction(:immediate) do
        pending = drafts(pr)
        raise ArgumentError, "Drafts changed. Reopen the review and try again." unless pending == expected
        raise ArgumentError, "Save at least one draft before submitting." if pending.empty?

        payload = {
          "event" => event, "summary" => summary.strip, "submitted_at" => Time.now.utc.iso8601,
          "comments" => pending.map { |comment| comment.anchor.to_h.transform_keys(&:to_s).merge("body" => comment.body) }
        }
        @db.execute("INSERT INTO submitted_reviews (repo, number, head, base, payload) VALUES (?, ?, ?, ?, ?)",
                    revision(pr) + [JSON.generate(payload)])
        @db.execute("DELETE FROM drafts WHERE repo = ? AND number = ? AND head = ? AND base = ?", revision(pr))
        payload
      end
    end

    def live_attempt(pr)
      @db.get_first_value("SELECT token FROM live_review_attempts WHERE repo = ? AND number = ?", pull_id(pr))
    end

    def begin_live(pr, expected:)
      @db.transaction(:immediate) do
        raise ArgumentError, "A previous GitHub submission still needs checking." if live_attempt(pr)
        raise ArgumentError, "Drafts changed. Reopen the review and try again." unless drafts(pr) == expected
        raise ArgumentError, "Save at least one draft before submitting." if expected.empty?

        token = SecureRandom.uuid
        @db.execute("INSERT INTO live_review_attempts (repo, number, token, process_id) VALUES (?, ?, ?, ?)",
                    pull_id(pr) + [token, Process.pid])
        token
      end
    end

    def mark_live_uncertain(pr, token)
      @db.execute("UPDATE live_review_attempts SET uncertain = 1 WHERE repo = ? AND number = ? AND token = ?",
                  pull_id(pr) + [token])
    end

    def recoverable_live_attempt(pr)
      attempt = @db.get_first_row("SELECT token, process_id, uncertain FROM live_review_attempts WHERE repo = ? AND number = ?",
                                  pull_id(pr))
      return unless attempt

      token, pid, uncertain = attempt
      token if uncertain == 1 || !process_running?(pid)
    end

    def release_live(pr, token)
      @db.execute("DELETE FROM live_review_attempts WHERE repo = ? AND number = ? AND token = ?", pull_id(pr) + [token])
    end

    def confirm_live(pr, token, sent:)
      @db.transaction(:immediate) do
        raise ArgumentError, "The live review attempt was changed." unless live_attempt(pr) == token

        sent.each do |comment|
          @db.execute(<<~SQL, revision(pr) + comment.anchor.deconstruct + [comment.body])
            DELETE FROM drafts
            WHERE repo = ? AND number = ? AND head = ? AND base = ? AND path = ? AND side = ? AND line = ? AND body = ?
          SQL
        end
        release_live(pr, token)
      end
    end

    def demo_merged_pulls
      @db.execute("SELECT repo, number FROM demo_merges")
    end

    def save_demo_merge(pr, method)
      @db.execute("INSERT OR IGNORE INTO demo_merges VALUES (?, ?, ?)", pull_id(pr) + [method])
    end

    def demo_resolutions(pr)
      @db.execute("SELECT thread_id, resolved FROM demo_thread_resolutions WHERE repo = ? AND number = ?",
                  pull_id(pr)).to_h
    end

    def set_demo_resolution(pr, id, resolved)
      @db.execute("INSERT OR REPLACE INTO demo_thread_resolutions VALUES (?, ?, ?, ?)", pull_id(pr) + [id, resolved ? 1 : 0])
    end

    def demo_replies(pr)
      @db.execute("SELECT id, thread_id, body FROM demo_thread_replies WHERE repo = ? AND number = ? ORDER BY id",
                  pull_id(pr))
    end

    def save_demo_reply(pr, thread_id, body)
      @db.execute("INSERT INTO demo_thread_replies (repo, number, thread_id, body) VALUES (?, ?, ?, ?)",
                  pull_id(pr) + [thread_id, body])
      @db.last_insert_row_id
    end

    def submitted(pr)
      @db.execute(<<~SQL, revision(pr)).map { |id, payload| JSON.parse(payload).merge("local_id" => id) }
        SELECT id, payload FROM submitted_reviews
        WHERE repo = ? AND number = ? AND head = ? AND base = ? ORDER BY id DESC
      SQL
    end

    def close
      @db.close
    end

    private

    def process_running?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def pull_id(pr)
      pr.values_at("repo", "number")
    end

    def revision(pr)
      pull_id(pr) + pr.values_at("head_sha", "base_sha")
    end
  end
end
