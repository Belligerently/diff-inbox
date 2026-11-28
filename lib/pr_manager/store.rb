# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "sqlite3"
require "time"
require_relative "inbox_filters"

module PRManager
  class Store
    def self.open(token:, demo:, account_id: nil)
      root = ENV["XDG_CACHE_HOME"]
      root = File.join(Dir.home, ".cache") unless root&.start_with?("/")
      directory = File.join(root, "pr-mgr-ruby")
      FileUtils.mkdir_p(directory, mode: 0o700)
      new(File.join(directory, "#{scope(token: token, demo: demo, account_id: account_id)}.sqlite3"))
    end

    def self.scope(token:, demo:, account_id: nil)
      return "demo" if demo
      return "github-account-#{Integer(account_id)}" if account_id

      Digest::SHA256.hexdigest("github\0#{token}")
    end

    def initialize(path)
      File.open(path, File::WRONLY | File::CREAT, 0o600).close
      @db = SQLite3::Database.new(path)
      @db.busy_timeout = 2_000
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS settings (
          key TEXT PRIMARY KEY, value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS inbox (
          repo TEXT PRIMARY KEY, payload TEXT NOT NULL, fetched_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS details (
          repo TEXT NOT NULL, number INTEGER NOT NULL, revision TEXT NOT NULL,
          kind TEXT NOT NULL, payload TEXT NOT NULL, fetched_at TEXT NOT NULL,
          PRIMARY KEY (repo, number, revision, kind)
        );
        CREATE TABLE IF NOT EXISTS inbox_filter_status (
          repo TEXT NOT NULL, mode TEXT NOT NULL, number INTEGER NOT NULL, head TEXT NOT NULL, base TEXT NOT NULL,
          matched INTEGER NOT NULL, checked_at TEXT NOT NULL,
          PRIMARY KEY (repo, mode, number)
        );
      SQL
    end

    def repositories(default: [])
      value = @db.get_first_value("SELECT value FROM settings WHERE key = 'repositories'")
      value ? JSON.parse(value) : default
    end

    def repositories=(repos)
      @db.execute("INSERT OR REPLACE INTO settings VALUES ('repositories', ?)", [JSON.generate(repos)])
    end

    def inbox(repo)
      decode(@db.get_first_row("SELECT payload, fetched_at FROM inbox WHERE repo = ?", [repo]))
    end

    def save_inbox(repo, rows)
      @db.execute("INSERT OR REPLACE INTO inbox VALUES (?, ?, ?)", [repo, JSON.generate(rows), timestamp])
    end

    def inbox_filter_status(repos, mode)
      repos.each_with_object({}) do |repo, entries|
        @db.execute(<<~SQL, [repo, mode]).each do |number, head, base, matched, checked_at|
          SELECT number, head, base, matched, checked_at FROM inbox_filter_status WHERE repo = ? AND mode = ?
        SQL
          entries[[repo, number, head, base]] = InboxFilters::Cached.new(matched == 1, checked_at)
        end
      end
    end

    def save_inbox_filter_status(mode, matches, checked_at:)
      @db.transaction(:immediate) do
        matches.each do |(repo, number, head, base), match|
          @db.execute(<<~SQL, [repo, mode, number, head, base, match ? 1 : 0, checked_at])
            INSERT INTO inbox_filter_status VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (repo, mode, number) DO UPDATE SET
              head = excluded.head, base = excluded.base, matched = excluded.matched, checked_at = excluded.checked_at
            WHERE excluded.checked_at >= inbox_filter_status.checked_at
          SQL
        end
      end
    end

    def remove_open_pull(pr)
      repo, number = pr.values_at("repo", "number")
      @db.transaction(:immediate) do
        snapshot = inbox(repo)
        next unless snapshot

        remaining = snapshot.first.reject { |row| row.fetch("number") == number }
        @db.execute("UPDATE inbox SET payload = ? WHERE repo = ?", [JSON.generate(remaining), repo])
      end
    end

    def detail(pr, kind)
      decode(@db.get_first_row(<<~SQL, key(pr, kind)))
        SELECT payload, fetched_at FROM details WHERE repo = ? AND number = ? AND revision = ? AND kind = ?
      SQL
    end

    def save_detail(pr, kind, payload)
      @db.execute("INSERT OR REPLACE INTO details VALUES (?, ?, ?, ?, ?, ?)",
                  key(pr, kind) + [JSON.generate(payload), timestamp])
    end

    def close
      @db.close
    end

    private

    def key(pr, kind)
      head = pr.fetch("head_sha")
      revision = %w[files review_comments].include?(kind) ? "#{head}:#{pr.fetch('base_sha')}" : head
      [pr.fetch("repo"), pr.fetch("number"), revision, kind]
    end

    def timestamp
      Time.now.utc.iso8601
    end

    def decode(row)
      [JSON.parse(row.first), row.last] if row
    end
  end
end
