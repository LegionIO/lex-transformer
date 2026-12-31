# frozen_string_literal: true

require 'legion/transport/exchanges/task'

module Legion
  module Extensions
    module Transformer
      module Transport
        module Exchanges
          class Task < Legion::Transport::Exchanges::Task
          end

          Transformer = Legion::Extensions::Transformer::Transport::Exchanges::Task
        end
      end
    end
  end
end
