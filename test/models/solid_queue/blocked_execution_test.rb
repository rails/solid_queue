# frozen_string_literal: true

require "test_helper"

class SolidQueue::BlockedExecutionTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  class NonOverlappingJob < ApplicationJob
    limits_concurrency key: ->(job_result, **) { job_result }

    def perform(job_result)
    end
  end

  setup do
    @result = JobResult.create!(queue_name: "default")
  end

  teardown do
    SolidQueue::Job.destroy_all
    SolidQueue::Semaphore.delete_all
    JobResult.delete_all
  end

  test "release marks the job as failed and destroys the blocked row when the job class no longer resolves" do
    # Enqueue and consume the semaphore so the next job blocks.
    NonOverlappingJob.perform_later(@result)
    blocking_job = SolidQueue::Job.last
    NonOverlappingJob.perform_later(@result)
    blocked_job = SolidQueue::Job.last
    blocked = blocked_job.blocked_execution
    assert blocked, "expected the second job to be blocked"

    # Simulate the class being renamed/removed between deploys
    blocked_job.update_columns(class_name: "GoneJob")

    assert_difference -> { SolidQueue::BlockedExecution.count } => -1,
                     -> { SolidQueue::FailedExecution.count } => 1 do
      assert_nothing_raised do
        blocked.reload.release
      end
    end

    # No ready execution was promoted — the orphan is now surfaced as a failed execution.
    assert_nil SolidQueue::ReadyExecution.find_by(job_id: blocked_job.id)

    failed = SolidQueue::FailedExecution.find_by(job_id: blocked_job.id)
    assert failed, "expected a failed execution to be created for the orphan"
    assert_equal "SolidQueue::Job::ClassMissingError", failed.exception_class
    assert_match "GoneJob", failed.message
  end

  class KeyedJob < ApplicationJob
    limits_concurrency key: ->(key) { key }

    def perform(key)
    end
  end

  test "unblock skips keys whose semaphore is full so keys that sort after them still get released" do
    # Keys that sort first, each with a job holding the semaphore and another blocked behind it
    %w[ a b c ].each { |key| 2.times { KeyedJob.perform_later(key) } }

    # A key that sorts last, with a blocked job although its semaphore has been given back,
    # as when the job holding it finishes after the semaphore expired and was replaced
    KeyedJob.perform_later("z")
    holder = SolidQueue::Job.last
    KeyedJob.perform_later("z")
    freed = SolidQueue::Job.last
    assert freed.blocked?
    assert SolidQueue::Semaphore.signal(holder)

    SolidQueue::BlockedExecution.update_all(expires_at: 15.minutes.ago)

    # With a batch smaller than the number of full keys, only the full keys would be looked at
    assert_difference -> { SolidQueue::BlockedExecution.count } => -1, -> { SolidQueue::ReadyExecution.count } => +1 do
      SolidQueue::BlockedExecution.unblock(2)
    end

    assert_not freed.reload.blocked?
    assert_equal 3, SolidQueue::BlockedExecution.count
  end
end
