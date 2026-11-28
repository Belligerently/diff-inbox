# frozen_string_literal: true

require_relative "action_icons"

module PRManager
  class SignInDialog
    def initialize(cli:, workers:, browser:)
      @cli = cli
      @workers = workers
      @browser = browser
    end

    def show(parent, &connected)
      login = @cli.login
      dialog = Gtk::Dialog.new(title: "Sign in to GitHub", parent: parent, flags: :modal)
      dialog.destroy_with_parent = true
      ActionIcons.dialog_button(dialog, "_Cancel", :cancel, "x")
      box = dialog.content_area
      box.border_width = 14
      box.spacing = 10
      box.add(label("GitHub CLI will manage this browser sign-in and save the session."))
      code = Gtk::Entry.new
      code.editable = false
      code.placeholder_text = "Waiting for the one-time code"
      box.add(code)
      url = nil
      open = ActionIcons.button("Open GitHub in browser", "link-external")
      open.sensitive = false
      box.add(open)
      status = label("Starting GitHub sign-in…")
      box.add(status)
      open.signal_connect("clicked") do
        @browser.call(url) if url
      rescue GLib::Error => error
        status.text = "Could not open the browser. #{error.message}"
      end

      closed = false
      dialog.signal_connect("response") { dialog.destroy }
      dialog.signal_connect("destroy") do
        closed = true
        login.cancel
      end
      dialog.show_all

      @workers.submit(lambda do
        completed = login.run do |kind, value|
          GLib::Idle.add do
            unless closed
              if kind == :code
                code.text = value
                code.select_region(0, -1)
              else
                url = value
                open.sensitive = true
                status.text = code.text.empty? ? "Continue in your browser to authorize this session." :
                  "Copy the one-time code, open GitHub, and paste it when prompted."
              end
            end
            false
          end
        end
        @cli.account if completed
      end) do |account, error|
        next if closed

        if account
          dialog.destroy
          connected.call(account)
        else
          status.text = error&.message || "GitHub did not return a usable account. Close this dialog to retry."
          open.sensitive = false
          dialog.get_widget_for_response(:cancel).label = "Close"
        end
      end
    end

    private

    def label(text)
      item = Gtk::Label.new(text)
      item.xalign = 0
      item.wrap = true
      item
    end
  end
end
