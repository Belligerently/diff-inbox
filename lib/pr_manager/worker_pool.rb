# frozen_string_literal: true

module PRManager
  class WorkerPool
    def initialize(size: 4)
      @jobs = Queue.new
      @workers = Array.new(size) do
        Thread.new do
          while (job = @jobs.pop)
            work, deliver = job
            result, error = perform(work)
            deliver_on_ui(deliver, result, error) unless @closed
          end
        end
      end
    end

    def submit(work, &deliver)
      @jobs.push([work, deliver]) unless @closed
    end

    def close
      @closed = true
      @jobs.clear
      @jobs.close
    end

    private

    def deliver_on_ui(deliver, result, error)
      GLib::Idle.add do
        deliver.call(result, error) unless @closed
        false
      end
    end

    def perform(work)
      [work.call, nil]
    rescue StandardError => error
      [nil, error]
    end
  end
end
