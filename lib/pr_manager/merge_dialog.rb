# frozen_string_literal: true

require_relative "action_icons"

module PRManager
  class MergeDialog
    def initialize(source:, workers:, demo:)
      @source = source
      @workers = workers
      @demo = demo
    end

    def show(parent, pr, &merged)
      dialog = Gtk::Dialog.new(title: @demo ? "Demo merge" : "Merge pull request", parent: parent, flags: :modal)
      dialog.destroy_with_parent = true
      dialog.set_default_size(480, -1)
      ActionIcons.dialog_button(dialog, "_Close", :close, "x")
      ActionIcons.dialog_button(dialog, @demo ? "_Merge locally" : "_Merge on GitHub", :accept, "git-merge")
      accept = dialog.get_widget_for_response(:accept)
      accept.sensitive = false
      box = dialog.content_area
      box.border_width = 14
      box.spacing = 10
      box.add(label("#{pr.fetch('repo')} ##{pr.fetch('number')}\n#{pr.fetch('title')}"))
      details = label("")
      box.add(details)
      box.add(label("Merge method"))
      picker = Gtk::ComboBoxText.new
      picker.sensitive = false
      box.add(picker)
      actions = Gtk::Box.new(:horizontal, 8)
      reload_button = ActionIcons.button("Refresh status", "sync")
      actions.add(reload_button)
      unless @demo
        github = ActionIcons.button("Open on GitHub", "link-external")
        github.signal_connect("clicked") do
          Gio::AppInfo.launch_default_for_uri("https://github.com/#{pr.fetch('repo')}/pull/#{pr.fetch('number')}", nil)
        rescue GLib::Error => error
          details.text = error.message
        end
        actions.add(github)
      end
      box.add(actions)
      notice = @demo ? "This merge affects sample data only." : "GitHub applies the current branch rules when merging."
      status = label(notice)
      box.add(status)

      closed = busy = merging = false
      readiness = nil
      update = lambda do
        picker.sensitive = !busy && readiness&.ready? == true
        accept.sensitive = picker.sensitive? && !picker.active_id.nil?
        reload_button.sensitive = !busy
      end
      load_status = lambda do
        status.text = notice
        busy = true
        readiness = nil
        picker.remove_all
        details.text = "Checking CI, approvals, and mergeability…"
        update.call
        perform(-> { @source.merge_readiness(pr) }) do |result, error|
          next if closed

          busy = false
          readiness = result
          details.text = error ? error.message : describe(result, pr)
          result&.methods&.each { |method| picker.append(method, MergeReadiness::METHODS.fetch(method)) }
          update.call
        end
      end
      picker.signal_connect("changed") { update.call }
      reload_button.signal_connect("clicked") { load_status.call }
      dialog.signal_connect("destroy") { closed = true }
      dialog.signal_connect("delete-event") { merging }
      dialog.signal_connect("response") do |widget, response|
        next if merging

        if Gtk::ResponseType::ACCEPT != response
          widget.destroy
          next
        end
        next unless accept.sensitive?

        method = picker.active_id
        busy = merging = true
        status.text = @demo ? "Saving sample merge…" : "Rechecking requirements and merging on GitHub…"
        update.call
        perform(-> { @source.merge_pull(pr, method: method) }) do |result, error|
          next if closed

          busy = merging = false
          if error
            readiness = nil
            status.text = "#{error.message} Refresh status before trying again."
            update.call
          else
            widget.destroy
            merged.call(result, method)
          end
        end
      end
      dialog.show_all
      load_status.call
    end

    private

    def describe(readiness, pr)
      pull = readiness.pull
      "#{pull['headRefName']} → #{pull['baseRefName']}\nHead #{pr.fetch('head_sha')[0, 12]}\n\n" \
        "CI (all checks): #{readiness.ci}\nApprovals: #{readiness.approvals}\nMerge status: #{readiness.status}"
    end

    def label(text)
      widget = Gtk::Label.new(text)
      widget.xalign = 0
      widget.wrap = true
      widget
    end

    def perform(work, &deliver)
      return @workers.submit(work, &deliver) unless @demo

      result, error = begin
        [work.call, nil]
      rescue ArgumentError, SQLite3::Exception => failure
        [nil, failure]
      end
      deliver.call(result, error)
    end
  end
end
