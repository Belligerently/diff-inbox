# frozen_string_literal: true

require_relative "patch"
require_relative "review_store"

module PRManager
  class DiffRenderer
    # GitHub Primer Prettylights light and dark syntax colors.
    LIGHT = {
      canvas: "#ffffff", text: "#1f2328", muted: "#59636e", added: "#dafbe1", removed: "#ffebe9",
      hunk: "#ddf4ff", comment: "#59636e", keyword: "#cf222e", string: "#0a3069",
      constant: "#0550ae", entity: "#8250df", variable: "#953800", tag: "#116329", review: "#0969da"
    }.freeze
    DARK = {
      canvas: "#0d1117", text: "#f0f6fc", muted: "#9198a1", added: "#12261e", removed: "#341b1e",
      hunk: "#121d2f", comment: "#9198a1", keyword: "#ff7b72", string: "#a5d6ff",
      constant: "#79c0ff", entity: "#d2a8ff", variable: "#ffa657", tag: "#7ee787", review: "#58a6ff"
    }.freeze
    LINE_COLORS = %i[added removed hunk].freeze
    TEXT_COLORS = %i[muted comment keyword string constant entity variable tag review].freeze
    PREFIX = {added: "+", removed: "-", context: " "}.freeze

    CACHE_SIZE = 6
    IMMEDIATE_ROWS = 40
    IMMEDIATE_BYTES = 8_192
    SLICE_SECONDS = 0.006
    Row = Data.define(:line, :hunk, :anchors, :start, :code, :finish)
    Entry = Data.define(:document, :streams, :spans)

    def initialize(view)
      @view = view
      @buffer = view.buffer
      @rows = []
      @anchor_rows = {}
      @commented = Set.new
      @syntax_cache = {}
      @token_colors = Hash.new { |colors, category| colors[category] = token_color(category) }
      view.signal_connect("map") { start_highlighting }
      view.signal_connect("unmap") { stop_highlighting }
      view.signal_connect("destroy") { stop_highlighting }
      @provider = Gtk::CssProvider.new
      view.style_context.add_provider(@provider, Gtk::StyleProvider::PRIORITY_APPLICATION)
      @tags = {}
      (LINE_COLORS + TEXT_COLORS).each do |name|
        @tags[name] = @buffer.create_tag("diff-#{name}")
      end
    end

    attr_reader :language

    def configure(preferences, dark:)
      @preferences = preferences
      colors = dark ? DARK : LIGHT
      @provider.load(data: <<~CSS)
        textview { font-family: monospace; font-size: #{preferences["font_size"]}pt; }
        textview, textview text { background-color: #{colors.fetch(:canvas)}; color: #{colors.fetch(:text)}; }
      CSS
      @view.wrap_mode = preferences["wrap"] ? :word_char : :none
      LINE_COLORS.each { |kind| @tags.fetch(kind).paragraph_background = colors.fetch(kind) }
      TEXT_COLORS.each { |kind| @tags.fetch(kind).foreground = colors.fetch(kind) }
    end

    def anchor_at(display_line)
      anchors_at(display_line).first
    end

    def anchors_at(display_line)
      return [] unless @first_display_line && display_line >= @first_display_line

      @rows[display_line - @first_display_line]&.anchors || []
    end

    def clear(text)
      stop_highlighting
      @render_key = nil
      @rows = []
      @anchor_rows = {}
      @commented = Set.new
      @language = nil
      @buffer.text = text
    end

    def show(file, complete:, commented:)
      key = [file, complete, @preferences["line_numbers"], @preferences["syntax_colors"]]
      return update_comments(commented) if key == @render_key

      stop_highlighting
      @render_key = key
      filename = file.fetch("filename")
      patch = file["patch"]
      @entry = cached_entry(filename, patch)
      @language = case @entry.document.lexer.tag
                  when "plaintext" then "Plain text"
                  when "shell" then "Shell"
                  else @entry.document.lexer.title
                  end

      scroll = @view.vadjustment.value
      text = +""
      text << "GitHub returned a partial file list.\n\n" unless complete
      text << "#{file.fetch('status')} · #{filename}\n"
      text << "Previous path: #{file['previous_filename']}\n" if file["previous_filename"]
      text << "\n"
      @rows = []
      @anchor_rows = {}
      @commented = commented.to_set
      @first_display_line = text.count("\n")
      if patch
        build_rows(filename, text)
      else
        text << "GitHub supplied no text patch for this file."
      end

      @base_pending = Set.new(0...@rows.size)
      @syntax_pending = Set.new
      if @preferences["syntax_colors"] && !@entry.streams.empty?
        @rows.each_with_index { |row, index| @syntax_pending.add(index) unless row.anchors.empty? }
      end
      @buffer.text = text
      @view.vadjustment.value = scroll
      @commented.filter_map { |anchor| @anchor_rows[anchor] }.uniq.each { |index| tag_review(@rows[index]) }
      start_highlighting
    end

    def update_comments(commented)
      commented = commented.to_set
      changed = (@commented ^ commented).filter_map { |anchor| @anchor_rows[anchor] }.uniq.filter_map do |index|
        row = @rows.fetch(index)
        before = row.anchors.any? { |anchor| @commented.include?(anchor) }
        after = row.anchors.any? { |anchor| commented.include?(anchor) }
        [row, after] unless before == after
      end
      @commented = commented
      return if changed.empty?

      cursor, selection = %w[insert selection_bound].map { |name| @buffer.get_iter_at(mark: @buffer.get_mark(name)).offset }
      changed.each do |row, marked|
        @buffer.delete(iterator(row.start), iterator(row.start + 1))
        @buffer.insert(iterator(row.start), marked ? "●" : " ")
        apply(:muted, row.start, row.start + 1)
        apply(row.line.kind, row.start, row.start + 1) if LINE_COLORS.include?(row.line.kind)
        tag_review(row) if marked
      end
      @buffer.select_range(iterator(cursor), iterator(selection))
    end

    private

    def build_rows(filename, text)
      offset = text.length
      hunk = -1
      @entry.document.lines.each do |line|
        hunk += 1 if line.kind == :hunk
        anchors = [ReviewStore::Anchor.for_line(filename, line)].compact
        anchors << ReviewStore::Anchor.new(filename, "LEFT", line.old_line) if line.kind == :context
        anchors.each { |anchor| @anchor_rows[anchor] = @rows.length }
        prefix = prefix_for(line)
        mark = anchors.any? { |anchor| @commented.include?(anchor) } ? "● " : "  "
        code = offset + mark.length + prefix.length
        finish = code + line.text.length + 1
        @rows << Row.new(line, hunk, anchors, offset, code, finish)
        text << mark << prefix << line.text << "\n"
        offset = finish
      end
    end

    def cached_entry(filename, patch)
      key = [filename, patch]
      entry = @syntax_cache.delete(key)
      return @syntax_cache[key] = entry if entry

      document = Patch.parse(filename, patch)
      # Each stream keeps the full hunk context needed for multiline syntax.
      streams = Patch.highlightable?(document) ? document.hunks.map { |hunk| Patch.token_rows(document.lexer, hunk) } : []
      @syntax_cache.shift if @syntax_cache.size >= CACHE_SIZE
      @syntax_cache[key] = Entry.new(document, streams, {}.compare_by_identity)
    end

    def start_highlighting
      return unless @view.mapped? && work_pending?
      return if @highlight_source

      if @rows.size <= IMMEDIATE_ROWS && @render_key.first["patch"].bytesize <= IMMEDIATE_BYTES
        paint_next([], []) while work_pending?
        return
      end

      @highlight_source = GLib::Idle.add do
        highlight_slice
        pending = work_pending?
        @highlight_source = nil unless pending
        pending
      end
    end

    def stop_highlighting
      return unless @highlight_source

      GLib::Source.remove(@highlight_source)
      @highlight_source = nil
    end

    def work_pending?
      @render_key && (!@base_pending.empty? || !@syntax_pending.empty?)
    end

    def highlight_slice
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SLICE_SECONDS
      visible = visible_rows
      base = visible.select { |index| @base_pending.include?(index) }
      syntax = visible.select { |index| @syntax_pending.include?(index) }
      while work_pending? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        paint_next(base, syntax)
      end
    end

    def visible_rows
      rect = @view.visible_rect
      first, = @view.get_line_at_y(rect.y)
      last, = @view.get_line_at_y(rect.y + rect.height)
      start = [first.line - @first_display_line, 0].max
      finish = [last.line - @first_display_line, @rows.size - 1].min
      start..finish
    end

    def paint_next(visible_base, visible_syntax)
      index = visible_base.shift
      return paint_base(index) if index

      if (index = visible_syntax.first)
        paint_syntax(index)
        visible_syntax.shift unless @syntax_pending.include?(index)
      elsif (index = @base_pending.first)
        paint_base(index)
      else
        paint_syntax(@syntax_pending.first)
      end
    end

    def paint_base(index)
      row = @rows.fetch(index)
      apply(row.line.kind, row.start, row.finish) if LINE_COLORS.include?(row.line.kind)
      apply(:muted, row.start, row.code)
      @base_pending.delete(index)
    end

    def paint_syntax(index)
      row = @rows.fetch(index)
      stream = @entry.streams[row.hunk]
      spans = @entry.spans[row.line]
      if spans || !stream
        spans&.each { |color, first, last| apply(color, row.code + first, row.code + last) }
        @syntax_pending.delete(index)
      else
        line, tokens = stream.next
        @entry.spans[line] = highlight_spans(line, tokens)
      end
    rescue StopIteration
      @entry.streams[row.hunk] = nil
    end

    def highlight_spans(line, tokens)
      return [] unless tokens.map(&:last).join == line.text

      offset = 0
      tokens.filter_map do |category, value|
        first = offset
        offset += value.length
        color = @token_colors[category]
        [color, first, offset] if color
      end
    end

    def iterator(offset)
      @buffer.get_iter_at(offset: offset)
    end

    def apply(tag, first, last)
      @buffer.apply_tag(@tags.fetch(tag), iterator(first), iterator(last))
    end

    def tag_review(row)
      apply(:review, row.start, row.start + 1)
    end

    def prefix_for(line)
      marker = PREFIX[line.kind]
      return "" unless marker
      return marker unless @preferences["line_numbers"]

      "#{line.old_line.to_s.rjust(5)} #{line.new_line.to_s.rjust(5)}  #{marker}"
    end

    def token_color(token)
      case token
      when /\AComment/ then :comment
      when /\AKeyword\.Constant|\ALiteral\.Number|\AName\.Constant/ then :constant
      when /\AKeyword/ then :keyword
      when /\ALiteral\.String\.Symbol|\AName\.(?:Variable|Builtin|Attribute)/ then :variable
      when /\ALiteral\.String/ then :string
      when /\AName\.(?:Class|Function|Namespace|Decorator)/ then :entity
      when /\AName\.Tag/ then :tag
      end
    end
  end
end
