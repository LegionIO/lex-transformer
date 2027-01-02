# frozen_string_literal: true

require 'time'
require 'legion/transport'
require 'legion/transport/exchanges/task'
require 'legion/extensions/transformer/helpers/stage_graph'
require 'legion/extensions/transformer/transport/messages/message'

module Legion
  module Extensions
    module Transformer
      module Helpers
        # A delivery owns only the snapshots it won. Never reload a row to acquire
        # another worker's dispatching state, even on a late error.
        class Stage
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          extend Legion::Logging::Helper
          include Legion::Transport::Task::Protocol::Helper

          COMMITMENTS = %i[entry_binding relationship_snapshot target_revision bound_submission_key conditioner_publication transformer_publication].freeze
          LINEAGE = %i[function_id relationship_id parent_id master_id tenant_id depth].freeze
          INPUT = (Legion::Transport::Task::Protocol::METADATA_FIELDS + %i[runner_id transformation conditions function_args results args]).freeze
          IDENTITY = %i[message_id correlation_id exchange routing_key].freeze

          attr_reader :input, :request

          def self.snapshot(task:, **)
            task.values.slice(*Legion::Data::Model::Task::BOUND_TASK_FIELDS, :bound_submission_key, :idempotency_key,
                              :task_delay, :execution_token, :attempt_id, :deadline_at)
          end

          def admit(task:, packet:, request:, **)
            @id = packet[:task_id]
            candidate = candidate?(packet: packet)
            return blocked(reason: :stage_storage_unavailable) if !task && (candidate || (@id && Legion::Data.connected?))
            return unless task

            @original = self.class.snapshot(task: task)
            @dispatch = stored(row: @original)
            unless managed?(candidate: candidate, packet: packet)
              return blocked unless legacy_input?(packet: packet, request: request)

              return
            end
            return blocked(reason: :stage_storage_unavailable) unless self.class.storage_ready?(graph: true)

            validate_bound(packet: packet, request: request)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_transform_stage, task_id: @id)
            blocked
          end

          def validate_bound(packet:, request:, **)
            return blocked unless @dispatch.is_a?(Hash) && @dispatch[:options].is_a?(Hash)
            return blocked unless @dispatch[:relationship_snapshot].is_a?(Hash)
            return blocked unless saved_stage? && original_packet?(packet: packet, request: request)
            return blocked unless binding_valid? && bound_lineage? && original_arguments? && eligible?

            @graph = Legion::Extensions::Transformer::Helpers::StageGraph.snapshot(binding: @dispatch[:entry_binding])
            return blocked unless @graph

            @target = Legion::Extensions::Transformer::Helpers::StageGraph.destination(graph: @graph, task: @original, parent: @parent, dispatch: @dispatch)
            blocked unless @target
          end

          def bound?(**)
            !@target.nil?
          end

          def legacy_input?(packet:, request:, **)
            return true unless @dispatch.is_a?(Hash)

            saved = @dispatch.key?(:message_type) ? @dispatch[:options] : @dispatch
            return false unless saved.is_a?(Hash)
            return false unless saved.fetch(:local_operation, false) == false
            return true unless saved.key?(:transformation)
            return false unless request[:name].nil? && request[:steps].nil?

            source = @dispatch.slice(:schedule_id, :occurrence_id, :definition_version, :chain_id, :tenant_id, :function_id, :function, :runner_class)
            return false unless saved.slice(*source.keys).eql?(source)

            expected = { task_id: @id, engine: nil, schema: nil, engine_options: {} }.merge(saved.slice(*INPUT))
            expected.delete(:conditions) if @dispatch[:message_type] == 'subtask'
            supplied = json_load(json_dump(packet.slice(*INPUT).merge(request.except(:name, :steps))))
            # Subscription can fill absent IDs from the AMQP properties.
            supplied = supplied.except(*(%i[message_id correlation_id] - expected.keys))
            return false unless supplied.eql?(expected)
            return false if @original[:function_args] && !json_load(@original[:function_args]).eql?(supplied[:args])

            lineage = { depth: 0 }.merge(packet.slice(*LINEAGE))
            @input = saved
            @original.slice(*LINEAGE).compact.all? { |key, value| lineage[key].eql?(value) }
          end

          def candidate?(packet:, **)
            return true if packet.keys.intersect?(COMMITMENTS + %i[trigger_function_id trigger_runner_id])

            lineage = packet.keys.intersect?(%i[parent_id master_id relationship_id chain_id])
            return true if packet.key?(:task_protocol_version) && (lineage || packet.key?(:task_id))

            lineage && %i[function_id runner_id function_args].all? { |field| packet.key?(field) }
          end

          # Scheduler saves the root envelope flat before assigning its Task ID.
          def flat_root?(**)
            @dispatch.is_a?(Hash) && @dispatch[:transformation] && !@dispatch.key?(:message_type) &&
              @original.values_at(:parent_id, :master_id, :relationship_id).all?(&:nil?)
          end

          def managed?(candidate:, packet:, **)
            return true if @original[:bound_submission_key] || packet.keys.intersect?(COMMITMENTS)
            return true if self.class.bound_payload?(stored: @dispatch)
            return false if !candidate || flat_root?

            return true unless @dispatch.is_a?(Hash) && %w[transform subtask].include?(@dispatch[:message_type])

            # Unbound Tasker children predate the prepared exchange and message identity.
            options = @dispatch[:options]
            return true unless options.is_a?(Hash) && !options.keys.intersect?(%i[exchange task_id type])
            return true unless LINEAGE.all? { |key| options[key].eql?(@original[key]) && packet[key].eql?(@original[key]) }

            @original.values_at(:parent_id, :master_id).compact.uniq.any? do |id|
              bound_ancestor?(id: id)
            end
          end

          def self.bound_payload?(stored:, **)
            return false unless stored.is_a?(Hash)
            return true if stored.keys.intersect?(COMMITMENTS)

            stored[:message_type] == 'transform' && stored[:options].is_a?(Hash) && stored[:options].keys.intersect?(%i[exchange type])
          end

          def bound_ancestor?(id:, **)
            row = related_task(id: id)
            payload = stored(row: row)
            !row || row[:bound_submission_key] || self.class.bound_payload?(stored: payload)
          end

          def self.storage_ready?(graph: false, registered: false, **)
            return false unless Legion::Data.connected? && !Legion::Data::Connection.fallback_active?

            loaded = Array(Legion::Data::Models.loaded_models)
            return false unless loaded.include?('task')
            return false if (registered || graph) && !(%w[function runner extension] - loaded).empty?
            return false if graph && !(%w[chain relationship] - loaded).empty?

            # The inventory can survive a reconnect with model autoload disabled.
            models = [Legion::Data::Model::Task]
            models.push(Legion::Data::Model::Function, Legion::Data::Model::Runner, Legion::Data::Model::Extension) if registered || graph
            models.push(Legion::Data::Model::Chain, Legion::Data::Model::Relationship) if graph
            models.all? do |model|
              Legion::Data::Models.validate_shared_binding!(model: model)
            rescue ::Sequel::Error => e
              raise unless e.instance_of?(::Sequel::Error)

              handle_exception(e, level: :warn, operation: :validate_transform_storage, model: model.name)
              false
            end
          end

          def related_task(id:, **)
            return unless id.is_a?(Integer) && id.positive?

            task = Legion::Data::Model::Task.where(id: id).first
            self.class.snapshot(task: task) if task
          end

          def stored(row:, **)
            json_load(row[:payload]) if row && row[:payload]
          end

          def saved_stage?(**)
            options = @dispatch[:options]
            type = Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:transform)
            exchange = Legion::Transport::Exchanges::Task.declaration(tenant_id: @original[:tenant_id])[:name]
            expected = { type: type, routing_key: task_route(name: :transform), exchange: exchange, task_id: @id, message_id: @id }
            return false unless @dispatch[:message_type] == type && options.slice(*expected.keys).eql?(expected)
            return false unless @original[:status] == task_status(name: :transformer_queued) && @original[:id].eql?(@id)
            return false unless @original.values_at(:execution_token, :attempt_id, :results).all?(&:nil?)
            return false if @dispatch.keys.intersect?(%i[execution transformer_publication]) || options[:correlation_id].to_s.strip.empty?
            return false unless (options.keys - INPUT - %i[type exchange routing_key]).empty? && !options.keys.intersect?(%i[execution_token attempt_id])

            LINEAGE.all? { |field| @original[field].eql?(options[field]) }
          end

          def original_packet?(packet:, request:, **)
            options = @dispatch[:options]
            retry_queue = Legion::Transport::TenantTopology.queue_name('task.transform', tenant_id: @original[:tenant_id])
            return false if packet.keys.intersect?(COMMITMENTS + [:execution])
            return false unless [options[:routing_key], retry_queue].include?(packet[:routing_key])
            return false unless %i[exchange type].all? { |key| packet.fetch(key, options[key]) == options[key] }
            return false unless packet[:task_protocol_version] == Legion::Transport::Task::Protocol::VERSION
            return false unless request[:name].nil? && request[:steps].nil?

            defaults = { engine: nil, schema: nil, engine_options: {} }
            received = json_load(json_dump(packet.slice(*INPUT).merge(request.except(:name, :steps))))
            return false unless defaults.merge(options.slice(*INPUT)).eql?(received)

            # Isolate engine inputs from the original dispatch used for persistence.
            @input = received.except(*request.keys)
            @request = received.slice(*request.keys)
            true
          end

          def binding_valid?(**)
            binding = @dispatch[:entry_binding]
            return false unless binding.is_a?(Hash) && binding.key?(:tenant_id) && @dispatch[:relationship_type] == 'chain'
            return false unless %i[chain_name scope_kind scope_ref].all? { |key| binding[key].is_a?(String) && !binding[key].strip.empty? }
            return false unless %i[chain_id root_function_id].all? { |key| binding[key].is_a?(Integer) && binding[key].positive? }

            binding[:chain_id].eql?(@input[:chain_id]) && binding[:tenant_id] == @original[:tenant_id]
          end

          def bound_lineage?(**)
            binding = @dispatch[:entry_binding]
            @parent = related_task(id: @original[:parent_id])
            @root = related_task(id: @original[:master_id])
            return false unless @parent && @root && @root[:parent_id].nil? && @root[:function_id] == binding[:root_function_id]
            return false unless @original[:master_id] == (@parent[:master_id] || @parent[:id]) && @original[:depth] == @parent[:depth] + 1

            [@parent, @root].all? do |row|
              saved = stored(row: row)
              row[:status] == task_status(name: :completed) && row[:tenant_id] == binding[:tenant_id] &&
                saved.is_a?(Hash) && saved[:entry_binding].eql?(binding)
            end
          end

          def child_identity?(index:, **)
            return false unless index.is_a?(Integer) && index >= 0

            key = Legion::Data::Model::Task.idempotency_key_for("task:#{@parent[:id]}:relationship:#{@original[:relationship_id]}:child:#{index}")
            @original[:bound_submission_key] == key && @original[:idempotency_key] == key
          end

          def original_arguments?(**)
            index = @dispatch[:child_index]
            return false unless child_identity?(index: index) && @parent[:results] && @parent[:function_args] && @original[:function_args]

            results = json_load(@parent[:results])
            return false if results.is_a?(Array) ? index >= results.size : !index.zero?

            result = results.is_a?(Array) ? results[index] : results
            original = json_load(@parent[:function_args])
            original.is_a?(Hash) && original.eql?(@input[:function_args]) && @input.key?(:results) && result.eql?(@input[:results]) &&
              @input[:args].eql?(result.is_a?(Hash) ? result : original) && @input[:args].eql?(json_load(@original[:function_args]))
          end

          def eligible?(**)
            now = Time.now
            [@original, @parent, @root].all? do |row|
              saved = stored(row: row)
              options = local_root?(row: row, saved: saved) ? {} : saved[:options]
              !row[:cancelled_at] && options.is_a?(Hash) && deadlines_valid?(row: row, options: options, now: now)
            end
          end

          # A completed local root has no transport envelope, even on later hops.
          def local_root?(row:, saved:, **)
            return false unless row[:id] == @root[:id] && saved.keys == [:entry_binding]

            row.values_at(:master_id, :relationship_id, :bound_submission_key, :idempotency_key, :attempt_id, :execution_token).all?(&:nil?)
          end

          def deadlines_valid?(row:, options:, now: Time.now, **)
            [row[:deadline_at], options[:deadline_at]].compact.all? do |deadline|
              deadline = Time.parse(deadline) if deadline.is_a?(String)
              deadline.is_a?(Time) && deadline > now
            end
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :transform_deadline, task_id: @id)
            false
          end

          def claimed?(**)
            !@expected.nil?
          end

          def transition(expected:, values:, bound: false, **)
            result = if bound
                       Legion::Data::Model::Task.update_bound(expected_task: expected, values: values, expected_graph: @graph, expected_parent: @parent)
                     else
                       Legion::Data::Model::Task.update_matching(expected_task: expected, values: values)
                     end
            return blocked(reason: :stage_storage_unavailable) if result[:reason] == :unavailable
            return conflict(expected: expected) unless result[:success] && result[:changed]

            @expected = expected.merge(values)
            nil
          end

          def settle(outcome:, **)
            failed = transition(expected: @original, values: { status: outcome.fetch(:status), results: json_dump(outcome) })
            @expected = nil unless failed
            failed || outcome.merge(task_id: @id, durable: false)
          end

          def prepare(args:, definition_version:, **)
            return blocked(reason: :stage_storage_unavailable) unless self.class.storage_ready?(graph: true)

            lost = transition(expected: @original, values: { status: task_status(name: :dispatching) }, bound: true)
            return lost if lost

            saved = @dispatch[:options]
            options = saved.except(:type).merge(args: args, definition_version: definition_version, routing_key: saved[:runner_routing_key])
            @message = Legion::Extensions::Transformer::Transport::Messages::Message.new(
              **options.slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id, :args, :routing_key)
            )
            # Pin the native Dynamic registration before Data's last graph comparison.
            function = @message.function
            runner = function&.runner
            rows = { function: function, runner: runner, extension: runner&.extension }
            return blocked unless @target.all? { |key, row| rows[key] && rows[key].values.slice(*row.keys).eql?(row) }

            options[:exchange] = @message.exchange.declaration(name: @message.publish_exchange_name, tenant_id: @original[:tenant_id])[:name]
            @identity = options.slice(*IDENTITY)
            @prepared = @dispatch.merge(message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic), options: options)
            lost = transition(expected: @expected, values: { function_args: json_dump(args), payload: json_dump(@prepared) })
            return lost if lost
            return blocked unless related_task(id: @root[:id]).eql?(@root) && eligible?

            transition(expected: @expected, values: { status: task_status(name: :queued) }, bound: true)
          end

          def prepare_legacy(task:, options:, message:, **)
            @id = options[:task_id]
            return blocked(reason: :stage_storage_unavailable) unless self.class.storage_ready?(registered: options[:function_id])

            @original ||= self.class.snapshot(task: task)
            saved = @dispatch || stored(row: @original) || {}
            return blocked unless saved.is_a?(Hash)
            return blocked unless deadlines_valid?(row: @original, options: options)
            return blocked if @original[:function_id] && @original[:function_id] != options[:function_id]
            return blocked if options[:function_id] && !legacy_destination?(message: message, options: options)

            @message = message
            exchange = message.exchange.declaration(name: message.publish_exchange_name, tenant_id: options[:tenant_id])
            @identity = { message_id: message.message_id, correlation_id: message.correlation_id, exchange: exchange[:name], routing_key: message.routing_key }
            @prepared = legacy_payload(saved: saved, options: options)
            lost = transition(expected: @original, values: { status: task_status(name: :dispatching) })
            return lost if lost

            values = { status: task_status(name: :queued), function_args: json_dump(options[:args]), payload: json_dump(@prepared) }
            transition(expected: @expected, values: values)
          end

          def legacy_payload(saved:, options:, **)
            return saved.merge(options) unless saved.key?(:message_type) && saved[:options].is_a?(Hash)

            destination = saved[:options].merge(options)
            return saved.merge(options: destination) unless saved[:message_type] == 'transform' && @original[:parent_id].nil?

            destination[:routing_key] = @identity.fetch(:routing_key)
            saved.merge(message_type: Legion::Transport::Task::Protocol::MESSAGE_TYPES.fetch(:dynamic), options: destination)
          end

          def legacy_destination?(message:, options:, **)
            function = message.function
            runner = function&.runner
            extension = runner&.extension
            return false unless [function, runner, extension].all? { |row| row && row[:active] && (!row[:tenant_id] || row[:tenant_id] == options[:tenant_id]) }
            return false unless function[:remote_invocable] && function.id == options[:function_id]

            target = { function: function[:name], runner_class: runner[:namespace], runner_id: runner.id, runner_routing_key: message.routing_key }
            options.slice(*target.keys).all? { |key, value| value.to_s == target[key].to_s }
          end

          def sending!(**)
            @uncertain = :interrupted
          end

          def publish(task_id:, **)
            return blocked unless task_id == @id && @expected && @expected[:status] == task_status(name: :queued) && @uncertain == :interrupted

            @message.publish!(publisher_confirm: true, mandatory: true, return_result: true, spool: false)
          end

          def confirm(receipt:, **)
            unless receipt.is_a?(Hash) && receipt[:accepted] == true && receipt[:status] == :accepted && receipt.slice(*IDENTITY).eql?(@identity)
              raise Legion::Transport::PublishRejected.new(result: receipt.is_a?(Hash) ? receipt : { status: :unknown })
            end

            @expected = nil
            receipt
          end

          def rejected(error:, **)
            return unless @uncertain

            @uncertain = nil
            return unless error.is_a?(Legion::Transport::PublishRejected)

            result = error.result
            return if result[:accepted] == false && %i[unroutable nacked].include?(result[:status]) && result.slice(*IDENTITY).eql?(@identity)

            @uncertain = result[:status] == :accepted ? :identity_mismatch : (result[:status] || :unknown)
          end

          # An ordinary exception can unwind this invocation. Process death and
          # reconciliation of a lost broker confirmation require owner recovery.
          def recover(**)
            return unless claimed?

            values = if @uncertain
                       evidence = @identity.merge(accepted: nil, status: @uncertain)
                       { status: task_status(name: :unknown), payload: json_dump(@prepared.merge(transformer_publication: evidence)) }
                     else
                       @original.slice(:status, :function_args, :payload)
                     end
            result = Legion::Data::Model::Task.update_matching(expected_task: @expected, values: values)
            log.warn "[transformer] recovery comparison lost task_id=#{@id}" unless result[:success] && result[:changed]
          end

          def conflict(expected:, **)
            current = related_task(id: @id)
            return blocked unless current && !expected.eql?(current)

            @expected = nil
            return blocked unless current.slice(*LINEAGE, :bound_submission_key).eql?(@original.slice(*LINEAGE, :bound_submission_key))
            return blocked if current[:cancelled_at] || current[:status] == task_status(name: :transformer_queued)

            { success: false, status: current[:status], task_id: @id, duplicate: true, durable: false }
          end

          def blocked(reason: :stage_identity_mismatch, **)
            log.warn "[transformer] blocked task_id=#{@id} reason=#{reason}"
            { success: false, status: task_status(name: :blocked), reason: reason, task_id: @id, durable: false }
          end
        end
      end
    end
  end
end
