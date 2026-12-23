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

          def render(source = nil, _values = nil, template: source, **)
            template
          end
        end
      end
    end
  end
end
