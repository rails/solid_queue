require "test_helper"

class SchedulerTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "recurring schedule (only static)" do
    recurring_tasks = { example_task: { class: "AddToBufferJob", schedule: "every hour", args: 42 } }
    scheduler = SolidQueue::Scheduler.new(recurring_tasks: recurring_tasks).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    process = SolidQueue::Process.first
    assert_equal "Scheduler", process.kind

    assert_metadata process, recurring_schedule: [ "example_task" ]
  ensure
    scheduler.stop
  end

  test "recurring schedule (only dynamic)" do
    SolidQueue::RecurringTask.create(
      key: "dynamic_task", static: false, class_name: "AddToBufferJob", schedule: "every second", arguments: [ 42 ]
    )
    scheduler = SolidQueue::Scheduler.new(recurring_tasks: {}, dynamic_tasks_enabled: true).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    process = SolidQueue::Process.first
    assert_equal "Scheduler", process.kind

    assert_metadata process, recurring_schedule: [ "dynamic_task" ]
  ensure
    scheduler.stop
  end

  test "recurring schedule (static + dynamic)" do
    SolidQueue::RecurringTask.create(
      key: "dynamic_task", static: false, class_name: "AddToBufferJob", schedule: "every second", arguments: [ 42 ]
    )

    recurring_tasks = { static_task: { class: "AddToBufferJob", schedule: "every hour", args: 42 } }

    scheduler = SolidQueue::Scheduler.new(recurring_tasks: recurring_tasks, dynamic_tasks_enabled: true).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    process = SolidQueue::Process.first
    assert_equal "Scheduler", process.kind

    assert_metadata process, recurring_schedule: [ "static_task", "dynamic_task" ]
  ensure
    scheduler.stop
  end

  test "dynamic tasks in DB are ignored when dynamic_tasks_enabled is false" do
    SolidQueue::RecurringTask.create!(
      key: "ignored_task", static: false, class_name: "AddToBufferJob", schedule: "every second", arguments: [ 42 ]
    )

    recurring_tasks = { static_task: { class: "AddToBufferJob", schedule: "every hour", args: 42 } }
    scheduler = SolidQueue::Scheduler.new(recurring_tasks: recurring_tasks).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    process = SolidQueue::Process.first
    assert_metadata process, recurring_schedule: [ "static_task" ]
  ensure
    scheduler.stop
  end

  test "run more than one instance of the scheduler with recurring tasks" do
    recurring_tasks = { example_task: { class: "AddToBufferJob", schedule: "every second", args: 42 } }
    schedulers = 2.times.collect do
      SolidQueue::Scheduler.new(recurring_tasks: recurring_tasks)
    end

    schedulers.each(&:start)
    wait_while_with_timeout(3.seconds) { SolidQueue::RecurringExecution.count < 2 }
    schedulers.each(&:stop)

    skip_active_record_query_cache do
      assert SolidQueue::RecurringExecution.count >= 2, "Expected at least 2 recurring executions, got #{SolidQueue::RecurringExecution.count}"
      assert_equal SolidQueue::Job.count, SolidQueue::RecurringExecution.count
      run_at_times = SolidQueue::RecurringExecution.all.map(&:run_at).sort
      0.upto(run_at_times.length - 2) do |i|
        time_diff = run_at_times[i + 1] - run_at_times[i]
        assert_in_delta 1, time_diff, 0.001, "Expected run_at times to be 1 second apart, got #{time_diff}. All run_at times: #{run_at_times.inspect}"
      end
    end
  end

  test "dynamic task actually enqueues jobs" do
    SolidQueue::RecurringTask.create!(
      key: "dynamic_enqueue_task", static: false, class_name: "AddToBufferJob", schedule: "every second", arguments: [ 42 ]
    )

    scheduler = SolidQueue::Scheduler.new(recurring_tasks: {}, dynamic_tasks_enabled: true, polling_interval: 0.1).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)
    wait_while_with_timeout(3.seconds) { SolidQueue::Job.count < 1 }

    skip_active_record_query_cache do
      assert SolidQueue::Job.count >= 1, "Expected at least one job to be enqueued by the dynamic task"
      assert_equal SolidQueue::Job.count, SolidQueue::RecurringExecution.count
    end
  ensure
    scheduler&.stop
  end

  test "updates metadata after adding dynamic task post-start" do
    scheduler = SolidQueue::Scheduler.new(recurring_tasks: {}, dynamic_tasks_enabled: true, polling_interval: 0.1).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    skip_active_record_query_cache do
      process = SolidQueue::Process.first
      assert_empty process.metadata

      SolidQueue::RecurringTask.create!(
        key: "new_dynamic_task",
        static: false,
        class_name: "AddToBufferJob",
        schedule: "every second",
        arguments: [ 42 ]
      )

      wait_while_with_timeout(3.seconds) { process.reload.metadata.empty? }
      assert_metadata process, recurring_schedule: [ "new_dynamic_task" ]
    end
  ensure
    scheduler&.stop
  end

  test "updates metadata after removing dynamic task post-start" do
    old_dynamic_task = SolidQueue::RecurringTask.create!(
      key: "old_dynamic_task",
      static: false,
      class_name: "AddToBufferJob",
      schedule: "every second",
      arguments: [ 42 ]
    )

    scheduler = SolidQueue::Scheduler.new(recurring_tasks: {}, dynamic_tasks_enabled: true, polling_interval: 0.1).tap(&:start)

    wait_for_registered_processes(1, timeout: 1.second)

    skip_active_record_query_cache do
      process = SolidQueue::Process.first
      assert_metadata process, recurring_schedule: [ "old_dynamic_task" ]

      old_dynamic_task.destroy

      wait_while_with_timeout(3.seconds) { process.reload.metadata.present? }
      assert_empty process.metadata
    end
  ensure
    scheduler&.stop
  end

  test "reschedules a dynamic task recreated with the same key" do
    recurring_schedule = nil
    travel_to Time.zone.local(2026, 8, 25, 10, 15) do
      SolidQueue.schedule_recurring_task(
        "dynamic_task",
        class: "AddToBufferJob",
        schedule: "every hour",
        args: [ 42 ]
      )
      original_task = SolidQueue::RecurringTask.find_by!(key: "dynamic_task")
      recurring_schedule = SolidQueue::Scheduler::RecurringSchedule.new({}, dynamic_tasks_enabled: true)
      recurring_schedule.schedule_tasks
      original_scheduled_task = recurring_schedule.scheduled_tasks.fetch(original_task.id)

      SolidQueue.unschedule_recurring_task("dynamic_task")
      SolidQueue.schedule_recurring_task(
        "dynamic_task",
        class: "AddToBufferJob",
        schedule: "every day",
        args: [ 42 ]
      )
      replacement_task = SolidQueue::RecurringTask.find_by!(key: "dynamic_task")

      recurring_schedule.reschedule_dynamic_tasks
      replacement_scheduled_task = recurring_schedule.scheduled_tasks.fetch(replacement_task.id)

      assert_instance_of Concurrent::CancelledOperationError, original_scheduled_task.reason
      assert_not_same original_scheduled_task, replacement_scheduled_task
      assert_in_delta replacement_task.next_time - Time.current, replacement_scheduled_task.initial_delay, 0.1

      recurring_schedule.send(:schedule_next_run, original_task, run_at: original_task.next_time)
      assert_equal [ replacement_task.id ], recurring_schedule.scheduled_tasks.keys
      assert_same replacement_scheduled_task, recurring_schedule.scheduled_tasks.fetch(replacement_task.id)
    end
  ensure
    recurring_schedule&.unschedule_tasks
  end

  test "does not reschedule a dynamic task updated in place" do
    recurring_schedule = nil
    # Away from the top of the hour, so the task can't run between the two lookups
    travel_to Time.zone.local(2026, 8, 25, 10, 15) do
      task = SolidQueue::RecurringTask.create!(
        key: "dynamic_task",
        static: false,
        class_name: "AddToBufferJob",
        schedule: "every hour",
        arguments: [ 42 ]
      )
      recurring_schedule = SolidQueue::Scheduler::RecurringSchedule.new({}, dynamic_tasks_enabled: true)
      recurring_schedule.schedule_tasks
      scheduled_task = recurring_schedule.scheduled_tasks.fetch(task.id)

      task.update!(schedule: "every day")
      recurring_schedule.reschedule_dynamic_tasks

      assert_same scheduled_task, recurring_schedule.scheduled_tasks.fetch(task.id)
    end
  ensure
    recurring_schedule&.unschedule_tasks
  end

  class AsyncAdapterJob < ApplicationJob
    self.queue_adapter = :async

    def perform
    end
  end

  test "catches up every run missed within the catch-up period" do
    scheduler = nil
    travel_to Time.zone.local(2026, 8, 25, 10, 2, 30) do
      recurring_tasks = { every_minute_task: { class: "AddToBufferJob", schedule: "every minute" } }
      scheduler = SolidQueue::Scheduler.new(recurring_tasks: recurring_tasks, catch_up_period: 180).tap(&:start)

      wait_for(timeout: 5.seconds) { SolidQueue::RecurringExecution.count == 3 }

      skip_active_record_query_cache do
        run_times = [ 0, 1, 2 ].map { |minute| Time.zone.local(2026, 8, 25, 10, minute) }
        assert_equal run_times, SolidQueue::RecurringExecution.order(:run_at).pluck(:run_at)
      end
    end
  ensure
    scheduler&.stop
  end

  test "does not catch up a run that was already enqueued" do
    recurring_schedules = []
    travel_to Time.zone.local(2026, 8, 25, 10, 2) do
      recurring_schedules << hourly_schedule(catch_up_period: 5.minutes).tap(&:schedule_tasks)
      wait_for { SolidQueue::RecurringExecution.any? }
      recurring_schedules.first.unschedule_tasks

      recurring_schedules << hourly_schedule(catch_up_period: 5.minutes).tap(&:schedule_tasks)

      assert_in_delta 58.minutes, recurring_schedules.last.scheduled_tasks.values.first.initial_delay, 1
      skip_active_record_query_cache { assert_equal 1, SolidQueue::Job.count }
    end
  ensure
    recurring_schedules.each(&:unschedule_tasks)
  end

  test "catches up a run due the moment the scheduler starts" do
    assert_first_run_delay 0, at: Time.zone.local(2026, 8, 25, 10), catch_up_period: 5.minutes
  end

  test "does not catch up a run older than the catch-up period" do
    assert_first_run_delay 50.minutes, at: Time.zone.local(2026, 8, 25, 10, 10), catch_up_period: 5.minutes
  end

  test "does not catch up a missed run without a catch-up period" do
    assert_first_run_delay 58.minutes, at: Time.zone.local(2026, 8, 25, 10, 2)
  end

  test "does not catch up a task whose job uses another adapter" do
    assert_first_run_delay 58.minutes, at: Time.zone.local(2026, 8, 25, 10, 2), catch_up_period: 5.minutes, job_class: AsyncAdapterJob
  end

  test "does not catch up when finished jobs are not preserved" do
    previous, SolidQueue.preserve_finished_jobs = SolidQueue.preserve_finished_jobs, false

    assert_first_run_delay 58.minutes, at: Time.zone.local(2026, 8, 25, 10, 2), catch_up_period: 5.minutes
  ensure
    SolidQueue.preserve_finished_jobs = previous
  end

  private
    def hourly_schedule(job_class: AddToBufferJob, **options)
      tasks = { hourly_task: { class: job_class.name, schedule: "every hour" } }
      SolidQueue::Scheduler::RecurringSchedule.new(tasks, **options)
    end

    def assert_first_run_delay(delay, at:, **options)
      recurring_schedule = nil
      travel_to at do
        recurring_schedule = hourly_schedule(**options).tap(&:schedule_tasks)

        assert_in_delta delay, recurring_schedule.scheduled_tasks.values.first.initial_delay, 1
      end
    ensure
      recurring_schedule&.unschedule_tasks
    end
end
