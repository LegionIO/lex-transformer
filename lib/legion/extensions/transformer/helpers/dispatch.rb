# frozen_string_literal: true

require 'securerandom'
require 'legion/data'
require 'legion/transport'
require 'legion/transport/messages/task'
require 'legion/extensions/transformer/transport/messages/message'

module Legion
  module Extensions
    module Transformer
      module Helpers
        # Keep the original Ruby dispatch methods out of the host's runner discovery.
        module Dispatch
          include Legion::JSON::Helper

          def render_transformation(transformation, payload, engine: nil, engine_options: {}, **)
            outcome = Legion::Extensions::Transformer::Client.new.transform(
              transformation: transformation, payload: payload, engine: engine, engine_options: engine_options
            )
            outcome[:success] ? outcome.fetch(:result) : outcome
          end

          def dispatch_transformed(payload, **)
            return dispatch_multiplied(payload) if payload[:args].is_a?(Array)

            transformer_check_dispatch!(envelope: payload)
            raise ArgumentError, 'transform task arguments must be a Hash' unless payload[:args].is_a?(Hash)

            task = transform_task(task_id: payload[:task_id])
            stopped = transformer_stopped(task: task) if task
            return stopped if stopped

            log.debug "[transformer] preparing handoff task_id=#{payload[:task_id]} function_id=#{payload[:function_id]}"
            options = payload.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id, :args)
            if task
              stored = task[:payload]
              stored = json_load(stored) if stored.is_a?(String)
              stored = {} unless stored.is_a?(Hash)
              stored = if stored.key?(:message_type) && stored[:options].is_a?(Hash)
                         stored.merge(options: stored[:options].merge(options))
                       else
                         stored.merge(options)
                       end
              task.update(status: task_status(name: :queued), function_args: json_dump(options[:args]), payload: json_dump(stored))
            end
            send_task(**options)
          end

          def dispatch_multiplied(payload, **)
            transformer_check_dispatch!(envelope: payload)
            items = payload.fetch(:args)
            raise ArgumentError, 'fanout requires an Array of Hashes' unless items.is_a?(Array) && items.all?(Hash)

            depth = Integer(payload.fetch(:depth, 0)) + 1
            max_depth = settings[:execution].fetch(:max_depth)
            raise ArgumentError, "fanout depth exceeds #{max_depth}" if depth > max_depth

            max_fanout = settings[:execution].fetch(:max_fanout)
            raise ArgumentError, 'transformer execution.max_fanout must be a positive Integer' unless max_fanout.is_a?(Integer) && max_fanout.positive?
            raise ArgumentError, "transform output exceeds max_fanout #{max_fanout}" if items.length > max_fanout

            task = transform_task(task_id: payload[:task_id])
            stopped = transformer_stopped(task: task) if task
            return stopped if stopped

            metadata = payload.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id).except(:task_id, :message_id)
            items.each do |args|
              child = metadata.merge(parent_id: payload[:task_id], master_id: payload[:master_id] || payload[:task_id],
                                     depth: depth, args: args, message_id: SecureRandom.uuid)
              if Legion::Data.connected?
                row = Legion::Data::Model::Task.create(
                  child.slice(*Legion::Data::Model::Task.columns).merge(
                    status: task_status(name: :queued), function_args: json_dump(args), payload: json_dump(child)
                  )
                )
                child[:task_id] = row.pk
              end
              send_task(**child)
            end
            task&.update(status: task_status(name: :multiplied), results: json_dump(items))
            log.info "[transformer] fanout handed off parent_id=#{payload[:task_id]} children=#{items.size}"
          end

          def send_task(**opts)
            log.info "[transformer] publishing task_id=#{opts[:task_id]} function_id=#{opts[:function_id]}"
            options = opts.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id, :args)
            # Match the body on the wire. AMQP tables cannot encode Ruby schema classes.
            schema_fields = options.slice(:schema, :engine_options).compact.reject { |_, value| value == {} }
            options.merge!(json_load(json_dump(schema_fields))) unless schema_fields.empty?
            options[:runner_class] = options[:runner_class].name if options[:runner_class].is_a?(Module)
            return Legion::Extensions::Transformer::Transport::Messages::Message.new(**options).publish! if Legion::Data.connected? && options[:function_id]

            route = options.fetch(:runner_routing_key)
            exchange = route.include?('.runners.') ? route.rpartition('.runners.').first : route.partition('.').first
            Legion::Transport::Messages::Task.new(**options, routing_key: route, exchange: exchange).publish!
          end

          def validate_task_output(outcome:, **)
            return outcome unless outcome[:success]
            return outcome if outcome[:result].is_a?(Hash) || outcome[:result].is_a?(Array)

            log.warn '[transformer] task rejected because rendered arguments must be a Hash or an Array of Hashes'
            { success: false, status: task_status(name: :transformer_failed), error: 'transform output must be a Hash or an Array of Hashes' }
          end

          def transform_task(task_id:, **)
            return unless Legion::Data.connected? && task_id

            Legion::Data::Model::Task[task_id] || raise(ArgumentError, "task #{task_id} does not exist")
          end

          def transformer_stopped(task:, **)
            status = task[:status]
            log.debug "[transformer] checking saved stage task_id=#{task[:id]} status=#{status}"
            if task[:cancelled_at] && !task_terminal_status?(status: status)
              status = task_status(name: :cancelled)
              task.update(status: status)
              log.info "[transformer] task cancelled task_id=#{task[:id]}"
            end
            return unless task_terminal_status?(status: status) || status == task_status(name: :running) || status == 'running'

            successful_statuses = [task_status(name: :completed), task_status(name: :multiplied), 'completed', 'complete', 'multiplied']
            { success: successful_statuses.include?(status),
              status: status, task_id: task[:id], duplicate: true, durable: false }
          end

          def transformer_check_dispatch!(envelope:, **)
            target_id = Legion::Data.connected? && envelope[:function_id]
            explicit_target = envelope[:function].is_a?(String) && !envelope[:function].strip.empty? &&
                              envelope[:runner_routing_key].is_a?(String) && !envelope[:runner_routing_key].strip.empty?
            raise ArgumentError, 'target function_id or explicit function and runner_routing_key is required' unless target_id || explicit_target

            max_depth = settings[:execution].fetch(:max_depth)
            raise ArgumentError, 'transformer execution.max_depth must be a positive Integer' unless max_depth.is_a?(Integer) && max_depth.positive?
            raise ArgumentError, "task depth exceeds #{max_depth}" if Integer(envelope.fetch(:depth, 0)) > max_depth
          end
        end
      end
    end
  end
end
