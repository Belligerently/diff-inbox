# frozen_string_literal: true

module PRManager
  module ActionIcons
    ASSETS = File.expand_path("../../assets/octicons", __dir__)

    def self.button(label, icon, mnemonic: false, &callback)
      widget = Gtk::Button.new(label: label, use_underline: mnemonic)
      apply(widget, icon)
      widget.signal_connect("clicked", &callback) if callback
      widget
    end

    def self.dialog_button(dialog, label, response, icon)
      apply(dialog.add_button(label, response), icon)
    end

    def self.apply(widget, icon)
      @theme ||= Gtk::IconTheme.default.tap { |theme| theme.append_search_path(ASSETS) }
      name = "pr-manager-#{icon}-symbolic"
      widget.image = Gtk::Image.new(icon_name: name, size: :button)
      widget.always_show_image = true
      widget
    end
  end
end
