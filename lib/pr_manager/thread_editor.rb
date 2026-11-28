# frozen_string_literal: true

require_relative "action_icons"
require_relative "markdown_view"

module PRManager
  class ThreadEditor
    def initialize(source:, workers:, demo:, lookup:, on_change:, preferences:)
      @source = source
      @workers = workers
      @demo = demo
      @lookup = lookup
      @on_change = on_change
      @preferences = preferences
    end

    def show(parent, pr, thread)
      thread = @lookup.call(thread.root.fetch("id")) || thread
      dialog = Gtk::Dialog.new(title: @demo ? "Demo thread" : "GitHub review thread", parent: parent, flags: :modal)
      dialog.set_default_size(540, 380)
      ActionIcons.dialog_button(dialog, "_Close", :close, "x")
      box = dialog.content_area
      box.border_width = 12
      box.spacing = 8

      location = label("")
      box.add(location)
      conversation = MarkdownView.new
      scroll = scroll_area(conversation.widget, 130)
      box.pack_start(scroll, expand: true, fill: true, padding: 0)
      input, reply = editor(height: 80)
      box.add(label("Reply"))
      box.add(input)
      status = label("")
      box.add(status)
      actions = Gtk::Box.new(:horizontal, 8)
      send = ActionIcons.button(@demo ? "Save reply" : "Post reply", "reply")
      toggle = Gtk::Button.new
      actions.add(send)
      actions.add(toggle)
      box.add(actions)

      working = false
      uncertain_reply = false
      controls = lambda do
        can_reply = @source.review_authenticated? && thread.root["can_reply"] != false && !thread.root["in_reply_to_id"]
        reply.sensitive = can_reply
        reply.editable = can_reply && !working && !uncertain_reply
        send.sensitive = reply.editable? && !reply.buffer.text.strip.empty?
        resolved = thread.root["resolved"] == true
        caption = resolved ? "Reopen thread" : "Resolve thread"
        unless toggle.label == caption
          toggle.label = caption
          ActionIcons.apply(toggle, resolved ? "issue-reopened" : "check-circle")
        end
        allowed = resolved ? thread.root["can_reopen"] : thread.root["can_resolve"]
        toggle.sensitive = !!allowed && @source.review_authenticated? && !working
      end
      rendered_comments = nil
      render = lambda do
        location.text = "#{thread.location} · #{thread.status}"
        if rendered_comments != thread.comments
          conversation.render(thread.sections(@preferences["time_format"]))
          rendered_comments = thread.comments
        end
        controls.call
      end
      reply.buffer.signal_connect("changed") { controls.call }
      dialog.signal_connect("delete-event") { working }
      dialog.signal_connect("response") { dialog.destroy unless working }
      status.text = if !@source.review_authenticated?
                      "Sign in with GitHub to reply or change thread status."
                    elsif thread.root["thread_status_error"]
                      "Could not load status from GitHub: #{thread.root.fetch('thread_status_error')}"
                    elsif !@demo && !thread.root.key?("resolved")
                      "GitHub did not provide resolution status for this thread."
                    elsif !@demo && !thread.root[thread.root["resolved"] ? "can_reopen" : "can_resolve"]
                      "GitHub does not allow this account to change this thread’s status."
                    else
                      ""
                    end

      send.signal_connect("clicked") do
        next if working || !send.sensitive?

        body = reply.buffer.text
        working = true
        status.text = @demo ? "Saving reply…" : "Posting reply…"
        render.call
        perform(-> { @source.reply_to_thread(pr, thread, body) }) do |result, error|
          working = false
          if error
            uncertain_reply = error.is_a?(GitHub::SubmissionUncertain)
            status.text = uncertain_reply ? "#{error.message} Close this thread and check for the reply before retrying." : error.message
            @on_change.call(pr, thread, nil, refresh: true) if uncertain_reply
          else
            thread = thread.with(comments: thread.comments + [result])
            reply.buffer.text = ""
            status.text = @demo ? "Reply saved locally." : "Reply posted."
            @on_change.call(pr, thread, status.text)
          end
          render.call
        end
      end
      toggle.signal_connect("clicked") do
        next if working || !toggle.sensitive?

        resolved = thread.root["resolved"] != true
        working = true
        status.text = resolved ? "Resolving thread…" : "Reopening thread…"
        render.call
        perform(-> { @source.set_thread_resolved(pr, thread, resolved: resolved) }) do |result, error|
          working = false
          if error
            status.text = error.message
            @on_change.call(pr, thread, nil, refresh: true) if error.is_a?(GitHub::SubmissionUncertain)
          else
            thread = thread.with(root: thread.root.merge(result))
            status.text = resolved ? "Thread resolved." : "Thread reopened."
            @on_change.call(pr, thread, status.text)
          end
          render.call
        end
      end
      render.call
      dialog.show_all
    end

    private

    def perform(work, &result)
      if @demo
        begin
          value = work.call
        rescue ArgumentError, SQLite3::Exception => error
          result.call(nil, error)
          return
        end
        result.call(value, nil)
      else
        @workers.submit(work, &result)
      end
    end

    def label(text)
      widget = Gtk::Label.new(text)
      widget.xalign = 0
      widget.wrap = true
      widget
    end

    def editor(height:)
      field = Gtk::TextView.new
      field.wrap_mode = :word_char
      field.left_margin = field.right_margin = 8
      field.top_margin = 6
      [scroll_area(field, height), field]
    end

    def scroll_area(field, height)
      scroll = Gtk::ScrolledWindow.new
      scroll.shadow_type = :in
      scroll.set_size_request(-1, height)
      scroll.add(field)
      scroll
    end
  end
end
