# frozen_string_literal: true

require 'legion/extensions/transformer/version'
require 'legion/settings'
require 'legion/json/helper'

module Legion
  module Extensions
    module Transformer
      extend Legion::Settings::Helper
      extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

      class InvalidTransformation < ArgumentError; end

      autoload :Client, 'legion/extensions/transformer/client'
      autoload :Definitions, 'legion/extensions/transformer/definitions'

      module Engines
        autoload :Base, 'legion/extensions/transformer/engines/base'
        autoload :Erb, 'legion/extensions/transformer/engines/erb'
        autoload :Jsonpath, 'legion/extensions/transformer/engines/jsonpath'
        autoload :Liquid, 'legion/extensions/transformer/engines/liquid'
        autoload :Llm, 'legion/extensions/transformer/engines/llm'
        autoload :Registry, 'legion/extensions/transformer/engines/registry'
        autoload :Static, 'legion/extensions/transformer/engines/static'
      end

      module Helpers
        autoload :SchemaValidator, 'legion/extensions/transformer/helpers/schema_validator'
      end

      def self.default_settings
        {
          definitions:           {},
          allowed_engines:       { static: true, erb: true, liquid: true, jsonpath: true, llm: true },
          default_engine:        'static',
          template_engine:       'erb',
          template_markers:      ['<%', '%>'],
          trusted_engines:       ['erb'],
          allow_trusted_engines: false,
          execution:             { max_depth: 100, max_fanout: 1000 },
          llm:                   { max_retries: 1, retry_delay_seconds: 1, caller: { extension: 'lex-transformer', mode: :transform } }
        }
      end

      def self.data_required?
        false
      end
    end
  end
end

Legion::Settings.merge_settings(:extensions, transformer: Legion::Extensions::Transformer.default_settings)
