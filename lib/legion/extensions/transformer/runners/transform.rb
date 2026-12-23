# frozen_string_literal: true

require 'legion/extensions/transformer/client'
require 'legion/extensions/transformer/helpers/dispatch'

module Legion
  module Extensions
    module Transformer
      module Runners
        module Transform
          extend self

          include Legion::Settings::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::Logging::Helper
          include Legion::Extensions::Transformer::Helpers::Dispatch

          def transform(transformation: nil, engine: nil, schema: nil, engine_options: {}, name: nil, steps: nil, **payload)
            task = transform_task(task_id: payload[:task_id])
            stopped = transformer_stopped(task: task) if task
            return stopped if stopped

            context = payload[:args].is_a?(Hash) ? payload[:args].merge(payload) : payload
            outcome = Legion::Extensions::Transformer::Client.new.transform(
              payload: context, transformation: transformation, engine: engine, schema: schema, engine_options: engine_options, name: name, steps: steps
            )
            outcome = validate_task_output(outcome: outcome)
            unless outcome[:success]
              stopped = transformer_stopped(task: task.refresh) if task
              return stopped if stopped

              task&.update(status: outcome.fetch(:status), results: Legion::JSON.dump(outcome))
              return outcome.merge(task_id: payload[:task_id], durable: false)
            end

            envelope = payload.merge(args: outcome.fetch(:result), definition_version: outcome.fetch(:definition_version),
                                     engine: engine, schema: schema, engine_options: engine_options)
            dispatch = dispatch_transformed(envelope)
            return dispatch if dispatch.is_a?(Hash) && dispatch[:duplicate]

            payload.merge(outcome).merge(args: envelope[:args], task_id: payload[:task_id], durable: false)
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'transformer.transform', task_id: payload[:task_id])
            raise
          end

          def transform_chain(steps:, **payload)
            outcome = Legion::Extensions::Transformer::Client.new.transform_chain(steps: steps, payload: payload)
            return outcome unless outcome[:success]

            outcome.fetch(:result).merge(success: true)
          end

          private

          def validate_task_output(outcome:)
            return outcome unless outcome[:success]
            return outcome if outcome[:result].is_a?(Hash) || outcome[:result].is_a?(Array)

            log.warn '[transformer] task rejected because rendered arguments must be a Hash or an Array of Hashes'
            { success: false, status: task_status(name: :transformer_failed), error: 'transform output must be a Hash or an Array of Hashes' }
          end
        end
      end
    end
  end
end
