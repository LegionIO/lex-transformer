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
              return @options[:runner_routing_key] if @options[:runner_routing_key]

              prefix = function.runner.values[:routing_key]
              prefix.to_s.empty? ? super : "#{prefix}.#{function.values[:name]}"
            end
          end
        end
      end
    end
  end
end
