# frozen_string_literal: true

require 'legion/extensions/transport'
require 'legion/transport/exchanges/task'
require 'legion/transport/task/protocol'
require 'legion/extensions/transformer'

module Legion
  module Extensions
    module Transformer
      module Transport
        extend Legion::Extensions::Transport
        extend Legion::Transport::Task::Protocol::Helper

        def self.additional_e_to_q
          [task_route(name: :transform), 'task.conditioner.succeeded'].map do |route|
            { from: Legion::Transport::Exchanges::Task, to: Legion::Extensions::Transformer::Transport::Queues::Transform, routing_key: route }
          end
        end
      end
    end
  end
end
