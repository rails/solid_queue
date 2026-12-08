# frozen_string_literal: true

module SolidQueue
  class Pool
    include AppExecutor

    def self.build(type:, size:, on_idle: nil, on_unrecoverable_error: nil)
      SolidQueue.const_get("#{type.to_s.camelize}Pool").new(
        size,
        on_idle: on_idle,
        on_unrecoverable_error: on_unrecoverable_error
      )
    end

    attr_reader :size

    def initialize(size, on_idle: nil, on_unrecoverable_error: nil)
      @size = size
      @on_idle = on_idle
      @on_unrecoverable_error = on_unrecoverable_error
      @available_capacity = size
      @running_execution_ids = Set.new
      @mutex = Mutex.new
    end

    def type
      self.class.name.demodulize.delete_suffix("Pool").underscore.to_sym
    end

    def post(execution)
      reserve_capacity!

      begin
        schedule(execution)
      rescue Exception
        restore_capacity
        raise
      end
    end

    def available_capacity
      mutex.synchronize { @available_capacity }
    end

    def idle?
      available_capacity.positive?
    end

    # Ids of the claimed executions whose jobs are running right now
    def running_execution_ids
      mutex.synchronize { @running_execution_ids.to_a }
    end

    private
      attr_reader :mutex, :on_idle, :on_unrecoverable_error

      def schedule(execution)
        raise NotImplementedError
      end

      def perform_execution(execution)
        track_running(execution) { wrap_in_app_executor { execution.perform } }
      rescue Exception => error
        handle_unrecoverable_error(error)
        handle_thread_error(error)
      ensure
        restore_capacity
      end

      def track_running(execution)
        mutex.synchronize { @running_execution_ids << execution.id }
        yield
      ensure
        mutex.synchronize { @running_execution_ids.delete(execution.id) }
      end

      def handle_unrecoverable_error(error)
        return unless error.is_a?(Processes::UnrecoverableError)

        # Only signal shutdown — do not join the worker from this pool thread,
        # or wait_for_termination during worker shutdown would deadlock.
        on_unrecoverable_error&.call
      end

      def reserve_capacity!
        mutex.synchronize do
          raise RuntimeError, "Execution pool is at capacity" if @available_capacity <= 0

          @available_capacity -= 1
        end
      end

      def restore_capacity
        should_notify = mutex.synchronize do
          @available_capacity += 1
          @available_capacity.positive?
        end

        on_idle&.call if should_notify
      end
  end
end
