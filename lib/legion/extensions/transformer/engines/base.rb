# frozen_string_literal: true

require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Base
          def render(source = nil, values = nil, template: source, payload: values, **)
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
