# frozen_string_literal: true

require 'legion/extensions/transformer/client'
require 'legion/extensions/transformer/helpers/dispatch'

module Legion
  module Extensions
    module Transformer
      module Runners
        module Transform
          # Host helpers are optional for standalone SDK loading; autobuild
          # supplies this same native mixin when the host loads the extension.
          include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)
          extend Legion::Extensions::Transformer::Runners::Transform

          include Legion::Settings::Helper
          include Legion::Transport::Task::Protocol::Helper
          include Legion::Logging::Helper
          include Legion::Extensions::Transformer::Helpers::Dispatch

          def transform(transformation: nil, engine: nil, schema: nil, engine_options: {}, name: nil, steps: nil, **payload)
            log.info "[transformer] stage starting task_id=#{payload[:task_id]} function_id=#{payload[:function_id]}"
            task = transform_task(task_id: payload[:task_id], function_id: payload[:function_id])
            stopped = transformer_stopped(task: task) if task
            return stopped if stopped

            request = { transformation: transformation, engine: engine, schema: schema, engine_options: engine_options, name: name, steps: steps }
            stage = Legion::Extensions::Transformer::Helpers::Stage.new
            refused = stage.admit(task: task, packet: payload, request: request)
            return refused if refused

            if stage.bound?
              payload = stage.input
              request = stage.request
              transformer_check_dispatch!(envelope: payload)
            end
            context = payload[:args].is_a?(Hash) ? payload[:args].merge(payload) : payload
            outcome = Legion::Extensions::Transformer::Client.new.transform(payload: context, **request)
            outcome = validate_task_output(outcome: outcome, bound: stage.bound?)
            unless outcome[:success]
              log.warn "[transformer] stage refused task_id=#{payload[:task_id]} status=#{outcome[:status]}"
              return stage.settle(outcome: outcome) if stage.bound?

              stopped = update_transform_task(task: task, values: { status: outcome.fetch(:status), results: json_dump(outcome) }) if task
              return stopped if stopped

              return outcome.merge(task_id: payload[:task_id], durable: false)
            end

            # The mapping digest describes this render. A saved source revision belongs to the task.
            version = stage.input.to_h.fetch(:definition_version, outcome.fetch(:definition_version))
            envelope = payload.merge(args: outcome.fetch(:result), definition_version: version,
                                     engine: engine, schema: schema, engine_options: engine_options)
            dispatch = dispatch_transformed(envelope, stage: stage, task: task)
            return dispatch if dispatch.is_a?(Hash) && (dispatch[:duplicate] || dispatch[:success] == false)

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
        end
      end
    end
  end
end
