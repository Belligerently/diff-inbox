# frozen_string_literal: true

require_relative "action_icons"

module PRManager
  class RepositoryPicker
    attr_reader :button

    def initialize(source:, workers:, sample_repos:, selection:, &apply)
      @source = source
      @workers = workers
      @sample_repos = sample_repos
      @selection = selection
      @apply = apply
      @available = []
      @request = 0
      build
    end

    private

    def build
      @button = Gtk::MenuButton.new
      @button.label = "Choose"
      @button.tooltip_text = "Choose repositories for the inbox"
      ActionIcons.apply(@button, "chevron-down")
      @popover = Gtk::Popover.new(@button)
      @button.popover = @popover
      @popover.position = :bottom

      box = Gtk::Box.new(:vertical, 8)
      box.border_width = 12
      box.set_size_request(390, -1)
      @search = Gtk::SearchEntry.new
      @search.placeholder_text = "Search repositories or organizations"
      @search.signal_connect("search-changed") { redraw if @selected }
      box.add(@search)

      @status = Gtk::Label.new("")
      @status.xalign = 0
      @status.wrap = true
      box.add(@status)

      scroll = Gtk::ScrolledWindow.new
      scroll.set_size_request(-1, 235)
      @list = Gtk::ListBox.new
      @list.selection_mode = :none
      scroll.add(@list)
      box.pack_start(scroll, expand: true, fill: true, padding: 0)

      footer = Gtk::Box.new(:horizontal, 8)
      @select_shown = ActionIcons.button("Select shown", "checklist") do
        @list.children.each { |row| row.child.active = true }
      end
      @save = ActionIcons.button("Apply selection", "check") do
        selected = @selected.values
        @popover.popdown
        @apply.call(selected)
      end
      footer.pack_start(@select_shown, expand: false, fill: false, padding: 0)
      footer.pack_end(@save, expand: false, fill: false, padding: 0)
      box.add(footer)
      @popover.add(box)
      box.show_all
      @popover.signal_connect("show") { load_options }
      @popover.signal_connect("closed") { @request += 1 }
    end

    def load_options
      @request += 1
      request = @request
      @initial = @selection.call.to_h { |name| [name.downcase, name] }
      @selected = @initial.dup
      @search.text = ""
      @loading = !!@source
      @error = nil
      redraw
      return unless @source

      @workers.submit(-> { @source.accessible_repositories }) do |result, error|
        next unless request == @request && @popover.visible?

        @loading = false
        @error = error&.message
        @available = result if result
        redraw
      end
    end

    def options
      records = @sample_repos.map { |name| {"name" => name} } + @available
      records += @initial.values.map { |name| {"name" => name} }
      records.uniq { |repo| repo.fetch("name").downcase }.sort_by { |repo| repo.fetch("name").downcase }
    end

    def redraw
      terms = @search.text.downcase.split
      @list.children.each { |row| @list.remove(row) }
      shown = options.select do |repo|
        name = repo.fetch("name").downcase
        terms.all? { |term| name.include?(term) }
      end
      shown.each { |repo| add_row(repo) }
      @status.text = status_text(shown.size)
      @select_shown.sensitive = !shown.empty?
      @list.show_all
      update_choice
    end

    def add_row(repo)
      name = repo.fetch("name")
      key = name.downcase
      tags = []
      tags << (repo["owned"] ? "Owner" : "Read and write") if repo.key?("owned")
      tags << "Archived" if repo["archived"]
      check = Gtk::CheckButton.new
      check.label = ([name] + tags).join(" · ")
      check.margin = 5
      check.active = @selected.key?(key)
      check.signal_connect("toggled") do
        check.active? ? @selected[key] = name : @selected.delete(key)
        update_choice
      end
      @list.add(check)
    end

    def status_text(count)
      return @error if @error
      return "Loading repositories from GitHub…" if @loading
      return "No matching repositories." if count.zero?

      "#{count} #{count == 1 ? 'repository' : 'repositories'}"
    end

    def update_choice
      @save.sensitive = @initial.keys.sort != @selected.keys.sort
    end
  end
end
