# frozen_string_literal: true

require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      class Definitions
        class << self
          def fetch(key = nil, name: key, **)
            entries = definitions
            raw = entries.fetch(name.to_sym) { entries[name.to_s] }
            return if raw.nil?
            raise Legion::Extensions::Transformer::InvalidTransformation, "transformer definition #{name} must be a Hash" unless raw.is_a?(Hash)

            definition = raw.transform_keys(&:to_sym)
            definition[:engine] = definition[:engine].to_sym if key && definition[:engine]
            definition[:engine_options] = merge_options(definition)
            definition
          end

          def names
            definitions.keys
          end

          def merge_options(definition, **overrides)
            options = definition[:engine_options] || definition['engine_options'] || {}
            raise Legion::Extensions::Transformer::InvalidTransformation, 'engine_options must be a Hash' unless options.is_a?(Hash)

            options.transform_keys(&:to_sym).merge(overrides.transform_keys(&:to_sym))
          end

          private

          def definitions
            legacy = Legion::Settings[:'lex-transformer']
            previous = legacy && (legacy[:definitions] || legacy['definitions'])
            configured = Legion::Extensions::Transformer.settings.fetch(:definitions)
            unless configured.is_a?(Hash) && (previous.nil? || previous.is_a?(Hash))
              raise Legion::Extensions::Transformer::InvalidTransformation,
                    'transformer definitions must be a Hash'
            end

            previous.to_h.reject { |key, _| configured.key?(key.to_sym) || configured.key?(key.to_s) }.merge(configured)
          end
        end
      end
    end
  end
end
