# frozen_string_literal: true

require File.expand_path('lib/legion/extensions/transformer/version', __dir__)

Gem::Specification.new do |spec|
  spec.name          = 'lex-transformer'
  spec.version       = Legion::Extensions::Transformer::VERSION
  spec.authors       = ['LegionIO maintainers']

  spec.summary       = 'Payload transformation engine for LegionIO task chains'
  spec.description   = 'Template-based payload transformation between tasks with multiple engines, schema validation, and composition'
  spec.homepage      = 'https://github.com/LegionIO/lex-transformer'
  spec.license       = 'MIT'
  spec.required_ruby_version = '>= 3.4'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/LegionIO/lex-transformer'
  spec.metadata['documentation_uri'] = 'https://github.com/LegionIO/lex-transformer'
  spec.metadata['changelog_uri'] = 'https://github.com/LegionIO/lex-transformer/blob/main/CHANGELOG.md'
  spec.metadata['bug_tracker_uri'] = 'https://github.com/LegionIO/lex-transformer/issues'
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    `git ls-files -z`.split("\x0").reject { |f| f.match(%r{^(test|spec|features)/}) }
  end
  spec.require_paths = ['lib']

  spec.add_dependency 'legion-cache',     '>= 1.3.11'
  spec.add_dependency 'legion-crypt',     '>= 1.4.9'
  spec.add_dependency 'legion-data',      '>= 1.11.0'
  spec.add_dependency 'legion-json',      '>= 1.2.1'
  spec.add_dependency 'legion-logging',   '>= 1.3.2'
  spec.add_dependency 'legion-settings',  '>= 1.4.5'
  spec.add_dependency 'legion-transport', '>= 1.4.32'
  spec.add_dependency 'lex-conditioner',  '>= 0.4.0'
  spec.add_dependency 'tilt',             '>= 2.3'
end
