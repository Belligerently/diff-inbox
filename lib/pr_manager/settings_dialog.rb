# frozen_string_literal: true

require_relative "action_icons"

module PRManager
  class SettingsDialog
    def initialize(parent, preferences)
      @preferences = preferences
      @dialog = Gtk::Dialog.new(
        title: "Settings", parent: parent, flags: :modal,
        buttons: [["_Cancel", :cancel], ["_Save", :accept]]
      )
      ActionIcons.apply(@dialog.get_widget_for_response(:cancel), "x")
      ActionIcons.apply(@dialog.get_widget_for_response(:accept), "check")
      @fields = {}
      @grid = Gtk::Grid.new
      @grid.border_width = 16
      @grid.row_spacing = 12
      @grid.column_spacing = 16
      @dialog.content_area.add(@grid)

      theme = Gtk::ComboBoxText.new
      {"system" => "System", "light" => "Light", "dark" => "Dark"}.each { |id, name| theme.append(id, name) }
      theme.active_id = @preferences["theme"]
      add("theme", "App theme", theme, :active_id)
      time = Gtk::ComboBoxText.new
      Timestamp::FORMATS.each { |id, name| time.append(id, name) }
      time.active_id = @preferences["time_format"]
      add("time_format", "Time format", time, :active_id)
      add("font_size", "Diff font size (pt)", spin("font_size", 8, 24), :value_as_int)
      add("line_numbers", "Show old and new line numbers", toggle("line_numbers"), :active?)
      add("wrap", "Wrap long diff lines", toggle("wrap"), :active?)
      add("syntax_colors", "Color code by language", toggle("syntax_colors"), :active?)
      add("export_kib", "Default export limit (KiB)", spin("export_kib", 1, 8192), :value_as_int)
    end

    def show(&save)
      @dialog.signal_connect("response") do |dialog, response|
        if Gtk::ResponseType::ACCEPT == response
          values = @fields.transform_values { |widget, getter| widget.public_send(getter) }
          save.call(values)
        end
        dialog.destroy
      end
      @dialog.show_all
    end

    private

    def add(key, caption, widget, getter)
      row = @fields.length
      label = Gtk::Label.new(caption)
      label.xalign = 0
      label.mnemonic_widget = widget
      widget.halign = :start
      @grid.attach(label, 0, row, 1, 1)
      @grid.attach(widget, 1, row, 1, 1)
      @fields[key] = [widget, getter]
    end

    def spin(key, minimum, maximum)
      field = Gtk::SpinButton.new(minimum, maximum, 1)
      field.value = @preferences[key]
      field
    end

    def toggle(key)
      field = Gtk::Switch.new
      field.active = @preferences[key]
      field
    end
  end
end
