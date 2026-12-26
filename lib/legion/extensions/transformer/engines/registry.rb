# frozen_string_literal: true

require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Registry
          class << self
            def register(klass = nil, engine_class: klass, **)
              @engines ||= {}
              instance = engine_class.new
              @engines[instance.name.to_s] = instance
            end

            def reset!
              @engines = {}
            end

            def fetch(key = nil, name: key, **)
              key = name.to_s
              instance = @engines.fetch(key) { raise Legion::Extensions::Transformer::InvalidTransformation, "Unknown engine: #{name}" }
              allowed = Legion::Extensions::Transformer.settings[:allowed_engines]
              unless allowed.is_a?(Hash) && allowed.values.all? { |value| [true, false].include?(value) }
                raise Legion::Extensions::Transformer::InvalidTransformation, 'allowed_engines must be a Hash of Boolean grants'
              end
              if allowed.keys.map(&:to_s).uniq.length != allowed.length
                raise Legion::Extensions::Transformer::InvalidTransformation,
                      'allowed_engines contains duplicate logical engine names'
              end

              enabled = allowed.fetch(key.to_sym) { allowed[key] }
              raise Legion::Extensions::Transformer::InvalidTransformation, "engine is not allowed: #{key}" unless enabled == true

              trusted_engines = Legion::Extensions::Transformer.settings[:trusted_engines]
              unless trusted_engines.is_a?(Array)
                raise Legion::Extensions::Transformer::InvalidTransformation, 'trusted_engines must be an Array of engine names'
              end
              if trusted_engines.map(&:to_s).include?(key) &&
                 Legion::Extensions::Transformer.settings[:allow_trusted_engines] != true
                raise Legion::Extensions::Transformer::InvalidTransformation,
                      "engine #{key} executes trusted code; enable allow_trusted_engines only for administrator-owned templates"
              end

              instance
            end

            def detect(source = nil, template: source, **)
              markers = Legion::Extensions::Transformer.settings[:template_markers]
              raise Legion::Extensions::Transformer::InvalidTransformation, 'template_markers must be an Array of strings' unless markers.is_a?(Array)

              templated = template.is_a?(String) && markers.any? { |marker| template.include?(marker) }
              fetch(name: Legion::Extensions::Transformer.settings[templated ? :template_engine : :default_engine])
            end
          end

          register(engine_class: Legion::Extensions::Transformer::Engines::Erb)
          register(engine_class: Legion::Extensions::Transformer::Engines::Static)
          register(engine_class: Legion::Extensions::Transformer::Engines::Liquid)
          register(engine_class: Legion::Extensions::Transformer::Engines::Jsonpath)
          register(engine_class: Legion::Extensions::Transformer::Engines::Llm)
        end
      end
    end
  end
end
