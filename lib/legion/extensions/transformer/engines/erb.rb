# frozen_string_literal: true

require 'tilt'
require 'legion/extensions/transformer/engines/base'
require 'legion/settings'
require 'legion/cache'
require 'legion/crypt'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Erb < Legion::Extensions::Transformer::Engines::Base
          include Legion::Settings::Helper

          def segments(**) = [:transformer]

          RESERVED_LOCALS = %w[
            alias and begin break case class def do else elsif end ensure false for if in module next nil not or
            redo rescue retry return self super then true undef unless until when while yield __FILE__ __LINE__ __ENCODING__
            _1 _2 _3 _4 _5 _6 _7 _8 _9
          ].freeze

          def name
            :erb
          end

          def render(*args, **options)
            unless args.size == 2 || (args.empty? && options.key?(:template) && options.key?(:payload))
              raise ArgumentError, 'provide the template and payload together'
            end

            template, payload = args.empty? ? options.values_at(:template, :payload) : args
            unless settings[:allow_trusted_engines] == true
              raise Legion::Extensions::Transformer::InvalidTransformation,
                    'ERB requires trusted administrator-owned templates'
            end

            tilt_template = Tilt['erb'].new { template }
            variables = template_locals(payload: payload)
            # Preserve the released native module bindings after the operation gate.
            variables[:crypt] = Legion::Crypt if template.include?('crypt')
            variables[:settings] = Legion::Settings if template.include?('settings')
            variables[:cache] = Legion::Cache if template.include?('cache')
            if payload.key?(:task_id) && template.include?('task')
              require 'legion/data'
              variables[:task] = Legion::Data::Model::Task[payload[:task_id]] if Legion::Data.connected?
            end
            tilt_template.render(Object.new, variables)
          end

          def template_locals(payload:, **)
            variables = payload.each_with_object({}) do |(key, value), locals|
              name = key.to_s
              next unless /\A[a-z_][a-zA-Z_0-9]*\z/.match?(name)
              next if RESERVED_LOCALS.include?(name)

              locals[name.to_sym] = value
            end
            variables.merge(payload: payload)
          end
        end
      end
    end
  end
end
