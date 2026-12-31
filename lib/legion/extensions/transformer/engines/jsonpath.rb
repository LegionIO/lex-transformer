# frozen_string_literal: true

require 'legion/extensions/transformer/engines/base'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Jsonpath < Legion::Extensions::Transformer::Engines::Base
          def name
            :jsonpath
          end

          def render(*args, **options)
            unless args.size == 2 || (args.empty? && options.key?(:template) && options.key?(:payload))
              raise ArgumentError, 'provide the template and payload together'
            end

            template, payload = args.empty? ? options.values_at(:template, :payload) : args
            extract(template, payload)
          end

          def extract(path, data)
            path = path.delete_prefix('$.') if path.start_with?('$.')
            segments = path.split('.')
            result = data
            segments.each do |segment|
              case result
              when Hash
                key = result.key?(segment.to_sym) ? segment.to_sym : segment
                result = result[key]
              when Array
                result = result[segment.to_i]
              else
                return nil
              end
            end
            result
          end
        end
      end
    end
  end
end
