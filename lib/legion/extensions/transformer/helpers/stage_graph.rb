# frozen_string_literal: true

require 'legion/data'
require 'legion/json/helper'

module Legion
  module Extensions
    module Transformer
      module Helpers
        module StageGraph
          extend Legion::JSON::Helper

          # Hash the same ordered, unmodified operational columns as the saved binding.
          # Inactive edges also belong to the closed set checked by Data.
          def self.snapshot(binding:, **)
            chains = Legion::Data::Model::Chain.where(name: binding[:chain_name], active: true).limit(2).all
            return unless chains.size == 1 && chains.first.id == binding[:chain_id]

            fields = Legion::Data::Model::Task::BOUND_GRAPH_FIELDS
            edges = Legion::Data::Model::Relationship.where(chain_id: binding[:chain_id]).order(:id).all
            relationships = edges.map { |edge| edge.values.slice(*fields[:relationships]) }
            ids = relationships.flat_map { |edge| edge.values_at(:trigger_id, :action_id) }.uniq
            return if ids.include?(nil)

            graph = { chain: chains.first.values.slice(*fields[:chain]), relationships: relationships, **endpoints(ids: ids) }
            return unless Legion::Data::Model::Task.idempotency_key_for({ tenant_id: binding[:tenant_id], graph: graph }) == binding[:graph_revision]

            # Data additionally guards the root registration if it has no incident edge.
            root = binding[:root_function_id]
            graph.merge!(endpoints(ids: ids + [root])) unless ids.include?(root)
            graph.merge(root_function_id: root)
          end

          def self.endpoints(ids:, **)
            fields = Legion::Data::Model::Task::BOUND_GRAPH_FIELDS
            functions = Legion::Data::Model::Function.where(id: ids).order(:id).all
            runners = Legion::Data::Model::Runner.where(id: functions.map(&:runner_id).uniq).order(:id).all
            extensions = Legion::Data::Model::Extension.where(id: runners.map(&:extension_id).uniq).order(:id).all
            { functions:  functions.map { |row| row.values.slice(*fields[:functions]) },
              runners:    runners.map { |row| row.values.slice(*fields[:runners]) },
              extensions: extensions.map { |row| row.values.slice(*fields[:extensions]) } }
          end

          def self.registration(graph:, function_id:, tenant_id:, **)
            function = graph[:functions].find { |row| row[:id] == function_id }
            runner = graph[:runners].find { |row| row[:id] == function&.[](:runner_id) }
            extension = graph[:extensions].find { |row| row[:id] == runner&.[](:extension_id) }
            return unless [function, runner, extension].all? { |row| row && row[:active] && (row[:tenant_id].nil? || row[:tenant_id] == tenant_id) }
            return unless [function[:name], runner[:namespace]].all? { |value| value.is_a?(String) && !value.strip.empty? }

            { function: function, runner: runner, extension: extension }
          end

          def self.destination(graph:, task:, parent:, dispatch:, **)
            edge = graph[:relationships].find { |row| row[:id] == task[:relationship_id] }
            return unless edge.eql?(dispatch[:relationship_snapshot])
            return unless eligible_edge?(edge: edge, task: task, parent: parent)
            return unless mapping_matches?(edge: edge, dispatch: dispatch)

            tenant = task[:tenant_id]
            return unless registration(graph: graph, function_id: graph[:root_function_id], tenant_id: tenant)

            trigger = registration(graph: graph, function_id: edge[:trigger_id], tenant_id: tenant)
            target = registration(graph: graph, function_id: edge[:action_id], tenant_id: tenant)
            return unless trigger && target && Legion::Data::Model::Task.idempotency_key_for(target) == dispatch[:target_revision]

            # Only the action receives a new broker delivery.
            exchange = target[:extension][:exchange]
            return unless target[:function][:remote_invocable] && exchange.is_a?(String) && !exchange.strip.empty?

            runner = target[:runner]
            prefix = runner[:routing_key]
            prefix = "#{exchange}.#{runner[:queue]}" if prefix.to_s.strip.empty?
            name = target[:function][:name]
            expected = { runner_id: runner[:id], runner_class: runner[:namespace], function: name, runner_routing_key: "#{prefix}.#{name}",
                         trigger_function_id: edge[:trigger_id], trigger_runner_id: trigger[:runner][:id] }
            target if dispatch[:options].slice(*expected.keys).eql?(expected)
          end

          def self.eligible_edge?(edge:, task:, parent:, **)
            edge[:active] && edge[:relationship_type] == 'chain' &&
              edge[:trigger_id] == parent[:function_id] && edge[:action_id] == task[:function_id] &&
              edge[:delay].is_a?(Numeric) && edge[:delay] >= 0 && task[:task_delay] == edge[:delay].ceil
          end

          def self.mapping_matches?(edge:, dispatch:, **)
            rules = edge[:options].to_s.strip.empty? ? {} : json_load(edge[:options])
            return false unless rules.is_a?(Hash) && !edge[:transformation].to_s.strip.empty?
            # Local relationships use the mapping client before child creation, never this fleet stage.
            return false unless rules.fetch(:local_operation, false) == false

            options = dispatch[:options]
            expected = edge.slice(:debug, :engine, :transformation).compact.merge(rules.slice(:schema, :engine_options))
            return false unless options.slice(:debug, :engine, :transformation, :schema, :engine_options).eql?(expected)

            # A passing condition stage has already replaced the subtask envelope.
            # Check its persisted handoff against the original predicate and input.
            evidence = dispatch[:conditioner_publication]
            return edge[:conditions].to_s.strip.empty? && options[:conditions] == edge[:conditions] unless evidence
            return false unless evidence.is_a?(Hash) && !edge[:conditions].to_s.strip.empty? && !options.key?(:conditions)

            identity = options.slice(:exchange, :routing_key, :message_id, :correlation_id)
            original = options.except(:type, :exchange, :routing_key).merge(conditions: edge[:conditions])
            evidence.slice(*identity.keys).eql?(identity) && evidence[:status] == 'prepared' && evidence[:accepted].nil? &&
              evidence[:input_digest] == Legion::Data::Model::Task.idempotency_key_for(original)
          end
        end
      end
    end
  end
end
