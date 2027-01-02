# frozen_string_literal: true

require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      module Helpers
        class SchemaValidator
          TYPES = {
            'string' => [String], 'integer' => [Integer], 'number' => [Numeric], 'float' => [Float],
            'boolean' => [TrueClass, FalseClass], 'trueclass' => [TrueClass], 'falseclass' => [FalseClass],
            'object' => [Hash], 'hash' => [Hash], 'array' => [Array], 'null' => [NilClass], 'nilclass' => [NilClass],
            'numeric' => [Numeric]
          }.transform_values(&:freeze).freeze

          class << self
            def validate(schema:, data:, **)
              return { valid: true } if schema.nil?
              raise Legion::Extensions::Transformer::InvalidTransformation, 'schema must be a Hash' unless schema.is_a?(Hash)
              return { valid: true } if schema.empty?

              normalized = schema.transform_keys(&:to_sym)
              root_errors = validate_root(schema: normalized, data: data)
              return { valid: false, errors: root_errors } unless root_errors.empty?

              required = normalized.fetch(:required_keys) { normalized.fetch(:required, []) }
              raise Legion::Extensions::Transformer::InvalidTransformation, 'required keys must be an Array' unless required.is_a?(Array)

              resolved = schema_types(schema: normalized)
              return { valid: true } if required.empty? && resolved.empty?

              data = {} if data.nil?
              errors = []
              items = data.is_a?(Array) ? data : [data]
              items.each_with_index do |item, index|
                prefix = data.is_a?(Array) ? "item #{index}: " : ''
                errors.concat(validate_item(data: item, required: required, types: resolved, prefix: prefix))
              end
              errors.empty? ? { valid: true } : { valid: false, errors: errors }
            end

            def validate_root(schema:, data:, **)
              return [] unless schema.key?(:type)

              types = resolve_type(type: schema[:type])
              return [] if types.any? { |type| data.is_a?(type) }

              ["root expected #{types.join(' or ')}, got #{data.class}"]
            end

            def schema_types(schema:, **)
              types = schema.fetch(:types, {})
              properties = schema.fetch(:properties, {})
              raise Legion::Extensions::Transformer::InvalidTransformation, 'schema types must be a Hash' unless types.is_a?(Hash)
              raise Legion::Extensions::Transformer::InvalidTransformation, 'schema properties must be a Hash' unless properties.is_a?(Hash)

              types = types.transform_keys(&:to_s)
              properties.each do |key, property|
                raise Legion::Extensions::Transformer::InvalidTransformation, "invalid schema for #{key}" unless property.is_a?(Hash)

                type = property[:type] || property['type']
                types[key.to_s] = type if type
              end
              types.transform_values { |type| resolve_type(type: type) }
            end

            def validate_item(data:, required:, types:, prefix:, **)
              return ["#{prefix}expected an object"] unless data.is_a?(Hash)

              values = data.transform_keys(&:to_s)
              errors = []
              required.each { |key| errors << "#{prefix}missing required key: #{key}" unless values.key?(key.to_s) }
              types.each do |key, classes|
                next unless values.key?(key)
                next if classes.any? { |type| values[key].is_a?(type) }

                errors << "#{prefix}#{key} expected #{classes.join(' or ')}, got #{values[key].class}"
              end
              errors
            end

            def resolve_type(type:, **)
              return [type] if type.is_a?(Module)

              TYPES.fetch(type.to_s.downcase) { raise Legion::Extensions::Transformer::InvalidTransformation, "unsupported schema type: #{type}" }
            end
          end
        end
      end
    end
  end
end
