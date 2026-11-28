# frozen_string_literal: true

require "gtk3"
require_relative "timestamp"

module PRManager
  class InboxList
    KEY = 0
    ROW_MARKUP = 1
    ROW_COLUMNS = [KEY, ROW_MARKUP].freeze
    FIRST_SCREEN_ROWS = 16
    BATCH_ROWS = 12
    BATCH_INTERVAL_MS = 8
    BATCH_BUDGET_SECONDS = 0.001
    SCROLL_PAUSE_SECONDS = 0.09
    MARKUP_ENTITIES = {"&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\r" => " ", "\n" => " ", "\t" => " "}.freeze
    MARKUP_CHARACTERS = /[&<>\r\n\t]/
    DISPLAY_FIELDS = %w[title author updated_at draft].freeze
    Scroll = Data.define(:key, :index, :row_height, :value)

    attr_reader :widget

    def initialize(&selected)
      @records = {}
      @order = []
      @iters = {}
      @prepared = {}
      @pending = Set.new
      @stale = {}
      @model = Gtk::ListStore.new(String, String)
      @view = Gtk::TreeView.new(@model)
      @view.headers_visible = false
      @view.enable_search = false
      @view.has_tooltip = true
      @view.signal_connect("query-tooltip") { |_, x, y, keyboard, tooltip| show_tooltip(x, y, keyboard, tooltip) }
      @view.append_column(build_column)
      @view.fixed_height_mode = true
      @view.selection.signal_connect("changed") { selected.call(selected_pr) unless @updating }

      @widget = Gtk::ScrolledWindow.new
      @widget.set_policy(:never, :automatic)
      @widget.add(@view)
      @adjustment = @view.vadjustment
      @adjustment.signal_connect_after("value-changed") do
        @last_scroll_at = monotonic
      end
      @view.signal_connect_after("map") { prepare_visible }
      @view.signal_connect_after("size-allocate") do
        restore_scroll
        prepare_visible unless @painted_rows
      end
      @view.signal_connect_after("draw") do
        restore_scroll
        @painted_rows = !@order.empty?
        schedule_preparation
        false
      end
      @view.signal_connect("unmap") { stop_preparation }
      @view.signal_connect("destroy") { stop_preparation }
    end

    def size
      @records.size
    end

    def selected_pr
      @records[selected_key]
    end

    def replace(prs, stale:, format:)
      records = prs.to_h { |pr| [row_key(pr), pr] }
      previous = @records
      old_key = selected_key
      order = records.keys
      order_changed = @order != order
      remember_scroll(records) if order_changed
      @updating = true
      @records = records
      @order = order
      @painted_rows = false if order.empty?
      previous_stale = @stale
      now = Time.now
      format_changed = @format != format || (format == "relative" && @display_time.to_i != now.to_i)
      @stale = stale.dup
      @format = format
      @display_time = now
      synchronize_order(previous, records) if order_changed
      mark_changed_rows(previous, previous_stale, format_changed)
      restore_selection(old_key)
      @updating = false
      prepare_visible
      schedule_preparation
    ensure
      @updating = false
    end

    private

    def build_column
      cell = Gtk::CellRendererText.new
      cell.xpad = 8
      cell.ypad = 8
      cell.ellipsize = :end
      cell.set_fixed_height_from_font(3)
      column = Gtk::TreeViewColumn.new
      column.sizing = :fixed
      column.expand = true
      column.pack_start(cell, true)
      # Binding the prepared text keeps Ruby callbacks out of GTK's paint loop.
      column.add_attribute(cell, :markup, ROW_MARKUP)
      column
    end

    def row_key(pr)
      "#{pr.fetch('repo')}##{pr.fetch('number')}"
    end

    def selected_key
      @view.selection.selected&.[](KEY)
    end

    def show_tooltip(x, y, keyboard, tooltip)
      path = if keyboard
               @view.cursor.first
             else
               coordinates = @view.convert_widget_to_bin_window_coords(x, y)
               @view.get_path_at_pos(*coordinates)&.first
             end
      return false unless path

      key = @model.get_iter(path)&.[](KEY)
      pr = @records[key]
      return false unless pr

      tooltip.text = pr.fetch("title")
      @view.set_tooltip_row(tooltip, path)
      true
    end

    def restore_selection(key)
      target = @iters[key]
      return if selected_key == (key if target)

      if target
        @view.selection.select_iter(target)
      else
        @view.selection.unselect_all
      end
    end

    def synchronize_order(previous, records)
      current = previous.keys.select do |key|
        if records.key?(key)
          true
        else
          @model.remove(@iters.delete(key))
          @prepared.delete(key)
          @pending.delete(key)
          false
        end
      end
      records.each do |key, pr|
        next if @iters.key?(key)

        # Rows remain identifiable during a jump while their timestamps are queued.
        @iters[key] = insert_preview(key, pr)
        @pending.add(key)
        current << key
      end
      wanted = records.keys
      return if current == wanted

      positions = current.each_with_index.to_h
      @model.reorder(wanted.map { |key| positions.fetch(key) })
    end

    def insert_preview(key, pr)
      values = [GLib::Value.new(GLib::Type::STRING, key), GLib::Value.new(GLib::Type::STRING, row_markup(pr))]
      iter = @model.insert_with_valuesv(-1, ROW_COLUMNS, values)
      iter.model = @model
      iter
    end

    def mark_changed_rows(previous, previous_stale, format_changed)
      @records.each do |key, pr|
        old = previous[key]
        next unless old

        repo = pr.fetch("repo")
        next unless format_changed || previous_stale[repo] != @stale[repo] ||
                    old.values_at(*DISPLAY_FIELDS) != pr.values_at(*DISPLAY_FIELDS)

        @pending.add(key)
      end
    end

    def prepare_visible
      return if @updating || @pending.empty?

      visible_keys.each { |key| prepare_row(key) }
    end

    def visible_keys
      found, first_path, last_path = @view.visible_range if @view.realized?
      if found
        first = [first_path.indices.first - 1, 0].max
        count = last_path.indices.first - first + 2
      else
        first = 0
        count = FIRST_SCREEN_ROWS
      end
      @order[first, count] || []
    end

    def prepare_row(key)
      return unless @pending.delete?(key)

      pr = @records.fetch(key)
      date = Timestamp.display(pr["updated_at"], @format, now: @display_time)
      markup = row_markup(pr, date: date)
      @iters.fetch(key)[ROW_MARKUP] = markup unless @prepared[key] == markup
      @prepared[key] = markup
    end

    def schedule_preparation
      return if @preparation_source || @pending.empty? || !@painted_rows || !@view.mapped?

      @preparation_source = GLib::Timeout.add(BATCH_INTERVAL_MS, GLib::PRIORITY_LOW) do
        prepare_batch
        pending = !@pending.empty?
        @preparation_source = nil unless pending
        pending
      end
    end

    def prepare_batch
      now = monotonic
      # GTK can draw the row previews while scrolling instead of waiting for Ruby formatting.
      return if @last_scroll_at && now - @last_scroll_at < SCROLL_PAUSE_SECONDS

      deadline = now + BATCH_BUDGET_SECONDS
      visible = visible_keys.select { |key| @pending.include?(key) }
      BATCH_ROWS.times do
        key = visible.shift || @pending.first
        break unless key && monotonic < deadline

        prepare_row(key)
      end
    end

    def stop_preparation
      return unless @preparation_source

      GLib::Source.remove(@preparation_source)
      @preparation_source = nil
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def row_markup(pr, date: nil)
      repo = pr.fetch("repo")
      markup = "#{escape_markup(pr['title'])}\n<span alpha=\"65%\">#{escape_markup(repo)} ##{pr.fetch('number')}"
      markup << " · Draft" if pr["draft"]
      markup << " · Cached" if @stale[repo]
      markup << "\n"
      author = pr["author"]
      markup << escape_markup(author) if author
      if date
        markup << " · " if author
        markup << escape_markup(date)
      end
      markup << "</span>"
    end

    def escape_markup(text)
      value = text.to_s
      MARKUP_CHARACTERS.match?(value) ? value.gsub(MARKUP_CHARACTERS, MARKUP_ENTITIES) : value
    end

    def remember_scroll(records)
      return if @scroll || !@view.mapped?

      adjustment = @view.vadjustment
      return if adjustment.value <= adjustment.lower

      path = @view.get_path_at_pos(1, 0)&.first
      if path
        height = @view.get_background_area(path, nil).height
        index = path.indices.first
        key = @model.get_iter(path)[KEY]
        unless records.key?(key)
          previous = @records.keys
          key = previous[index..].find { |previous_key| records.key?(previous_key) } ||
                previous[0...index].reverse.find { |previous_key| records.key?(previous_key) }
        end
        @scroll = Scroll.new(key, index, height, adjustment.value)
      else
        @scroll = Scroll.new(nil, nil, nil, adjustment.value)
      end
    end

    def restore_scroll
      scroll = @scroll
      return unless scroll

      @scroll = nil
      adjustment = @view.vadjustment
      value = scroll.value
      if (iter = @iters[scroll.key])
        value += (iter.path.indices.first - scroll.index) * scroll.row_height
      end
      adjustment.value = value.clamp(adjustment.lower, [adjustment.lower, adjustment.upper - adjustment.page_size].max)
    end
  end
end
