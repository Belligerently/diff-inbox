# frozen_string_literal: true

module PRManager
  class AppTheme
    def initialize
      @gtk = Gtk::Settings.default
      @native_name = @gtk.gtk_theme_name
      @native_dark = @gtk.gtk_application_prefer_dark_theme?
    end

    def apply(mode)
      return apply_system if mode == "system"

      @gtk.gtk_theme_name = "Adwaita"
      @gtk.gtk_application_prefer_dark_theme = mode == "dark"
      mode == "dark"
    end

    private

    def apply_system
      @gtk.gtk_theme_name = @native_name
      @gtk.gtk_application_prefer_dark_theme = @native_dark
      @native_dark || @native_name.to_s.downcase.include?("dark")
    end
  end
end
