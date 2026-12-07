# frozen_string_literal: true

module SolidQueue
  class Scheduler::RecurringSchedule
    include AppExecutor

    attr_reader :scheduled_tasks

    def initialize(static_tasks, dynamic_tasks_enabled: false, catch_up_period: 0)
      @static_tasks = Array(static_tasks).map { |task| RecurringTask.wrap(task) }.select(&:valid?)
      @dynamic_tasks_enabled = dynamic_tasks_enabled
      @catch_up_period = catch_up_period

      @schedule_lock = Mutex.new
      @scheduled_tasks = Concurrent::Hash.new
    end

    def configured_tasks
      static_tasks + dynamic_tasks
    end

    def empty?
      scheduled_tasks.empty? && dynamic_tasks.empty?
    end

    def schedule_tasks
      wrap_in_app_executor do
        persist_static_tasks
        reload_static_tasks
        reload_dynamic_tasks
      end

      schedule_lock.synchronize do
        configured_tasks.each { |task| schedule_task(task, run_at: task.first_time_within(catch_up_period)) }
      end
    end

    def unschedule_tasks
      schedule_lock.synchronize do
        scheduled_tasks.values.each(&:cancel)
        scheduled_tasks.clear
      end
    end

    def task_keys
      configured_tasks.map(&:key)
    end

    def reschedule_dynamic_tasks
      wrap_in_app_executor do
        reload_dynamic_tasks

        schedule_lock.synchronize do
          schedule_created_dynamic_tasks
          unschedule_deleted_dynamic_tasks
        end
      end
    end

    private
      attr_reader :static_tasks, :schedule_lock, :catch_up_period

      def static_task_keys
        static_tasks.map(&:key)
      end

      def dynamic_tasks
        @dynamic_tasks ||= load_dynamic_tasks
      end

      def dynamic_tasks_enabled?
        @dynamic_tasks_enabled
      end

      # Scheduled tasks are tracked by record id, so a dynamic task that's deleted and
      # created again with the same key is unscheduled and scheduled as a new one.
      def schedule_created_dynamic_tasks
        dynamic_tasks.reject { |task| scheduled_tasks.key?(task.id) }.each { |task| schedule_task(task) }
      end

      def unschedule_deleted_dynamic_tasks
        (scheduled_tasks.keys - static_tasks.map(&:id) - dynamic_tasks.map(&:id)).each do |id|
          scheduled_tasks.delete(id).cancel
        end
      end

      def schedule_task(task, run_at: task.next_time)
        scheduled_tasks[task.id] = schedule(task, run_at: run_at)
      end

      def persist_static_tasks
        RecurringTask.static.where.not(key: static_task_keys).delete_all
        RecurringTask.create_or_update_all static_tasks
      end

      def reload_static_tasks
        @static_tasks = RecurringTask.static.where(key: static_task_keys).to_a
      end

      def reload_dynamic_tasks
        @dynamic_tasks = load_dynamic_tasks
      end

      def load_dynamic_tasks
        dynamic_tasks_enabled? ? RecurringTask.dynamic.to_a : []
      end

      def schedule(task, run_at: task.next_time)
        delay = [ (run_at - Time.current).to_f, 0.1 ].max

        scheduled_task = Concurrent::ScheduledTask.new(delay, args: [ task, run_at ]) do |thread_task, thread_task_run_at|
          schedule_next_run(thread_task, run_at: thread_task.next_time_after(thread_task_run_at))

          wrap_in_app_executor do
            thread_task.enqueue(at: thread_task_run_at)
          end
        end

        scheduled_task.add_observer do |_, _, error|
          # Don't notify on task cancellation before execution, as this will happen normally
          # as part of unloading tasks
          handle_thread_error(error) if error && !error.is_a?(Concurrent::CancelledOperationError)
        end

        scheduled_task.tap(&:execute)
      end

      # Only schedule the next run if the task wasn't unscheduled in the meantime
      def schedule_next_run(task, run_at:)
        schedule_lock.synchronize do
          schedule_task(task, run_at: run_at) if scheduled_tasks.key?(task.id)
        end
      end
  end
end
