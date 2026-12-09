# frozen_string_literal: true

require "test_helper"
require_relative "plugin_testing"

class PluginAsyncTest < ActiveSupport::TestCase
  include PluginTesting

  # Based on the reproduction in https://github.com/rails/solid_queue/issues/838
  test "a job finishing within the shutdown timeout while puma stops is recorded as finished" do
    active_job = StoreResultJob.perform_later(:stop, pause: 1.second)
    job = SolidQueue::Job.find_by!(active_job_id: active_job.job_id)
    wait_while_with_timeout(5.seconds) { skip_active_record_query_cache { job.reload.claimed_execution.nil? } }

    terminate_process(@pid, signal: :TERM)

    skip_active_record_query_cache do
      assert_equal 1, JobResult.where(value: :stop, status: "completed").count
      assert job.reload.finished?
      assert_nil job.ready_execution
    end
  end

  private
    def solid_queue_mode
      :async
    end
end
