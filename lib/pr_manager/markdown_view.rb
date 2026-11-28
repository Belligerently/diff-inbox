# frozen_string_literal: true

require "gtk3"
require "uri"

module PRManager
  class MarkdownView
    STYLES = {strong: :bold, em: :italic, header: :heading, blockquote: :quote, codespan: :code, codeblock: :code}.freeze
    BLOCKS = %i[header p codeblock blockquote].freeze

    attr_reader :widget

    def initialize
      @widget = Gtk::TextView.new
      @widget.editable = false
      @widget.cursor_visible = false
      @widget.wrap_mode = :word_char
      @widget.left_margin = @widget.right_margin = 8
      @widget.top_margin = 6
      @links = []
      @tags = {
        heading: buffer.create_tag("markdown-heading", weight: :bold, scale: 1.18),
        bold: buffer.create_tag("markdown-bold", weight: :bold),
        italic: buffer.create_tag("markdown-italic", style: :italic),
        strike: buffer.create_tag("markdown-strike", strikethrough: true),
        quote: buffer.create_tag("markdown-quote", style: :italic, left_margin: 18),
        code: buffer.create_tag("markdown-code", family: "monospace"),
        link: buffer.create_tag("markdown-link", underline: :single)
      }
      @widget.signal_connect("event-after") do |_view, event|
        next unless event.type == Gdk::EventType::BUTTON_RELEASE && event.button == Gdk::BUTTON_PRIMARY
        next if buffer.has_selection?

        x, y = @widget.window_to_buffer_coords(@widget.get_window_type(event.window), event.x.to_i, event.y.to_i)
        iterator, = Array(@widget.get_iter_at_position(x, y))
        open_link(iterator.offset) if iterator
      end
      @widget.signal_connect("key-press-event") do |_view, event|
        event.keyval == Gdk::Keyval::KEY_Return && open_link(buffer.get_iter_at(mark: buffer.get_mark("insert")).offset)
      end
    end

    # Each section has a literal caption and a separate, untrusted Markdown body.
    def render(sections)
      @content = +""
      @spans = []
      @links = []
      sections.each do |caption, markdown|
        line_break(2) unless @content.empty?
        decorate(:bold) { @content << caption } unless caption.to_s.empty?
        next if markdown.to_s.empty?

        line_break(1) unless caption.to_s.empty?
        render_markdown(markdown)
      end
      buffer.text = @content.rstrip
      @widget.cursor_visible = !@links.empty?
      @spans.each do |tag, first, last|
        buffer.apply_tag(@tags.fetch(tag), buffer.get_iter_at(offset: first), buffer.get_iter_at(offset: last))
      end
    end

    private

    def render_markdown(markdown)
      require "kramdown"
      require "kramdown-parser-gfm"

      document = Kramdown::Document.new(markdown, input: "GFM", hard_wrap: false,
                                                   gfm_quirks: %w[paragraph_end no_auto_typographic])
      render_node(document.root)
    end

    def buffer
      @widget.buffer
    end

    def render_node(node, depth = 0)
      case node.type
      when :text then @content << node.value.gsub("\n", " ")
      when :entity then @content << node.value.char
      when :smart_quote then @content << Kramdown::Utils::Entities.entity(node.value.to_s).char
      when :typographic_sym then @content << node.options.fetch(:original, node.value.to_s)
      when :br then @content << "\n"
      when :hr then @content << "────────\n\n"
      when :a then render_link(node, depth)
      when :img then @content << node.attr.fetch("alt", "")
      when :ul, :ol then render_list(node, depth)
      when :table then render_table(node, depth)
      when :html_element then render_html(node, depth)
      when :raw, :xml_comment, :xml_pi, :blank then nil
      else render_styled(node, depth)
      end
    end

    def render_styled(node, depth)
      decorate(STYLES[node.type]) do
        if %i[codespan codeblock].include?(node.type)
          @content << node.value
        else
          node.children.each { |child| render_node(child, depth) }
        end
      end
      line_break(2) if BLOCKS.include?(node.type) && !node.options[:transparent]
    end

    def render_list(node, depth)
      first_number = node.options.fetch(:first_list_marker, "1").to_i
      node.children.each_with_index do |item, index|
        line_break(1)
        @content << ("  " * depth)
        @content << (node.type == :ol ? "#{first_number + index}. " : "• ")
        item.children.each { |child| render_node(child, depth + 1) }
      end
      line_break(depth.zero? ? 2 : 1)
    end

    def render_table(node, depth)
      node.children.each do |group|
        group.children.each do |row|
          decorate(group.type == :thead ? :bold : nil) do
            row.children.each_with_index do |cell, index|
              @content << "  │  " unless index.zero?
              render_node(cell, depth)
            end
          end
          line_break(1)
        end
      end
      line_break(2)
    end

    def render_html(node, depth)
      case node.value
      when "del" then decorate(:strike) { node.children.each { |child| render_node(child, depth) } }
      when "input"
        if node.attr["class"] == "task-list-item-checkbox"
          @content << (node.attr.key?("checked") ? "☑ " : "☐ ")
        end
      end
    end

    def render_link(node, depth)
      url = web_url(node.attr["href"])
      first = @content.length
      decorate(url ? :link : nil) { node.children.each { |child| render_node(child, depth) } }
      @links << [(first...@content.length), url] if url
    end

    def web_url(target)
      uri = URI.parse(target.to_s)
      uri.to_s if uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && uri.userinfo.nil?
    rescue URI::InvalidURIError
      nil
    end

    def open_link(offset)
      link = @links.find { |range, _| range.cover?(offset) }
      return false unless link

      Gio::AppInfo.launch_default_for_uri(link.last, nil)
      true
    rescue GLib::Error
      false
    end

    def decorate(tag)
      first = @content.length
      yield
      @spans << [tag, first, @content.length] if tag && @content.length > first
    end

    def line_break(count)
      return if @content.empty?

      @content << "\n" until @content.end_with?("\n" * count)
    end
  end
end
