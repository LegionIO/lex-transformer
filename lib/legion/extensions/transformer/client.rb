# frozen_string_literal: true

require 'digest'
require 'legion/json'
require 'legion/logging'
require 'legion/transport/task/protocol'
require 'legion/extensions/conditioner/configuration_error'
require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      class Client
        include Legion::Transport::Task::Protocol::Helper
        include Legion::Logging::Helper
        include Legion::JSON::Helper
        include Legion::Settings::Helper

        def segments(**) = [:transformer]

        def transform(payload:, transformation: nil, engine: nil, schema: nil, engine_options: {}, name: nil, steps: nil, **)
          engine_options = Legion::Extensions::Transformer::Definitions.merge_options({ engine_options: engine_options })
          return transform_by_name(name:, payload:, engine:, schema:, engine_options:) if transformation.nil? && name

          return transform_steps(steps: steps, payload: payload, schema: schema) if steps

          raise Legion::Extensions::Transformer::InvalidTransformation, 'transformation must be provided' if transformation.nil?

          selected = if engine
                       Legion::Extensions::Transformer::Engines::Registry.fetch(name: engine)
                     else
                       Legion::Extensions::Transformer::Engines::Registry.detect(template: transformation)
                     end
          log.debug "[transformer] render starting engine=#{selected.name}"
          render = selected.method(:render)
          options = engine_options.except(:template, :payload)
          rendered = if render.parameters.any? { |kind, _| %i[req opt rest].include?(kind) }
                       render.call(transformation, payload, **options)
                     else
                       render.call(template: transformation, payload: payload, **options)
                     end
          if rendered.is_a?(Hash) && rendered[:success] == false
            log.warn "[transformer] engine failed engine=#{selected.name}"
            return rendered.merge(status: task_status(name: :transformer_failed))
          end

          rendered = parse_rendered(value: rendered) if rendered.is_a?(String)
          validate_output!(result: rendered, engine: selected.name)
          validation = Legion::Extensions::Transformer::Helpers::SchemaValidator.validate(schema: schema, data: rendered)
          unless validation[:valid]
            log.warn "[transformer] validation failed errors=#{validation[:errors].size}"
            return { success: false, status: task_status(name: :transformer_validation_failed), errors: validation[:errors] }
          end

          revision = Digest::SHA256.hexdigest(json_dump({ transformation: transformation, engine: selected.name,
                                                                schema: schema, engine_options: engine_options }))
          log.debug "[transformer] render succeeded engine=#{selected.name} output=#{rendered.class}"
          { success: true, result: rendered, definition_version: revision }
        rescue Legion::Extensions::Transformer::InvalidTransformation, Legion::Extensions::Conditioner::ConfigurationError,
               Legion::JSON::ParseError, LoadError => e
          handle_exception(e, level: :error, handled: true, operation: 'transformer.client.transform')
          error = e.is_a?(Legion::Extensions::Transformer::InvalidTransformation) ? 'ArgumentError' : e.class.name
          { success: false, status: task_status(name: :transformer_failed), error: error, message: e.message }
        end

        def transform_chain(steps:, payload:, **)
          raise Legion::Extensions::Transformer::InvalidTransformation, 'steps must be an Array' unless steps.is_a?(Array)
          raise Legion::Extensions::Transformer::InvalidTransformation, 'payload must be a Hash' unless payload.is_a?(Hash)

          context = payload.dup
          revisions = []
          steps.each do |step|
            raise Legion::Extensions::Transformer::InvalidTransformation, 'each transform step must be a Hash' unless step.is_a?(Hash)

            outcome = transform(payload: context, **step.transform_keys(&:to_sym))
            return outcome unless outcome[:success]

            rendered = outcome[:result]
            revisions << outcome[:definition_version]
            context = context.merge(rendered) if rendered.is_a?(Hash)
            context = context.merge(args: rendered)
          end
          { success: true, result: context, definition_version: Digest::SHA256.hexdigest(revisions.join(':')) }
        rescue Legion::Extensions::Transformer::InvalidTransformation => e
          handle_exception(e, level: :error, handled: true, operation: 'transformer.client.transform_chain')
          { success: false, status: task_status(name: :transformer_failed), error: 'ArgumentError', message: e.message }
        end

        def transform_steps(steps:, payload:, schema:, **)
          raise Legion::Extensions::Transformer::InvalidTransformation, 'steps must be a nonempty Array' unless steps.is_a?(Array) && !steps.empty?

          outcome = transform_chain(steps: steps, payload: payload)
          return outcome unless outcome[:success]

          final = outcome.fetch(:result).fetch(:args)
          validation = Legion::Extensions::Transformer::Helpers::SchemaValidator.validate(schema: schema, data: final)
          return { success: false, status: task_status(name: :transformer_validation_failed), errors: validation[:errors] } unless validation[:valid]

          outcome.merge(result: final)
        end

        def transform_by_name(name:, payload:, engine:, schema:, engine_options:, **)
          definition = Legion::Extensions::Transformer::Definitions.fetch(name: name)
          unless definition
            return { success: false, status: task_status(name: :transformer_failed), error: 'definition_not_found',
                     message: "transformer definition not found: #{name}" }
          end

          unless definition[:conditions].nil?
            require 'legion/extensions/conditioner/client'
            condition = Legion::Extensions::Conditioner::Client.new.evaluate(conditions: definition[:conditions], values: payload)
            unless condition[:valid] == true
              log.info '[transformer] named condition skipped'
              return { success: false, status: task_status(name: :skipped), reason: 'conditions_not_met', explanation: condition[:explanation] }
            end
          end
          engine_options = Legion::Extensions::Transformer::Definitions.merge_options(definition, **engine_options)
          outcome = transform(payload: payload, transformation: definition[:transformation], engine: engine || definition[:engine],
                              schema: schema || definition[:schema], engine_options: engine_options, steps: definition[:steps])
          return outcome unless outcome[:success]

          revision = Digest::SHA256.hexdigest(json_dump({ definition: definition, effective_revision: outcome[:definition_version] }))
          outcome.merge(definition_version: revision)
        end

        def parse_rendered(value:, **)
          # Plain text is a valid standalone result. A malformed JSON object or array is a rendering error.
          return value unless value.lstrip.start_with?('{', '[', '"') || value.strip.match?(/\A(?:true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\z/)

          json_load(value)
        end

        def validate_output!(result:, engine:, **)
          if engine.to_s == 'llm' && !result.is_a?(Hash) && !result.is_a?(Array)
            raise Legion::Extensions::Transformer::InvalidTransformation,
                  'LLM output must be an object or array'
          end
          return unless result.is_a?(Array)
          raise Legion::Extensions::Transformer::InvalidTransformation, 'transform fanout requires an Array of Hashes' unless result.all?(Hash)

          limit = settings[:execution][:max_fanout]
          unless limit.is_a?(Integer) && limit.positive?
            raise Legion::Extensions::Transformer::InvalidTransformation,
                  'transformer execution.max_fanout must be a positive Integer'
          end

          raise Legion::Extensions::Transformer::InvalidTransformation, "transform output exceeds max_fanout #{limit}" if result.length > limit
        end
      end
    end
  end
end
