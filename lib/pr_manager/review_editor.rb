# frozen_string_literal: true

require_relative "action_icons"
require_relative "markdown_view"
require_relative "review_store"

module PRManager
  class ReviewEditor
    def initialize(parent:, view:, store:, live_source:, workers:, thread_editor:, on_change:, preferences:)
      @parent = parent
      @view = view
      @store = store
      @live_source = live_source
      @workers = workers
      @thread_editor = thread_editor
      @demo = live_source.nil?
      @on_change = on_change
      @preferences = preferences
    end

    def dismiss
      @popover&.destroy
      @popover = nil
    end

    def edit(pr, anchor, rectangle, threads:)
      dismiss
      draft = @store.drafts(pr).find { |comment| comment.anchor == anchor }
      popover = Gtk::Popover.new(@view)
      @popover = popover
      popover.pointing_to = rectangle
      popover.position = :bottom
      box = Gtk::Box.new(:vertical, 8)
      box.border_width = 12
      box.width_request = 390
      box.add(label(anchor.label))
      unless threads.empty?
        title = @demo ? "Demo review comments" : "GitHub review comments"
        sections = [[title, nil]] + threads.flat_map { |thread| [[thread.location, nil]] + thread.sections(@preferences["time_format"]) }
        box.add(markdown_area(sections, height: 125))
        box.add(thread_picker(@parent, pr, threads))
      end
      area, field = text_area(draft&.body.to_s, editable: true, height: 90)
      box.add(area)
      warning = label("")
      box.add(warning)
      actions = Gtk::Box.new(:horizontal, 8)
      if draft
        actions.add(ActionIcons.button("Delete draft", "trash") do
          @store.delete(pr, anchor)
          finish_draft(popover)
        rescue SQLite3::Exception => error
          warning.text = error.message
        end)
      end
      actions.add(ActionIcons.button("Cancel", "x") { popover.destroy })
      actions.add(ActionIcons.button("Save draft", "check") do
        @store.save(pr, anchor, field.buffer.text)
        finish_draft(popover)
      rescue SQLite3::Exception, ArgumentError => error
        warning.text = error.message
      end)
      box.add(actions)
      popover.add(box)
      popover.signal_connect("destroy") { @popover = nil if @popover == popover }
      popover.show_all
      popover.popup
      field.grab_focus
    end

    def review(pr, threads:)
      dismiss
      drafts = @store.drafts(pr)
      submitted = @store.submitted(pr)
      dialog = Gtk::Dialog.new(title: @demo ? "Demo review" : "GitHub review", parent: @parent, flags: :modal)
      dialog.set_default_size(600, 450)
      ActionIcons.dialog_button(dialog, "_Close", :close, "x")
      attempt = @store.live_attempt(pr) unless @demo
      can_submit = !drafts.empty? && !attempt && (@demo || @live_source.review_authenticated?)
      if can_submit
        ActionIcons.dialog_button(dialog, @demo ? "_Submit demo review" : "_Submit to GitHub", :accept, "paper-airplane")
      end

      box = dialog.content_area
      box.border_width = 12
      box.spacing = 8
      box.add(label("#{pr.fetch('repo')} ##{pr.fetch('number')}"))
      pane = markdown_area(review_sections(pr, drafts, submitted, threads), height: 170)
      box.pack_start(pane, expand: true, fill: true, padding: 0)
      box.add(thread_picker(dialog, pr, threads)) unless threads.empty?
      if can_submit
        event = Gtk::ComboBoxText.new
        ReviewStore::EVENTS.each { |id, title| event.append(id, title) }
        event.active_id = "comment"
        box.add(label("Review type"))
        box.add(event)
        box.add(label(@demo ? "Review summary (optional)" : "Review summary (required for Comment and Request changes)"))
        summary_area, summary = text_area("", editable: true, height: 72)
        box.add(summary_area)
        box.add(label(@demo ? "Demo reviews are saved locally." : "Submitting publishes this review and its inline comments on GitHub."))
      elsif attempt
        add_recovery(box, dialog, pr, threads)
      elsif !@demo && !@live_source.review_authenticated?
        box.add(label("Sign in with GitHub to submit a review."))
      end
      warning = label("")
      box.add(warning)
      submitting = false
      dialog.signal_connect("delete-event") { submitting }
      dialog.signal_connect("response") do |widget, response|
        next if submitting

        if !can_submit || Gtk::ResponseType::ACCEPT != response
          widget.destroy
        elsif @demo
          @store.submit_demo(pr, event: event.active_id, summary: summary.buffer.text, expected: drafts)
          @on_change.call("Demo review submitted.")
          widget.destroy
        else
          submitting = true
          submit_live(widget, pr, drafts, event.active_id, summary.buffer.text, warning) { submitting = false }
        end
      rescue ArgumentError, SQLite3::Exception => error
        warning.text = error.message
      end
      dialog.show_all
    end

    private

    def review_sections(pr, drafts, submitted, threads)
      sections = [["Pending drafts (#{drafts.length})", nil]] + drafts.map { |draft| [draft.anchor.label, draft.body] }
      unless submitted.empty?
        sections << ["Submitted in demo (#{submitted.length})", nil]
        sections.concat(submitted.flat_map { |review| submitted_sections(review) })
      end
      older = @store.older_drafts(pr)
      unless older.empty?
        sections << ["Drafts from earlier revisions (#{older.length})", nil]
        sections.concat(older.map do |head, base, path, side, line, body|
          anchor = ReviewStore::Anchor.new(path, side, line)
          ["#{anchor.label} · head #{head[0, 8]} · base #{base[0, 8]}", body]
        end)
      end
      unless threads.empty?
        sections << ["#{@demo ? 'Demo' : 'GitHub'} review threads (#{threads.length})", nil]
        sections.concat(threads.flat_map { |thread| [[thread.caption, nil]] + thread.sections(@preferences["time_format"]) })
      end
      sections
    end

    def submitted_sections(review)
      title = ReviewStore::EVENTS.fetch(review.fetch("event"))
      date = Timestamp.display(review["submitted_at"], @preferences["time_format"])
      comments = review.fetch("comments").map do |comment|
        anchor = ReviewStore::Anchor.new(*comment.values_at("path", "side", "line"))
        [anchor.label, comment.fetch("body")]
      end
      [[[title, date].compact.join(" · "), review.fetch("summary")]] + comments
    end

    def thread_picker(parent, pr, threads)
      row = Gtk::Box.new(:horizontal, 8)
      chooser = Gtk::ComboBoxText.new
      threads.each { |thread| chooser.append_text(thread.caption) }
      chooser.active = 0
      chooser.hexpand = true
      row.pack_start(chooser, expand: true, fill: true, padding: 0)
      row.add(ActionIcons.button("Open thread", "comment-discussion") do
        selected = threads[chooser.active]
        @thread_editor.show(parent, pr, selected) if selected
      end)
      row
    end

    def submit_live(dialog, pr, drafts, event, summary, warning, &finished)
      token = @store.begin_live(pr, expected: drafts)
      dialog.set_response_sensitive(Gtk::ResponseType::ACCEPT, false)
      warning.text = "Submitting review to GitHub…"
      @workers.submit(-> { @live_source.submit_review(pr, event: event, summary: summary, drafts: drafts) }) do |review, error|
        if error.is_a?(GitHub::Error) && !error.is_a?(GitHub::SubmissionUncertain)
          @store.release_live(pr, token)
          warning.text = error.message
          dialog.set_response_sensitive(Gtk::ResponseType::ACCEPT, true)
        elsif error
          @store.mark_live_uncertain(pr, token)
          warning.text = "#{error.message} Your drafts are saved. Reopen this dialog to check the PR before retrying."
        else
          @store.confirm_live(pr, token, sent: drafts)
          @on_change.call("GitHub review ##{review.fetch('id')} submitted.", refresh: true)
          dialog.destroy
        end
      rescue SQLite3::Exception, ArgumentError => database_error
        warning.text = "Could not record the outcome locally. Check the PR on GitHub: #{database_error.message}"
      ensure
        finished.call
      end
    rescue SQLite3::Exception, ArgumentError => error
      warning.text = error.message
      finished.call
    end

    def add_recovery(box, dialog, pr, threads)
      box.add(label("A previous submission has no confirmed local outcome. Check the PR on GitHub before sending those drafts again."))
      box.add(ActionIcons.button("Open PR on GitHub", "link-external") do
        Gio::AppInfo.launch_default_for_uri("https://github.com/#{pr.fetch('repo')}/pull/#{pr.fetch('number')}", nil)
      end)
      token = @store.recoverable_live_attempt(pr)
      return unless token

      box.add(ActionIcons.button("I checked GitHub. Allow retry", "sync") do
        @store.release_live(pr, token)
        dialog.destroy
        review(pr, threads: threads)
      end)
    end

    def finish_draft(popover)
      popover.destroy
      @on_change.call(nil)
    end

    def label(text)
      widget = Gtk::Label.new(text)
      widget.xalign = 0
      widget.wrap = true
      widget
    end

    def text_area(text, editable:, height:)
      field = Gtk::TextView.new
      field.wrap_mode = :word_char
      field.editable = editable
      field.cursor_visible = editable
      field.left_margin = field.right_margin = 8
      field.top_margin = 6
      field.buffer.text = text
      [scroll_text(field, height), field]
    end

    def markdown_area(sections, height:)
      field = MarkdownView.new
      field.render(sections)
      scroll_text(field.widget, height)
    end

    def scroll_text(field, height)
      scroll = Gtk::ScrolledWindow.new
      scroll.shadow_type = :in
      scroll.set_size_request(-1, height)
      scroll.add(field)
      scroll
    end
  end
end
