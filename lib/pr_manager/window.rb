# frozen_string_literal: true

require "gtk3"
require_relative "action_icons"
require_relative "app_theme"
require_relative "demo_merges"
require_relative "demo_threads"
require_relative "diagnostics"
require_relative "diff_renderer"
require_relative "export"
require_relative "inbox_filters"
require_relative "inbox_list"
require_relative "markdown_view"
require_relative "merge_dialog"
require_relative "repository_picker"
require_relative "preferences"
require_relative "review_editor"
require_relative "review_threads"
require_relative "thread_editor"
require_relative "settings_dialog"
require_relative "worker_pool"

module PRManager
  class Window
    FilterRun = Data.define(:missing, :issues, :checked_at)

    def initialize(source:, store:, reviews:, demo:, preferences: Preferences.open(demo: demo),
                   auth_label: nil, auth_action: nil)
      @source = source
      @store = store
      @demo = demo
      @auth_label = auth_label
      @auth_action = auth_action
      @preferences = preferences
      @reviews = reviews
      @demo_threads = DemoThreads.new(reviews) if demo
      @merge_source = demo ? DemoMerges.new(reviews) : source
      @merged_pulls = demo ? @reviews.demo_merged_pulls.to_set : Set.new
      @app_theme = AppTheme.new
      @dark = @app_theme.apply(@preferences["theme"])
      @workers = WorkerPool.new
      @stale = {}
      @selection = 0
      @detail_requests = Hash.new(0)
      @filter_ticket = 0
      @filter_runs = {}
      @filter_cache = {}
      @repo_names = @reviews.restore_repositories(@store, default: @demo ? Demo::REPOSITORIES : [])
      build
      render_inbox
      refresh if @demo || !@repo_names.empty?
    end

    def show
      @window.show_all
    end

    def dispose
      @replacing_window = true
      @window.destroy
    end

    def authenticate_state(caption, enabled:)
      @auth_button.label = caption
      @auth_button.sensitive = enabled
    end

    def repository_selection
      GitHub.repositories(@repositories.text)
    rescue ArgumentError
      @repo_names
    end

    def notify(message)
      set_status(message)
    end

    private

    def build
      @window = Gtk::Window.new
      @window.title = @demo ? "Diff Inbox — Sample Data" : "Diff Inbox"
      @window.set_default_size(1040, 670)
      @window.signal_connect("destroy") do
        @workers.close
        @source.close if @source.respond_to?(:close)
        Gtk.main_quit unless @replacing_window
      end

      root = Gtk::Box.new(:vertical, 10)
      root.border_width = 12
      @window.add(root)

      toolbar = Gtk::Box.new(:horizontal, 8)
      inputs = Gtk::Box.new(:horizontal, 0)
      inputs.style_context.add_class("linked")
      @repositories = Gtk::Entry.new
      @repositories.text = @repo_names.join(", ")
      @repositories.placeholder_text = "owner/repo, another-org/repo"
      @repositories.tooltip_text = "Type repository names separated by commas"
      @repositories.signal_connect("activate") { refresh }
      inputs.pack_start(@repositories, expand: true, fill: true, padding: 0)
      source = @source if !@demo && @source.review_authenticated?
      samples = @demo ? Demo::REPOSITORIES : []
      chooser = RepositoryPicker.new(source: source, workers: @workers, sample_repos: samples,
                                     selection: method(:repository_selection)) do |chosen|
        @repositories.text = chosen.join(", ")
        refresh
      end
      @repository_picker = chooser.button
      inputs.pack_end(@repository_picker, expand: false, fill: false, padding: 0)
      @refresh = button("_Refresh", "sync") { refresh }
      toolbar.pack_start(label("Repositories"), expand: false, fill: false, padding: 0)
      toolbar.pack_start(inputs, expand: true, fill: true, padding: 0)
      toolbar.pack_start(@refresh, expand: false, fill: false, padding: 0)
      @settings_button = button("_Settings", "gear") { show_settings }
      toolbar.pack_start(@settings_button, expand: false, fill: false, padding: 0)
      if @auth_action
        @auth_button = button(@auth_label, @auth_label.start_with?("Reconnect") ? "mark-github" : "sign-in") { @auth_action.call(@window) }
        toolbar.pack_start(@auth_button, expand: false, fill: false, padding: 0)
      end
      root.pack_start(toolbar, expand: false, fill: true, padding: 0)

      panes = Gtk::Paned.new(:horizontal)
      panes.position = 355
      panes.pack1(build_inbox, resize: false, shrink: false)
      panes.pack2(build_detail, resize: true, shrink: false)
      root.pack_start(panes, expand: true, fill: true, padding: 0)

      @status = label("")
      @status.wrap = true
      @status.selectable = true
      root.pack_start(@status, expand: false, fill: true, padding: 0)
      set_status("Enter repositories to start your inbox.") if @repo_names.empty?
    end

    def build_inbox
      panel = Gtk::Box.new(:vertical, 8)
      panel.border_width = 4
      @search = Gtk::SearchEntry.new
      @search.placeholder_text = "Filter by title, author, or repository"
      @search.signal_connect("search-changed") { render_inbox }
      panel.pack_start(@search, expand: false, fill: true, padding: 0)
      @inbox_filter = Gtk::ComboBoxText.new
      InboxFilters::LABELS.each { |id, title| @inbox_filter.append(id, title) }
      @inbox_filter.active_id = "all"
      @inbox_filter.tooltip_text = "Filter PRs across the selected repositories"
      panel.pack_start(@inbox_filter, expand: false, fill: true, padding: 0)
      @filter_status = label("")
      @filter_status.wrap = true
      @filter_status.no_show_all = true
      panel.pack_start(@filter_status, expand: false, fill: true, padding: 0)

      @inbox = InboxList.new { |pr| select_pr(pr) }
      panel.pack_start(@inbox.widget, expand: true, fill: true, padding: 0)
      @inbox_filter.signal_connect("changed") do
        render_inbox
        load_inbox_filter
      end
      panel
    end

    def build_detail
      panel = Gtk::Box.new(:vertical, 8)
      panel.border_width = 4
      header = Gtk::Box.new(:horizontal, 8)
      @headline = label("Select a pull request")
      @headline.wrap = true
      @headline.selectable = true
      @headline.style_context.add_class("title")
      header.pack_start(@headline, expand: true, fill: true, padding: 0)
      @open = button("Open on _GitHub", "link-external") do
        next unless @pr

        Gio::AppInfo.launch_default_for_uri("https://github.com/#{@pr.fetch('repo')}/pull/#{@pr.fetch('number')}", nil)
      rescue GLib::Error => error
        set_status(error.message)
      end
      @open.sensitive = false
      header.pack_start(@open, expand: false, fill: false, padding: 0)
      if @demo || @source.review_authenticated?
        @merge_button = button("_Merge…", "git-merge") { open_merge }
        @merge_button.sensitive = false
        header.pack_start(@merge_button, expand: false, fill: false, padding: 0)
      end
      panel.pack_start(header, expand: false, fill: true, padding: 0)

      tabs = Gtk::Notebook.new
      @summary = MarkdownView.new
      tabs.append_page(scrolled(@summary.widget), Gtk::Label.new("Overview"))

      tabs.append_page(build_diff, Gtk::Label.new("Diff"))

      @checks = text_view(wrap: :word_char)
      tabs.append_page(scrolled(@checks), Gtk::Label.new("CI"))
      tabs.append_page(build_diagnostics, Gtk::Label.new("Diagnostics"))
      panel.pack_start(tabs, expand: true, fill: true, padding: 0)

      @detail_status = label("")
      @detail_status.wrap = true
      panel.pack_start(@detail_status, expand: false, fill: true, padding: 0)
      @export = button("_Export review bundle", "download") { export }
      @export.sensitive = false
      panel.pack_end(@export, expand: false, fill: false, padding: 0)
      panel
    end

    def build_diff
      changes = Gtk::Paned.new(:vertical)
      changes.position = 130
      @files = Gtk::ListBox.new
      @files.signal_connect("row-selected") { |_list, row| show_patch(row) }
      changes.pack1(scrolled(@files), resize: false, shrink: true)

      body = Gtk::Box.new(:vertical, 4)
      bar = Gtk::Box.new(:horizontal, 8)
      bar.border_width = 4
      @language = label("Language: —")
      bar.pack_start(@language, expand: false, fill: false, padding: 0)
      @review_hint = label("")
      @review_hint.ellipsize = :end
      @review_hint.style_context.add_class("dim-label")
      bar.pack_start(@review_hint, expand: true, fill: true, padding: 0)
      @review_button = button("_Review drafts", "comment-discussion") do
        @review_editor.review(@pr, threads: @review_threads) if @pr
      rescue SQLite3::Exception => error
        set_status("Could not open review drafts: #{error.message}")
      end
      @review_button.sensitive = false
      bar.pack_end(@review_button, expand: false, fill: false, padding: 0)
      body.pack_start(bar, expand: false, fill: true, padding: 0)

      @patch = text_view
      @patch.monospace = true
      @patch.cursor_visible = true
      @diff_renderer = DiffRenderer.new(@patch)
      @diff_renderer.configure(@preferences, dark: @dark)
      thread_editor = ThreadEditor.new(source: @demo_threads || @source, workers: @workers, demo: @demo,
                                       lookup: method(:current_review_thread), on_change: method(:thread_changed),
                                       preferences: @preferences)
      @review_editor = ReviewEditor.new(parent: @window, view: @patch, store: @reviews,
                                        live_source: @demo ? nil : @source, workers: @workers,
                                        thread_editor: thread_editor, on_change: method(:review_changed),
                                        preferences: @preferences)
      @patch.signal_connect("map") { show_patch(@files.selected_row) }
      @patch.signal_connect("event-after") do |_widget, event|
        click_patch(event) if event.type == Gdk::EventType::BUTTON_RELEASE
      end
      @patch.signal_connect("key-press-event") { |_widget, event| key_patch(event) }
      body.pack_start(scrolled(@patch), expand: true, fill: true, padding: 0)
      changes.pack2(body, resize: true, shrink: false)
      changes
    end

    def click_patch(event)
      return false unless event.button == Gdk::BUTTON_PRIMARY && !@patch.buffer.has_selection?

      window_type = @patch.get_window_type(event.window)
      _x, y = @patch.window_to_buffer_coords(window_type, event.x.to_i, event.y.to_i)
      iter, top = @patch.get_line_at_y(y)
      _line_y, height = @patch.get_line_yrange(iter)
      return false unless y.between?(top, top + height - 1)

      edit_patch_line(iter)
      false
    end

    def key_patch(event)
      return false unless [Gdk::Keyval::KEY_Return, Gdk::Keyval::KEY_KP_Enter].include?(event.keyval)

      iter = @patch.buffer.get_iter_at(mark: @patch.buffer.get_mark("insert"))
      edit_patch_line(iter)
    end

    def edit_patch_line(iter)
      anchor = @diff_renderer.anchor_at(iter.line)
      return false unless @pr && anchor

      bounds = @patch.get_iter_location(iter)
      x, y = @patch.buffer_to_window_coords(:widget, bounds.x, bounds.y)
      pin = Gdk::Rectangle.new(x, y, 20, bounds.height)
      locations = @diff_renderer.anchors_at(iter.line)
      threads = @review_threads.select { |thread| locations.include?(thread.anchor) }
      @review_editor.edit(@pr, anchor, pin, threads: threads)
      true
    rescue SQLite3::Exception => error
      set_status("Could not open the line comment: #{error.message}")
      false
    end

    def review_changed(message, refresh: false)
      if @demo && @pr
        refresh_demo_threads
        render_inbox if message
      end
      update_review_marks
      load_review_comments(@pr, fresh: true) if refresh && @pr && !@demo
      set_status(message) if message
    end

    def current_review_thread(root_id)
      @review_threads.find { |thread| thread.root.fetch("id") == root_id }
    end

    def thread_changed(pr, updated, message, refresh: false)
      return unless same_pr_revision?(@pr, pr)

      if @demo
        refresh_demo_threads
      elsif refresh
        load_review_comments(pr, fresh: true)
      else
        @detail_requests["review_comments"] += 1
        @review_threads = @review_threads.map do |thread|
          thread.root.fetch("id") == updated.root.fetch("id") ? updated : thread
        end
        @store.save_detail(pr, "review_comments", @review_threads.flat_map { |thread| [thread.root] + thread.comments.drop(1) })
      end
      update_review_marks
      set_status(message) if message
    rescue SQLite3::Exception => error
      set_status("Could not cache the updated thread: #{error.message}")
    end

    def refresh_demo_threads
      @review_threads = ReviewThreads.group(@demo_threads.comments(@pr))
    end

    def review_marks(path)
      drafts = @reviews.drafts(@pr)
      @review_button.label = "Review drafts (#{drafts.length})"
      markers = drafts.map(&:anchor) + @review_threads.filter_map(&:anchor)
      markers.select { |anchor| anchor.path == path }.to_set
    end

    def update_review_marks
      @diff_renderer.update_comments(review_marks(@review_path)) if @pr
    end

    def open_merge
      pr = @pr
      return unless pr

      MergeDialog.new(source: @merge_source, workers: @workers, demo: @demo).show(@window, pr) do |result, method|
        @merged_pulls.add(pr.values_at("repo", "number"))
        render_inbox
        message = if @demo
                    "Sample PR ##{pr.fetch('number')} merged locally using #{MergeReadiness::METHODS.fetch(method)}."
                  else
                    result["message"] || "PR ##{pr.fetch('number')} merged on GitHub."
                  end
        begin
          @store.remove_open_pull(pr)
          set_status(message)
        rescue SQLite3::Exception => error
          set_status("#{message} Could not update the local cache: #{error.message}")
        end
      end
    end

    def refresh
      return unless @refresh.sensitive?

      repos = GitHub.repositories(@repositories.text)
      @reviews.repositories = repos
      scope_changed = repos != @repo_names
      @repo_names = repos
      @repositories.text = repos.join(", ")
      @stale = @stale.slice(*repos)
      @inbox_refreshing = !repos.empty?
      invalidate_inbox_filters
      if scope_changed
        render_inbox
      else
        render_filter_status(@inbox_snapshot, inbox_filter_cache(@inbox_filter.active_id))
      end
      if repos.empty?
        set_status("Enter repositories to start your inbox.")
        return
      end

      @refresh.sensitive = @repositories.sensitive = false
      @repository_picker.sensitive = false if @repository_picker
      remaining = repos.length
      errors = {}
      set_status("Refreshing #{remaining} repositories…")
      repos.each do |repo|
        @workers.submit(-> { @source.pulls(repo) }) do |pulls, error|
          begin
            @store.save_inbox(repo, pulls.reject { |pr| merged_pull?(pr) }) unless error
          rescue SQLite3::Exception => database_error
            error = database_error
          end
          if error
            errors[repo] = error.message
            @stale[repo] = true
          else
            @stale.delete(repo)
          end
          remaining -= 1
          finish_refresh(errors) if remaining.zero?
        end
      end
    rescue ArgumentError, SQLite3::Exception => error
      set_status(error.message)
    end

    def finish_refresh(errors)
      @inbox_refreshing = false
      @refresh.sensitive = true
      @repository_picker.sensitive = true if @repository_picker
      @repositories.sensitive = true
      previous = @pr
      render_inbox
      load_inbox_filter
      if same_pr_revision?(@pr, previous)
        load_checks(@pr, fresh: true)
        load_review_comments(@pr, fresh: true) unless @demo
      end
      if errors.empty?
        set_status("Refreshed #{@repo_names.length} repositories.")
      else
        repo, error = errors.first
        set_status("#{errors.length} repositories could not refresh. Showing available cache. #{repo}: #{error}")
      end
    end

    def invalidate_inbox_filters
      @filter_ticket += 1
      @filter_runs.clear
      @filter_cache.clear
    end

    def load_inbox_filter
      mode = @inbox_filter.active_id
      return if @demo || mode == "all" || @inbox_refreshing || @filter_runs.key?(mode)
      return unless @source.review_authenticated?

      rows = inbox_rows
      return if rows.empty?

      ticket = @filter_ticket
      checked_at = Time.now.utc.iso8601(6)
      @filter_runs[mode] = :pending
      render_filter_status(rows, cached_inbox_filter(mode))
      input = mode == "my_review" ? rows.reject { |pr| @stale[pr["repo"]] } : rows
      @workers.submit(-> { @source.inbox_filter(mode, input) }) do |result, error|
        next unless ticket == @filter_ticket

        finish_inbox_filter(mode, rows.size, checked_at, result, error)
      end
    end

    def finish_inbox_filter(mode, total, checked_at, result, error)
      issues = error ? [error.message] : result.issues.dup
      if result && !result.matches.empty?
        @store.save_inbox_filter_status(mode, result.matches, checked_at: checked_at)
        @filter_cache.delete(mode)
      end
    rescue SQLite3::Exception => cache_error
      issues << "Could not save filter status: #{cache_error.message}"
      entries = result.matches.transform_values { |match| InboxFilters::Cached.new(match, checked_at) }
      @filter_cache[mode] = cached_inbox_filter(mode).merge(entries)
    ensure
      missing = total - (result&.matches&.size || 0)
      @filter_runs[mode] = FilterRun.new(missing, issues, checked_at)
      render_inbox if @inbox_filter.active_id == mode
    end

    def cached_inbox_filter(mode)
      @filter_cache[mode] ||= @store.inbox_filter_status(@repo_names, mode)
    rescue SQLite3::Exception => error
      set_status("Could not read cached filter status: #{error.message}")
      {}
    end

    def demo_filter(mode, rows)
      reviewed = if mode == "my_review"
                   rows.filter_map { |pr| InboxFilters.key(pr) unless @reviews.submitted(pr).empty? }.to_set
                 else
                   []
                 end
      @source.inbox_filter(mode, rows, reviewed: reviewed)
    end

    def render_filter_status(rows, cache)
      mode = @inbox_filter.active_id
      if mode == "all"
        @filter_status.hide
        return
      end

      message = if @repo_names.empty?
                  "Choose repositories for the inbox."
                elsif !@demo && !@source.review_authenticated?
                  "Sign in with GitHub to use inbox filters."
                elsif @demo
                  filter_count
                else
                  filter_summary(mode, rows, cache)
                end
      @filter_status.text = message
      @filter_status.show
    end

    def filter_count
      count = @inbox.size
      count.zero? ? "No matching PRs." : "#{count} matching #{count == 1 ? 'PR' : 'PRs'}."
    end

    def filter_summary(mode, rows, cache)
      entries = rows.filter_map { |pr| cache[InboxFilters.key(pr)] }
      run = @filter_runs[mode]
      updating = @inbox_refreshing || run == :pending
      return "Updating inbox filter status…" if updating && entries.empty?

      messages = [filter_count]
      if !entries.empty? && (updating || (run && entries.any? { |entry| entry.checked_at < run.checked_at }))
        oldest = Timestamp.display(entries.map(&:checked_at).min, @preferences["time_format"])
        messages << "Showing cached results. Oldest check #{oldest}."
      end
      if updating
        messages << "Updating…"
      elsif run
        missing = run.missing
        messages << "Could not refresh status for #{missing} #{missing == 1 ? 'PR' : 'PRs'}." if missing.positive?
        messages.concat(run.issues)
      end
      messages.join(" ")
    end

    def render_inbox
      terms = @search.text.downcase.split
      filter = @inbox_filter.active_id
      rows = @inbox_snapshot = inbox_rows
      cache = inbox_filter_cache(filter)
      demo_matches = demo_filter(filter, rows) if filter != "all" && @demo
      visible = []
      rows.each do |pr|
        if filter != "all"
          revision = InboxFilters.key(pr)
          next unless @demo ? demo_matches[revision] : cache[revision]&.match
        end

        unless terms.empty?
          searchable = pr.values_at("repo", "title", "author", "number").join(" ").downcase
          next unless terms.all? { |term| searchable.include?(term) }
        end

        visible << pr
      end
      @inbox.replace(visible, stale: @stale, format: @preferences["time_format"])
      sync_inbox_selection(@inbox.selected_pr)
      render_filter_status(rows, cache)
    end

    def inbox_filter_cache(mode)
      mode != "all" && !@demo && @source.review_authenticated? ? cached_inbox_filter(mode) : {}
    end

    def same_pr_revision?(left, right)
      left && right && InboxFilters.key(left) == InboxFilters.key(right)
    end

    def sync_inbox_selection(pr)
      return if @pr == pr
      return select_pr(pr) unless same_pr_revision?(@pr, pr)

      overview_changed = @pr.values_at("title", "body", "author", "draft", "updated_at") !=
                         pr.values_at("title", "body", "author", "draft", "updated_at")
      @pr = pr
      if overview_changed
        @headline.text = pr.fetch("title")
        render_overview
      end
    end

    def inbox_rows
      @repo_names.flat_map do |repo|
        snapshot = @store.inbox(repo)
        snapshot ? snapshot.first : []
      end.reject { |pr| merged_pull?(pr) }.sort_by { |pr| pr.fetch("updated_at") }.reverse
    end

    def merged_pull?(pr)
      @merged_pulls.include?(pr.values_at("repo", "number"))
    end

    def select_pr(pr)
      @selection += 1
      @review_editor.dismiss
      @review_path = nil
      @review_threads = []
      @review_button.sensitive = !!pr
      @review_button.label = pr ? "Review drafts (#{@reviews.drafts(pr).length})" : "Review drafts"
      @pr = pr
      refresh_demo_threads if @demo && pr
      @diff = @check_rows = nil
      @local_findings = @ci_findings = []
      @local_diagnostics_status = "Waiting for changed files…"
      @diagnostic_status.text = ""
      @annotations_pending = false
      update_check_picker([])
      render_diagnostics
      @detail_messages = {}
      @headline.text = pr ? pr.fetch("title") : "Select a pull request"
      @open.sensitive = !!pr && !@demo
      @merge_button.sensitive = !!pr if @merge_button
      @export.sensitive = false
      render_overview
      @checks.buffer.text = pr ? "Loading CI…" : ""
      @files.children.each { |row| @files.remove(row) }
      @diff_renderer.clear(pr ? "Loading files…" : "")
      @language.text = "Language: —"
      @review_hint.text = ""
      @detail_status.text = ""
      return unless pr

      load_detail(pr, "files", "Diff")
      load_checks(pr)
      load_review_comments(pr) unless @demo
    end

    def load_checks(pr, fresh: false)
      work = if fresh && !@demo
               -> { @source.checks(pr, fresh: true) }
             else
               -> { @source.checks(pr) }
             end
      load_detail(pr, "checks", "CI", work)
    end

    def load_review_comments(pr, fresh: false)
      load_detail(pr, "review_comments", "Review comments", -> { @source.review_comments(pr, fresh: fresh) })
    end

    def load_detail(pr, kind, label_text, work = -> { @source.public_send(kind, pr) })
      selection = @selection
      request = @detail_requests[kind] += 1
      cached = @store.detail(pr, kind)
      if cached
        display_detail(kind, cached.first)
        detail_message(kind, "#{label_text} cached · #{cached.last}")
      end

      @workers.submit(work) do |payload, error|
        next unless @selection == selection && @detail_requests[kind] == request

        if error
          display_error(kind, error.message) unless cached
          prefix = cached ? "#{label_text} cached · #{cached.last}. Refresh failed" : "#{label_text} unavailable"
          detail_message(kind, "#{prefix}: #{error.message}")
        else
          display_detail(kind, payload)
          begin
            @store.save_detail(pr, kind, payload)
            detail_message(kind, nil)
          rescue SQLite3::Exception => database_error
            detail_message(kind, "#{label_text} could not be cached: #{database_error.message}")
          end
        end
      end
    rescue SQLite3::Exception => error
      display_error(kind, error.message)
    end

    def display_detail(kind, payload)
      case kind
      when "files"
        show_files(payload)
      when "review_comments"
        @review_threads = ReviewThreads.group(payload)
        update_review_marks
      else
        @check_rows = payload
        update_check_picker(payload)
        @checks.buffer.text = if payload.empty?
          "No CI checks or commit statuses reported."
        else
          payload.map { |check| "#{check.fetch('state').tr('_', ' ')}  ·  #{check.fetch('name')}" }.join("\n")
        end
      end
    end

    def display_error(kind, message)
      return if kind == "review_comments"

      view = kind == "files" ? @patch : @checks
      view.buffer.text = message
      return unless kind == "files"

      @local_diagnostics_status = "Changed files are unavailable."
      render_diagnostics
    end

    def detail_message(kind, message)
      @detail_messages[kind] = message
      @detail_status.text = @detail_messages.values.compact.join("\n")
    end

    def render_overview
      return @summary.render([]) unless @pr

      kind = @pr.fetch("draft") ? "Draft" : "Open"
      heading = "#{@pr.fetch('repo')} ##{@pr.fetch('number')} · #{kind}"
      date = Timestamp.display(@pr["updated_at"], @preferences["time_format"])
      metadata = [@pr["author"], ("Updated #{date}" if date)].compact.join(" · ")
      @summary.render([["#{heading}\n#{metadata}", nil], [nil, @pr["body"]]])
    end

    def show_files(diff)
      return if @diff == diff

      selected_path = @diff&.fetch("files")&.at(@files.selected_row.index)&.fetch("filename") if @files.selected_row
      @files.children.each { |row| @files.remove(row) }
      @diff = diff
      rows = diff.fetch("files")
      load_local_findings(diff)
      @diff_renderer.clear(rows.empty? ? "No changed files." : "Select a file to view the patch.")
      rows.each do |file|
        summary = "#{file.fetch('filename')}    +#{file.fetch('additions')}  −#{file.fetch('deletions')}"
        file_label = label(summary)
        file_label.tooltip_text = file.fetch("filename")
        file_label.ellipsize = :middle
        @files.add(file_label)
      end
      @files.show_all
      selected = rows.index { |file| file.fetch("filename") == selected_path } || 0
      @files.select_row(@files.get_row_at_index(selected)) unless rows.empty?
      @export.sensitive = true
    end

    def show_patch(row)
      return unless row && @diff && @patch.mapped?

      file = @diff.fetch("files").fetch(row.index)
      path = file.fetch("filename")
      @review_editor.dismiss unless path == @review_path
      @review_path = path
      @diff_renderer.show(file, complete: @diff.fetch("complete"), commented: review_marks(path))
      @language.text = "Language: #{@diff_renderer.language}"
      @review_hint.text = file["patch"] ? "Click a line to comment" : ""
    end

    def show_settings
      SettingsDialog.new(@window, @preferences).show do |values|
        @preferences.save(values)
        @dark = @app_theme.apply(@preferences["theme"])
        @diff_renderer.configure(@preferences, dark: @dark)
        show_patch(@files.selected_row)
        render_inbox
        render_overview
        set_status("Settings saved.")
      rescue SystemCallError, IOError => error
        set_status("Could not save settings: #{error.message}")
      end
    end

    def build_diagnostics
      panel = Gtk::Box.new(:vertical, 8)
      controls = Gtk::Box.new(:horizontal, 8)
      @check_picker = Gtk::ComboBoxText.new
      @check_picker.signal_connect("changed") do
        next if @updating_check_picker

        @ci_findings = []
        @diagnostic_status.text = ""
        render_diagnostics
        update_annotation_button
      end
      @load_annotations = button("_Load CI annotations", "workflow") { load_annotations }
      @load_annotations.sensitive = false
      controls.pack_start(@check_picker, expand: true, fill: true, padding: 0)
      controls.pack_start(@load_annotations, expand: false, fill: false, padding: 0)
      panel.pack_start(controls, expand: false, fill: true, padding: 0)
      @diagnostic_status = label("")
      @diagnostic_status.wrap = true
      panel.pack_start(@diagnostic_status, expand: false, fill: true, padding: 0)
      @diagnostics_view = text_view(wrap: :word_char)
      @diagnostics_view.buffer.text = "Select a pull request to see diagnostics."
      panel.pack_start(scrolled(@diagnostics_view), expand: true, fill: true, padding: 0)
      panel
    end

    def update_check_picker(checks)
      selected = @check_picker.active_id
      available = checks.select { |check| check["id"] && check.fetch("annotations_count", 0).positive? }
      ids = available.map { |check| check.fetch("id").to_s }
      @updating_check_picker = true
      @check_picker.remove_all
      available.each do |check|
        @check_picker.append(check.fetch("id").to_s, check.fetch("name"))
      end
      if ids.empty?
        @check_picker.append_text("No CI checks with annotations")
      end
      @check_picker.active = ids.index(selected) || 0
      @check_picker.sensitive = !ids.empty? && !@annotations_pending
      if @check_picker.active_id != selected
        @ci_findings = []
        @diagnostic_status.text = ""
        render_diagnostics
      end
      @updating_check_picker = false
      update_annotation_button
    end

    def update_annotation_button
      @load_annotations.sensitive = !!@check_picker.active_id && !@annotations_pending
    end

    def load_local_findings(diff)
      selection = @selection
      @local_findings = []
      @local_diagnostics_status = "Checking available patches…"
      render_diagnostics
      @workers.submit(-> { Diagnostics.local(diff.fetch("files")) }) do |findings, error|
        next unless @selection == selection && @diff.equal?(diff)

        @local_findings = findings || []
        @local_diagnostics_status = error ? "Local checks failed: #{error.message}" : "No local findings in the available patches."
        render_diagnostics
      end
    end

    def load_annotations
      pr = @pr
      id = @check_picker.active_id
      return unless pr && id && !@annotations_pending

      selection = @selection
      kind = "annotations:#{id}"
      cached = @store.detail(pr, kind)
      @ci_findings = cached ? cached.first : []
      @annotations_pending = true
      @check_picker.sensitive = false
      update_annotation_button
      @diagnostic_status.text = cached ? "Showing cached annotations while refreshing…" : "Loading CI annotations…"
      render_diagnostics
      @workers.submit(-> { @source.annotations(pr, id) }) do |findings, error|
        next unless @selection == selection

        @annotations_pending = false
        @check_picker.sensitive = !!@check_picker.active_id
        update_annotation_button
        next unless @check_picker.active_id == id

        if error
          @diagnostic_status.text = "Could not refresh CI annotations: #{error.message}"
        else
          @ci_findings = findings
          @diagnostic_status.text = findings.empty? ? "This check returned no annotations." : ""
          begin
            @store.save_detail(pr, kind, findings)
          rescue SQLite3::Exception => database_error
            @diagnostic_status.text = "Could not cache annotations: #{database_error.message}"
          end
        end
        render_diagnostics
      end
    rescue SQLite3::Exception => error
      @diagnostic_status.text = "Could not read cached annotations: #{error.message}"
    end

    def render_diagnostics
      unless @pr
        @diagnostics_view.buffer.text = "Select a pull request to see diagnostics."
        return
      end

      local = @local_findings.map { |finding| format_finding(finding) }.join("\n\n")
      ci = @ci_findings.map { |finding| format_finding(finding) }.join("\n\n")
      annotation_hint = if @check_picker.active_id
                          "Choose a check and load its annotations."
                        else
                          "No CI annotations are available to load."
                        end
      @diagnostics_view.buffer.text = [
        "Local patch checks", local.empty? ? @local_diagnostics_status : local,
        "GitHub CI annotations", ci.empty? ? annotation_hint : ci
      ].join("\n\n")
    end

    def format_finding(finding)
      line = finding.fetch("start_line")
      last = finding["end_line"]
      location = last && last != line ? "#{line}–#{last}" : line.to_s
      heading = [finding.fetch("level").capitalize, "#{finding.fetch('path')}:#{location}", finding["title"]].compact.join(" · ")
      "#{heading}\n#{finding.fetch('message')}"
    end

    def export
      return unless @pr && @diff

      pr, diff, checks = @pr, @diff, @check_rows
      dialog = Gtk::FileChooserDialog.new(
        title: "Export review bundle", parent: @window, action: :select_folder,
        buttons: [["_Cancel", :cancel], ["_Export", :accept]]
      )
      dialog.modal = true
      ActionIcons.apply(dialog.get_widget_for_response(:cancel), "x")
      ActionIcons.apply(dialog.get_widget_for_response(:accept), "download")
      dialog.set_current_folder(Dir.home)

      limit = Gtk::SpinButton.new(1, 8192, 1)
      limit.value = @preferences["export_kib"]
      options = Gtk::Box.new(:horizontal, 8)
      caption = label("Maximum size per JSON file (KiB)")
      caption.mnemonic_widget = limit
      options.pack_start(caption, expand: false, fill: false, padding: 0)
      options.pack_start(limit, expand: false, fill: false, padding: 0)
      dialog.extra_widget = options

      dialog.signal_connect("response") do |chooser, response|
        if Gtk::ResponseType::ACCEPT == response && chooser.filename
          write_bundle(chooser.filename, pr, diff, checks, limit.value_as_int * 1024)
        end
        chooser.destroy
      end
      dialog.show_all
    end

    def write_bundle(parent, pr, diff, checks, max_bytes)
      @workers.submit(-> { Export.write(parent: parent, pr: pr, diff: diff, checks: checks, max_bytes: max_bytes) }) do |path, error|
        set_status(error ? error.message : "Exported review bundle to #{path}")
      end
    end

    def set_status(message)
      @status.text = message
    end

    def button(title, icon, &callback)
      ActionIcons.button(title, icon, mnemonic: true, &callback)
    end

    def label(text)
      widget = Gtk::Label.new(text)
      widget.xalign = 0
      widget
    end

    def scrolled(widget)
      container = Gtk::ScrolledWindow.new
      container.add(widget)
      container
    end

    def text_view(wrap: :none)
      widget = Gtk::TextView.new
      widget.editable = false
      widget.cursor_visible = false
      widget.wrap_mode = wrap
      widget.left_margin = widget.right_margin = 8
      widget.top_margin = 8
      widget
    end
  end
end
