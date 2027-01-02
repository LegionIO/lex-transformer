# frozen_string_literal: true

require 'legion/transport'
require 'legion/transport/messages/dynamic'

module Legion
  module Extensions
    module Transformer
      module Transport
        module Messages
          class Message < Legion::Transport::Messages::Dynamic
            def routing_key
              return @options[:routing_key] if @options[:routing_key]

              prefix = function.runner.values[:routing_key]
              return "#{prefix}.#{function.values[:name]}" unless prefix.to_s.empty?

              return @options[:runner_routing_key] if @options[:runner_routing_key]

              super
            end
          end
        end
      end
    end
  end
end
