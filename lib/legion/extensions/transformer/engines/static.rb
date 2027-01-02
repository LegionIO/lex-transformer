# frozen_string_literal: true

require 'legion/extensions/transformer/engines/base'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Static < Legion::Extensions::Transformer::Engines::Base
          def name
            :static
          end

          def render(*args, **options)
            unless args.size == 2 || (args.empty? && options.key?(:template) && options.key?(:payload))
              raise ArgumentError, 'provide the template and payload together'
            end

            template, _payload = args.empty? ? options.values_at(:template, :payload) : args
            template
          end
        end
      end
    end
  end
end
