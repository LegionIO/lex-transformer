# frozen_string_literal: true

module Legion
  module Extensions
    module Transformer
      module Actor
        class Transform < Legion::Extensions::Actors::Subscription
          use_runner false
          check_subtask false
          generate_task false

          def runner_function
            'transform'
          end
        end
      end
    end
  end
end
