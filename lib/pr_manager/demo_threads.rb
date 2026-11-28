# frozen_string_literal: true

module PRManager
  class DemoThreads
    def initialize(store)
      @store = store
    end

    def review_authenticated?
      true
    end

    def comments(pr)
      resolutions = @store.demo_resolutions(pr)
      roots = seed_threads.map { |comment| comment.merge("created_at" => pr["updated_at"]) } + submitted_threads(pr)
      roots = roots.to_h do |root|
        id = root.fetch("id")
        [id, root.merge(metadata(id, resolutions.fetch(id, 0) == 1))]
      end
      replies = @store.demo_replies(pr).filter_map do |id, thread_id, body|
        reply(roots.fetch(thread_id), id, body) if roots.key?(thread_id)
      end
      roots.values + replies
    end

    def reply_to_thread(pr, thread, text)
      body = text.strip
      raise ArgumentError, "Enter a reply first." if body.empty?

      root = thread.root
      id = @store.save_demo_reply(pr, root.fetch("id"), body)
      reply(root, id, body)
    end

    def set_thread_resolved(pr, thread, resolved:)
      id = thread.root.fetch("id")
      @store.set_demo_resolution(pr, id, resolved)
      metadata(id, resolved)
    end

    private

    def seed_threads
      [
        {"id" => "demo-seed-default", "path" => "lib/build_runner.rb", "side" => "RIGHT", "line" => 5,
         "author" => "Maya", "body" => "Should the **default worker count** come from the build config?"},
        {"id" => "demo-seed-doc", "path" => "README.md", "side" => "RIGHT", "line" => 3,
         "author" => "Sam", "body" => "Can we link the AArch64 runner instructions here?"}
      ]
    end

    def submitted_threads(pr)
      @store.submitted(pr).reverse.flat_map do |review|
        review.fetch("comments").map.with_index do |comment, index|
          comment.merge("id" => "demo-review-#{review.fetch('local_id')}-#{index}", "author" => "You",
                        "created_at" => review["submitted_at"])
        end
      end
    end

    def metadata(id, resolved)
      {"thread_id" => id, "resolved" => resolved, "can_reply" => true, "can_resolve" => !resolved, "can_reopen" => resolved}
    end

    def reply(root, id, body)
      {"id" => "demo-reply-#{id}", "in_reply_to_id" => root.fetch("id"), "path" => root.fetch("path"),
       "author" => "You", "body" => body}
    end
  end
end
