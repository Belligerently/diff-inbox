# frozen_string_literal: true

require "bundler/setup"
require "kramdown-parser-gfm"
require "prism"
require "rouge"
require "/usr/share/diff-inbox/lib/pr_manager/window"

module XBPSDemoSmoke
  def show
    super
    GLib::Timeout.add(100) do
      next true unless @inbox.size == 3 && @window.visible?

      numbers = @inbox_snapshot.map { |pr| pr.fetch("number") }.sort
      unless @window.title == "Diff Inbox — Sample Data" && numbers == [42, 43, 44]
        abort "Unexpected demo window #{@window.title.inspect} or pull requests #{numbers.inspect}"
      end

      puts "#{@window.title}: loaded sample PRs #{numbers.join(', ')}"
      @window.destroy
      false
    end
  end
end

PRManager::Window.prepend(XBPSDemoSmoke)
