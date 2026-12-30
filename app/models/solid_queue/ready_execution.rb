# frozen_string_literal: true

module SolidQueue
  class ReadyExecution < Execution
    scope :queued_as, ->(queue_name) { where(queue_name: queue_name) }

    assumes_attributes_from_job

    class << self
      def claim(queue_list, limit, process_id)
        QueueSelector.new(queue_list, self).scoped_relations.flat_map do |queue_relation|
          select_and_lock(queue_relation, process_id, limit).tap do |locked|
            limit -= locked.size
          end
        end
      end

      def aggregated_count_across(queue_list)
        QueueSelector.new(queue_list, self).scoped_relations.map(&:count).sum
      end

      private
        def select_and_lock(queue_relation, process_id, limit)
          return [] if limit <= 0

          transaction do
            candidates = select_candidates(queue_relation, limit)
            lock_candidates(candidates, process_id)
          end
        end

        def select_candidates(queue_relation, limit)
          queue_relation.ordered.limit(limit).non_blocking_lock.pluck(:job_id, :id)
        end

        def lock_candidates(candidates, process_id)
          return [] if candidates.empty?

          execution_ids = candidates.to_h
          SolidQueue::ClaimedExecution.claiming(execution_ids.keys, process_id) do |claimed|
            ids_to_delete = claimed.map { |execution| execution_ids.fetch(execution.job_id) }
            where(id: ids_to_delete).delete_all
          end
        end


        def discard_jobs(job_ids)
          Job.unblock_next_blocked_jobs Job.where(id: job_ids)
          super
        end
    end
  end
end
