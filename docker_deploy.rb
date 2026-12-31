#!/usr/bin/env ruby
# frozen_string_literal: true

require 'legion/logging'
require File.expand_path('lib/legion/extensions/transformer/version', __dir__)

Legion::Extensions::Transformer.extend(Legion::Logging::Helper)

image = "legionio/lex-transformer:v#{Legion::Extensions::Transformer::VERSION}"
latest = 'legionio/lex-transformer:latest'
commands = [
  ['build', '--tag', image, '.'],
  ['push', image],
  ['tag', image, latest],
  ['push', latest]
]
commands.each do |arguments|
  Legion::Extensions::Transformer.log.info "Docker #{arguments.join(' ')}"
  next if system('docker', *arguments)

  Legion::Extensions::Transformer.log.error "Docker #{arguments.first} failed"
  exit 1
end
Legion::Extensions::Transformer.log.info 'Docker publication completed'
