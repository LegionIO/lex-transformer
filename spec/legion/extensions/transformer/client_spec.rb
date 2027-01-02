# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Transformer::Client do
  subject(:client) { described_class.new }

  it 'selects only the next argument object from a relationship result and enforces the saved schema' do
    args = { scope_ref: 'example', operation_id: 'process', input_ref: 'item-2', input_digest: 'a' * 64 }
    mapping = { transformation: '$.results.next', engine: 'jsonpath', schema: { type: 'object', required: args.keys.map(&:to_s) }, engine_options: {} }
    result = { request_revision: 2, next: args }
    input = { results: result, args: result, function_args: { input_ref: 'item-1' } }
    original = json_dump(input)
    expect(client.transform(payload: input, **mapping)).to include(success: true, result: args, definition_version: be_a(String))
    expect(json_dump(input)).to eq(original)
    incomplete = result.merge(next: args.except(:input_digest))
    invalid = input.merge(results: incomplete, args: incomplete)
    expect(client.transform(payload: invalid, **mapping)).to include(success: false, status: 'transformer.validation_failed')
  end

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

  context 'with named definitions' do
    let(:definition) { { transformation: '{"accepted":true}', conditions: { all: [{ fact: 'allowed', operator: 'is_true' }] } } }

    around do |example|
      Legion::Settings.with_overlay(extensions: { transformer: { definitions: { gated: definition } } }) { example.run }
    end

    it 'refuses every non-null condition before resolving the engine, even with an asserted pass' do
      expect(Legion::Extensions::Transformer::Engines::Registry).not_to receive(:detect)
      [definition[:conditions], false, {}, 'malformed'].each do |condition|
        Legion::Settings.with_overlay(extensions: { transformer: { definitions: { gated: { conditions: condition } } } }) do
          expect(client.transform(name: 'gated', payload: { allowed: true }, passed: true))
            .to include(success: false, status: 'transformer.failed', reason: :condition_requires_relationship)
        end
      end
    end

    it 'preserves explicit template precedence over a name' do
      expect(client.transform(name: :gated, transformation: '{"literal":true}', payload: {})).to include(success: true, result: { literal: true })
    end

    it 'uses caller overrides with an unconditional named mapping' do
      config = { definitions: { select: { engine: 'static', transformation: '$.item' } } }
      Legion::Settings.with_overlay(extensions: { transformer: config }) do
        expect(client.transform(name: 'select', engine: :jsonpath, payload: { item: { value: 2 } })).to include(success: true, result: { value: 2 })
      end
    end

    it 'does not reinterpret a missing definition as a direct transformation' do
      expect(client.transform(name: 'absent', payload: {})).to include(success: false, error: 'definition_not_found')
    end
  end
end
