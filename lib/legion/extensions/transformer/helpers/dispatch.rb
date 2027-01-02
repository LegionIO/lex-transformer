# frozen_string_literal: true

require 'securerandom'
require 'legion/data'
require 'legion/transport'
require 'legion/transport/messages/task'
require 'legion/extensions/transformer/transport/messages/message'
require 'legion/extensions/transformer/helpers/stage'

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
            return unavailable_task(task_id: payload[:task_id]) if payload[:task_id] && !Legion::Data.connected?

            transformer_check_dispatch!(envelope: payload)
            raise ArgumentError, 'transform task arguments must be a Hash' unless payload[:args].is_a?(Hash)

            options = payload.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id, :args)
            dispatch_hash(options: options, **)
          end

          def dispatch_hash(options:, stage: nil, task: nil, **)
            task ||= transform_task(task_id: options[:task_id], function_id: options[:function_id])
            return unavailable_task(task_id: options[:task_id]) if options[:task_id] && !task
            return send_task(**options) unless task

            stopped = transformer_stopped(task: task)
            return stopped if stopped

            stage ||= Legion::Extensions::Transformer::Helpers::Stage.new
            stopped = if stage.bound?
                        stage.prepare(args: options[:args], definition_version: options[:definition_version])
                      else
                        return unavailable_task(task_id: task[:id], reason: :stage_identity_mismatch) if bound_task?(task: task)

                        stage.prepare_legacy(task: task, options: options, message: destination_message(**options))
                      end
            return stopped if stopped

            stage.sending!
            stage.confirm(receipt: send_task(**options, stage: stage))
          rescue Legion::Transport::PublishRejected, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge,
                 Legion::Transport::TenantQuota::QuotaExceededError, Legion::Transport::Settings::ConfigurationError => e
            stage.rejected(error: e) if stage&.claimed?
            raise
          ensure
            stage&.recover
          end

          def bound_task?(task:, stored: nil, **)
            return true if task[:bound_submission_key]

            stored ||= json_load(task[:payload]) if task[:payload]
            Legion::Extensions::Transformer::Helpers::Stage.bound_payload?(stored: stored)
          end

          def unavailable_task(task_id:, reason: :stage_storage_unavailable, **)
            { success: false, status: task_status(name: :blocked), task_id: task_id, reason: reason, durable: false }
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
            stopped = fanout_stopped(task: task, task_id: payload[:task_id], function_id: payload[:function_id])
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
              dispatch = send_task(**child)
              return dispatch if dispatch.is_a?(Hash) && dispatch[:success] == false
            end
            task&.update(status: task_status(name: :multiplied), results: json_dump(items))
            log.info "[transformer] fanout handed off parent_id=#{payload[:task_id]} children=#{items.size}"
          end

          def fanout_stopped(task:, task_id:, function_id: nil, **)
            # Connected fanout persists each child even when there is no parent Task.
            if Legion::Data.connected? && !Legion::Extensions::Transformer::Helpers::Stage.storage_ready?(registered: function_id)
              return unavailable_task(task_id: task_id)
            end

            raise ArgumentError, 'transform task does not exist' if task_id && Legion::Data.connected? && !task
            return unless task
            return unavailable_task(task_id: task_id, reason: :stage_identity_mismatch) if bound_task?(task: task)

            transformer_stopped(task: task)
          end

          def send_task(**opts)
            log.info "[transformer] publishing task_id=#{opts[:task_id]} function_id=#{opts[:function_id]}"
            return opts[:stage].publish(task_id: opts[:task_id]) if opts[:stage].is_a?(Legion::Extensions::Transformer::Helpers::Stage)

            task = transform_task(task_id: opts[:task_id], function_id: opts[:function_id])
            return unavailable_task(task_id: opts[:task_id]) if opts[:task_id] && !task
            return unavailable_task(task_id: opts[:task_id], reason: :stage_identity_mismatch) if task && bound_task?(task: task)

            destination_message(**opts).publish!
          end

          def destination_message(**opts)
            options = opts.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id, :args)
            # Match the body on the wire. AMQP tables cannot encode Ruby schema classes.
            schema_fields = options.slice(:schema, :engine_options).compact.reject { |_, value| value == {} }
            options.merge!(json_load(json_dump(schema_fields))) unless schema_fields.empty?
            options[:runner_class] = options[:runner_class].name if options[:runner_class].is_a?(Module)
            return Legion::Extensions::Transformer::Transport::Messages::Message.new(**options) if Legion::Data.connected? && options[:function_id]

            route = options.fetch(:runner_routing_key)
            exchange = route.include?('.runners.') ? route.rpartition('.runners.').first : route.partition('.').first
            Legion::Transport::Messages::Task.new(**options, routing_key: route, exchange: exchange)
          end

          def validate_task_output(outcome:, bound: false, **)
            return outcome unless outcome[:success]
            if bound && outcome[:result].is_a?(Array)
              return { success: false, status: task_status(name: :transformer_validation_failed), errors: ['a bound mapping requires one object'] }
            end
            return outcome if outcome[:result].is_a?(Hash) || outcome[:result].is_a?(Array)

            log.warn '[transformer] task rejected because rendered arguments must be a Hash or an Array of Hashes'
            { success: false, status: task_status(name: :transformer_failed), error: 'transform output must be a Hash or an Array of Hashes' }
          end

          def transform_task(task_id:, function_id: nil, **)
            return unless task_id && Legion::Extensions::Transformer::Helpers::Stage.storage_ready?(registered: function_id)

            task_id = Integer(task_id, 10) if task_id.is_a?(String) && task_id.match?(/\A\d+\z/)
            return unless task_id.is_a?(Integer) && task_id.positive?

            Legion::Data::Model::Task.where(id: task_id).first
          end

          def update_transform_task(task:, values:, **)
            expected = Legion::Extensions::Transformer::Helpers::Stage.snapshot(task: task)
            change = Legion::Data::Model::Task.update_matching(expected_task: expected, values: values)
            return if change[:success] && change[:changed]

            unavailable_task(task_id: task[:id], reason: change[:reason] == :unavailable ? :stage_storage_unavailable : :stage_identity_mismatch)
          end

          def transformer_stopped(task:, **)
            status = task[:status]
            log.debug "[transformer] checking saved stage task_id=#{task[:id]} status=#{status}"
            eligible = status == task_status(name: :transformer_queued) || (status == task_status(name: :conditioner_queued) && !task[:bound_submission_key])
            return if eligible && !task[:cancelled_at]

            if eligible
              status = task_status(name: :cancelled)
              stopped = update_transform_task(task: task, values: { status: status })
              return stopped if stopped

              log.info "[transformer] task cancelled task_id=#{task[:id]}"
            end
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
