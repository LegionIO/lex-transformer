# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Transformer::Definitions do
  it 'loads JSON-backed definitions from live extension settings' do
    config = json_load('{"extensions":{"transformer":{"definitions":{"notice":{"transformation":"{}","engine":"static"}}}}}')
    Legion::Settings.with_overlay(config) do
      expect(described_class.fetch(name: 'notice')).to include(transformation: '{}', engine: :static)
      expect(described_class.fetch(name: 'missing')).to be_nil
      expect(described_class.fetch(nil)).to be_nil
      expect(described_class.names).to eq([:notice])
    end
  end

  it 'accepts legacy names and option overrides, preferring canonical definitions for duplicate names' do
    original = { 'engine' => 'static', 'transformation' => '{"old":true}', 'engine_options' => { 'model' => 'initial', 'temperature' => 0.1 } }
    original['conditions'] = nil
    config = { 'lex-transformer' => { 'definitions' => { 'original' => original, 'notice' => original } },
               extensions: { transformer: { definitions: { notice: { transformation: '{"new":true}' } } } } }
    Legion::Settings.with_overlay(config) do
      entry = described_class.fetch('original')
      expect(entry).to include(engine: :static, engine_options: { model: 'initial', temperature: 0.1 })
      expect(described_class.merge_options(entry, model: 'override')).to eq(model: 'override', temperature: 0.1)
      expect(entry[:engine_options][:model]).to eq('initial')
      expect(described_class.names).to contain_exactly('original', :notice)
      expect(described_class.fetch(:notice)).to include(transformation: '{"new":true}', engine_options: {})
      client = Legion::Extensions::Transformer::Client.new
      expect(client.transform(name: 'notice', payload: {})).to include(success: true, result: { new: true })
      expect(client.transform(name: 'original', payload: {})).to include(success: true, result: { old: true })
    end
  end

  it 'rejects ambiguous condition keys before normalization can erase a predicate' do
    definition = { transformation: '{}', 'conditions' => false, conditions: nil }
    Legion::Settings.with_overlay(extensions: { transformer: { definitions: { ambiguous: definition } } }) do
      expect { described_class.fetch(:ambiguous) }.to raise_error(Legion::Extensions::Transformer::InvalidTransformation, /duplicate conditions/)
    end
  end

  it 'does not hide a malformed definitions configuration' do
    Legion::Settings.with_overlay(extensions: { transformer: { definitions: 'invalid' } }) do
      expect { described_class.fetch(name: 'notice') }.to raise_error(ArgumentError, /must be a Hash/)
    end
  end
end
