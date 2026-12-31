# frozen_string_literal: true

require "test_helper"
require "puma"
require "puma/launcher"
require "puma/plugin/solid_queue"

class PumaPluginTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  class ClosedOutputLogWriter
    def initialize(error)
      @error = error
    end

    def log(...)
      raise @error
    end
  end

  [ Errno::EIO, Errno::EPIPE, Errno::EBADF ].each do |error|
    test "monitor still stops the process when shutdown logging fails with #{error}" do
      plugin = Puma::Plugins.find("solid_queue").new
      plugin.instance_variable_set(:@log_writer, ClosedOutputLogWriter.new(error))

      plugin.stubs(:puma_dead?).returns(true)
      Process.expects(:kill).with(:INT, Process.pid)

      plugin.send(:monitor, :puma_dead?, "Detected Puma has gone away, stopping Solid Queue...")
    end
  end

  test "stop solid queue's supervisor right after forking it" do
    # The fork starts out with this handler, just as it does with Puma's, and
    # ignores INT until the supervisor registers its own
    previous_handler = trap(:INT) { }

    events = Puma::Events.new
    plugin = Puma::Plugins.find("solid_queue").new
    plugin.start(stub(log_writer: Puma::LogWriter.null, events: events, options: {}))

    events.fire_after_booted!
    Timeout.timeout(10) { events.fire_after_stopped! }

    assert_not process_exists?(plugin.solid_queue_pid)
  ensure
    trap(:INT, previous_handler)
    terminate_process(plugin.solid_queue_pid) if process_exists?(plugin.solid_queue_pid)
  end
end
