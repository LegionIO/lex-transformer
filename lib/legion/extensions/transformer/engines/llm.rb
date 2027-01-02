# frozen_string_literal: true

require 'timeout'
require 'legion/json'
require 'legion/settings'
require 'legion/logging'
require 'legion/extensions/transformer/engines/base'

module Legion
  module Extensions
    module Transformer
      module Engines
        class Llm < Legion::Extensions::Transformer::Engines::Base
          include Legion::Logging::Helper
          include Legion::JSON::Helper
          include Legion::Settings::Helper

          def segments(**) = [:transformer]

          def name
            :llm
          end

          def render(*args, **opts)
            raise ArgumentError, 'provide the prompt and payload together' unless args.size == 2 || (args.empty? && opts.key?(:template) && opts.key?(:payload))
            # A prompt or version file can define the namespace before the optional runtime loads.
            raise 'Legion::LLM is not available or not started' unless defined?(Legion::LLM.started?) && Legion::LLM.started?

            template, payload = args.empty? ? opts.values_at(:template, :payload) : args
            opts = opts.except(:template, :payload)
            legacy = Legion::Settings[:'lex-transformer']
            previous = legacy && (legacy[:llm] || legacy['llm'])
            options = settings[:llm].merge(previous.to_h.transform_keys(&:to_sym)).merge(opts)
            retries = Integer(options.fetch(:max_retries), exception: false)
            raise Legion::Extensions::Transformer::InvalidTransformation, 'max_retries must be a nonnegative integer' unless retries && !retries.negative?

            generate(prompt: template, payload: payload, options: options, retries: retries, raise_errors: args.empty?)
          end

          def generate(prompt:, payload:, options:, retries:, raise_errors:, **)
            (0..retries).each do |attempt|
              content = extract_response(chat: call_llm(prompt: prompt, payload: payload, opts: options, attempt: attempt))
              json_load(content)
              return content
            rescue Timeout::Error, IOError, Errno::ECONNREFUSED, Errno::ECONNRESET, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, handled: attempt < retries || !raise_errors, operation: 'transformer.llm.render')
              if attempt == retries
                raise if raise_errors

                failure = { success: false, error: 'timeout', message: 'max retries exhausted' }
                return e.is_a?(Legion::JSON::ParseError) ? failure.merge(error: 'invalid_json', raw: content) : failure
              end
              sleep(options.fetch(:retry_delay_seconds))
            rescue StandardError => e
              # Positional callers historically receive ordinary provider failures as a Hash.
              raise unless e.instance_of?(StandardError) || e.instance_of?(RuntimeError)

              propagate = raise_errors || e.message.match?(/auth|credentials|forbidden|api.key|unauthorized/i)
              handle_exception(e, level: :error, handled: !propagate, operation: 'transformer.llm.render')
              raise if propagate

              return { success: false, error: e.class.name, message: e.message }
            end
          end

          def call_llm(prompt:, payload:, opts:, attempt:, **)
            log.unknown "[transformer] inference requested attempt=#{attempt} structured=#{opts[:structured] == true}"
            context = json_dump(payload)
            llm_opts = opts.slice(:model, :provider, :temperature, :caller).compact
            llm_opts[:system] = opts[:system_prompt] if opts[:system_prompt]
            message = "#{prompt}\n\nPayload:\n```json\n#{context}\n```"
            if opts[:structured] && opts[:schema]
              return Legion::LLM.structured(messages: [{ role: :user, content: message }], schema: opts[:schema], **llm_opts)
            end

            message += "\n\nRespond with valid JSON only. No explanation, no markdown fences."
            message += "\nReturn ONLY a valid JSON object or array. The previous response was invalid." if attempt.positive?
            Legion::LLM.chat(message: message, **llm_opts)
          end

          def extract_response(chat:, **)
            if chat.is_a?(Hash) && chat.key?(:valid)
              raise Legion::Extensions::Transformer::InvalidTransformation, chat[:error] || 'structured output failed' unless chat[:valid] == true

              return json_dump(chat.fetch(:data))
            end

            content = if chat.respond_to?(:message)
                        chat.message
                      elsif chat.respond_to?(:content)
                        chat.content
                      else
                        chat
                      end
            content = content[:content] || content['content'] if content.is_a?(Hash)
            content = content.to_s.strip
            return content unless content.start_with?('```')

            content.sub(/\A```(?:json)?\n?/, '').sub(/\n?```\z/, '')
          end
        end
      end
    end
  end
end
