# frozen_string_literal: true

require 'tilt'
require 'legion/extensions/transformer/engines/base'
require 'legion/settings'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Erb < Legion::Extensions::Transformer::Engines::Base
          RESERVED_LOCALS = %w[
            alias and begin break case class def do else elsif end ensure false for if in module next nil not or
            redo rescue retry return self super then true undef unless until when while yield __FILE__ __LINE__ __ENCODING__
            _1 _2 _3 _4 _5 _6 _7 _8 _9
          ].freeze

          def name
            :erb
          end

          def render(source = nil, values = nil, template: source, payload: values, **)
            unless Legion::Extensions::Transformer.settings[:allow_trusted_engines] == true
              raise Legion::Extensions::Transformer::InvalidTransformation,
                    'ERB requires trusted administrator-owned templates'
            end

            tilt_template = Tilt['erb'].new { template }
            variables = build_variables(template, payload)
            tilt_template.render(Object.new, variables)
          end

          private

          def build_variables(template, payload)
            variables = payload.each_with_object({}) do |(key, value), locals|
              name = key.to_s
              next unless /\A[a-z_][a-zA-Z_0-9]*\z/.match?(name)
              next if RESERVED_LOCALS.include?(name)

              locals[name.to_sym] = value
            end
            variables[:payload] = payload
            # Crypt and Cache are optional host integrations for administrator templates.
            variables[:crypt] = Legion::Crypt if defined?(Legion::Crypt) && template.include?('crypt')
            variables[:settings] = Legion::Settings if template.include?('settings')
            variables[:cache] = Legion::Cache if defined?(Legion::Cache) && template.include?('cache')
            if payload.key?(:task_id) && template.include?('task')
              require 'legion/data'
              variables[:task] = Legion::Data::Model::Task[payload[:task_id]]&.values if Legion::Data.connected?
            end
            variables
          end
        end
      end
    end
  end
end
