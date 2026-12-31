# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Transformer::Client do
  subject(:client) { described_class.new }

  it 'returns accumulated context for transform_chain and only the final rendering for transform with steps' do
    payload = { name: 'world' }
    steps = [{ transformation: '{"greeting":"hello <%= name %>"}' }, { transformation: '{"message":"<%= greeting %>!"}' }]
    result = client.transform_chain(payload: payload, steps: steps)
    expect(result[:result]).to eq(name: 'world', greeting: 'hello world', message: 'hello world!', args: { message: 'hello world!' })
    expect(client.transform(payload: payload, steps: steps)).to include(success: true, result: { message: 'hello world!' })
    expect(payload).to eq(name: 'world')
  end

  it 'keeps the original context for an empty standalone chain and rejects an empty execution plan' do
    expect(client.transform_chain(payload: { input: 1 }, steps: [])).to include(success: true, result: { input: 1 })
    expect(client.transform(payload: { input: 1 }, steps: [])).to include(success: false)
  end

  it 'preserves plain text results for standalone templates and accepts text input' do
    result = client.transform(transformation: 'name: {{name}}', payload: 'original text')
    expect(result).to include(success: true, result: 'name: {{name}}')
  end

  it 'preserves business success fields without interpreting them as engine control results' do
    result = client.transform(transformation: '{"success":false,"reason":"business decision"}', payload: {})
    expect(result).to include(success: true, result: { success: false, reason: 'business decision' })
  end

  it 'does not permit ERB unless trusted engine execution is enabled' do
    Legion::Settings.with_overlay(extensions: { transformer: { allow_trusted_engines: false } }) do
      result = client.transform(transformation: '{"value":"<%= raise "executed" %>"}', payload: {})
      expect(result).to include(success: false, status: 'transformer.failed')
      expect(result[:message]).to include('trusted code')
    end
  end

  it 'honors the configured engine allowlist' do
    Legion::Settings.with_overlay(extensions: { transformer: { allowed_engines: { jsonpath: false } } }) do
      result = client.transform(transformation: 'item', engine: :jsonpath, payload: { item: { valid: true } })
      expect(result).to include(success: false)
      expect(result[:message]).to include('not allowed')
      expect(client.transform(transformation: '{"permitted":true}', payload: {})).to include(success: true)
    end
  end

  it 'rejects non-Boolean engine grants instead of treating truthy strings as permission' do
    Legion::Settings.with_overlay(extensions: { transformer: { allowed_engines: { static: 'false' } } }) do
      expect(client.transform(transformation: '{}', payload: {})).to include(success: false, error: 'ArgumentError')
    end
  end

  it 'never lets inherited symbol grants shadow a string-keyed denial' do
    Legion::Settings.with_overlay(extensions: { transformer: { allowed_engines: { 'jsonpath' => false } } }) do
      result = client.transform(transformation: 'item', engine: :jsonpath, payload: { item: { policy_bypass: true } })
      expect(result).to include(success: false, error: 'ArgumentError')
    end
  end

  it 'rejects malformed JSON rather than succeeding with unchanged text' do
    result = client.transform(transformation: '{broken', payload: {})
    expect(result).to include(success: false, error: 'Legion::JSON::ParseError')
  end

  it 'retains standalone JSONPath scalar results for original callers' do
    payload = { person: { name: 'Alice', count: 200 } }
    expect(client.transform(transformation: 'person.name', engine: :jsonpath, payload: payload)).to include(success: true, result: 'Alice')
    expect(client.transform(transformation: 'person.count', engine: :jsonpath, payload: payload)).to include(success: true, result: 200)
  end

  it 'rejects mixed fanout output' do
    result = client.transform(transformation: '[{"value":1},false]', payload: {})
    expect(result).to include(success: false)
  end

  it 'reads the local fanout bound dynamically without retaining a restrictive overlay' do
    Legion::Settings.with_overlay(extensions: { transformer: { execution: { max_fanout: 1 } } }) do
      expect(client.transform(transformation: '[{},{}]', payload: {})).to include(success: false)
    end
    expect(client.transform(transformation: '[{},{}]', payload: {})).to include(success: true, result: [{}, {}])
  end

  it 'rejects invalid local fanout limits instead of disabling the bound' do
    Legion::Settings.with_overlay(extensions: { transformer: { execution: { max_fanout: 'unlimited' } } }) do
      expect(client.transform(transformation: '[{}]', payload: {})).to include(success: false, error: 'ArgumentError')
    end
  end

  it 'enforces string-keyed settings schema fields and supported type names' do
    schema = json_load('{"required_keys":["name"],"types":{"age":"integer"}}')
    missing = client.transform(transformation: '{"age":2}', schema: schema, payload: {})
    wrong_type = client.transform(transformation: '{"name":"Alice","age":"2"}', schema: schema, payload: {})
    valid = client.transform(transformation: '{"name":"Alice","age":2}', schema: schema, payload: {})
    expect(missing).to include(success: false, status: 'transformer.validation_failed')
    expect(wrong_type).to include(success: false, status: 'transformer.validation_failed')
    expect(valid).to include(success: true, result: { name: 'Alice', age: 2 })
  end

  it 'rejects unknown schema types instead of bypassing them' do
    result = client.transform(transformation: '{"item":1}', schema: { types: { item: 'Kernel' } }, payload: {})
    expect(result).to include(success: false)
    expect(result[:message]).to include('unsupported schema type')
  end

  it 'validates every object in a fanout schema' do
    result = client.transform(transformation: '[{"id":1},{"id":"bad"}]', schema: { types: { id: 'Integer' } }, payload: {})
    expect(result).to include(success: false, status: 'transformer.validation_failed')
    expect(result[:errors].first).to include('item 1')
  end

  context 'with helper-backed named definitions and the real Conditioner client' do
    let(:condition) { { all: [{ fact: 'allowed', operator: 'equal', value: true }] } }
    let(:definition) { { transformation: '{"accepted":true}', conditions: condition } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { transformer: { definitions: { gated: definition } } }) { example.run }
    end

    it 'executes when the real condition returns valid true' do
      expect(client.transform(name: 'gated', payload: { allowed: true })).to include(success: true, result: { accepted: true })
    end

    it 'does not render when the condition returns valid false' do
      definition[:transformation] = '{"value":"<%= raise "executed" %>"}'
      expect(client.transform(name: 'gated', payload: { allowed: false })).to include(success: false, status: 'task.skipped')
    end

    it 'preserves the legacy all verdict for missing and null facts' do
      condition[:all].first.replace(fact: 'allowed', operator: 'is_true')
      [{}, { allowed: nil }].each do |payload|
        expect(client.transform(name: 'gated', payload: payload)).to include(success: true, result: { accepted: true })
      end
    end

    it 'uses the native verdict once even when its raw explanation disagrees' do
      condition.replace(any: [{ fact: 'allowed', operator: 'is_true' }])
      native = Legion::Extensions::Conditioner::Client.new
      expect(Legion::Extensions::Conditioner::Client).to receive(:new).once.and_return(native)
      expect(native).to receive(:evaluate).with(conditions: condition, values: { allowed: 0 }).once.and_wrap_original do |evaluate, **input|
        tuple = evaluate.call(**input)
        expect(tuple).to include(valid: false, explanation: include(valid: true, rules: [include(actual: 0, result: 0)]))
        tuple
      end
      expect(client.transform(name: 'gated', payload: { allowed: 0 })).to include(success: false, status: 'task.skipped')
    end

    it 'never fails open for a malformed condition' do
      condition[:all].first[:operator] = 'unsupported_operator'
      result = client.transform(name: 'gated', payload: { allowed: true })
      expect(result).to include(success: false, error: 'Legion::Extensions::Conditioner::ConfigurationError')
    end

    it 'fails clearly when the Conditioner dependency cannot load' do
      allow(client).to receive(:require).with('legion/extensions/conditioner/client').and_raise(LoadError, 'missing conditioner')
      expect(client.transform(name: 'gated', payload: { allowed: true })).to include(success: false, error: 'LoadError')
    end

    it 'does not reinterpret a missing definition as a direct transformation' do
      expect(client.transform(name: 'absent', payload: {})).to include(success: false, error: 'definition_not_found')
    end
  end
end
