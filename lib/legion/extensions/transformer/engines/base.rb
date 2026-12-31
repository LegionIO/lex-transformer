# frozen_string_literal: true

require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Base
          def render(*args, **options)
            unless args.size == 2 || (args.empty? && options.key?(:template) && options.key?(:payload))
              raise ArgumentError, 'provide the template and payload together'
            end

            raise NotImplementedError, "#{self.class}#render must be implemented"
          end

          def name
            raise NotImplementedError, "#{self.class}#name must be implemented"
          end
        end
      end
    end
  end
end
