# frozen_string_literal: true

module ActiveJob
  module ConcurrencyControls
    extend ActiveSupport::Concern

    DEFAULT_CONCURRENCY_GROUP = ->(*) { self.class.name }
    CONCURRENCY_ON_CONFLICT_BEHAVIOUR = %i[ block discard ]

    included do
      class_attribute :concurrency_key, instance_accessor: false
      class_attribute :concurrency_group, default: DEFAULT_CONCURRENCY_GROUP, instance_accessor: false

      class_attribute :concurrency_limit
      class_attribute :concurrency_duration, default: SolidQueue.default_concurrency_control_period
      class_attribute :concurrency_on_conflict, default: :block
    end

    class_methods do
      def limits_concurrency(key:, to: 1, group: DEFAULT_CONCURRENCY_GROUP, duration: SolidQueue.default_concurrency_control_period, on_conflict: :block)
        self.concurrency_key = key
        self.concurrency_limit = to
        self.concurrency_group = group
        self.concurrency_duration = duration
        self.concurrency_on_conflict = on_conflict.presence_in(CONCURRENCY_ON_CONFLICT_BEHAVIOUR) || :block
      end
    end

    def concurrency_key
      if self.class.concurrency_key
        param = compute_concurrency_parameter(self.class.concurrency_key)

        case param
        when ActiveRecord::Base
          [ concurrency_group, param.class.name, param.id ]
        else
          [ concurrency_group, param ]
        end.compact.join("/")
      end
    end

    def concurrency_limited?
      concurrency_key.present?
    end

    private
      def concurrency_group
        compute_concurrency_parameter(self.class.concurrency_group)
      end

      def compute_concurrency_parameter(option)
        case option
        when String, Symbol
          option.to_s
        when Proc
          if keyword_arguments?(arguments.last)
            instance_exec(*arguments[0...-1], **arguments.last, &option)
          else
            instance_exec(*arguments, &option)
          end
        end
      end

      # Rails 8.2 keeps a job's keyword arguments in a Hash subclass. Earlier versions
      # flag the hash instead, so that Ruby passes it as keywords when it's splatted.
      def keyword_arguments?(argument)
        defined?(ActiveJob::Arguments::KeywordArguments) && argument.is_a?(ActiveJob::Arguments::KeywordArguments)
      end
  end
end
