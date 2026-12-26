# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'LLM client output boundary' do
  let(:client) { Legion::Extensions::Transformer::Client.new }
  let(:provider) { Module.new }

  before do
    stub_const('Legion::LLM', provider)
    allow(provider).to receive(:started?).and_return(true)
  end

  context 'when the optional runtime loads separately' do
    let(:request) { { transformation: 'Summarize', engine: :llm, payload: {} } }
    let(:unavailable) { 'Legion::LLM is not available or not started' }

    it 'keeps standalone transformations available without the LLM gem' do
      hide_const('Legion::LLM')
      expect { client.transform(**request) }.to raise_error(RuntimeError, unavailable)
      expect(client.transform(transformation: '{"ok":true}', payload: {})).to include(success: true, result: { ok: true })
    end

    it 'checks readiness on each call when a prompt has already defined the namespace' do
      runtime = stub_const('Legion::LLM', Module.new)
      stub_const('Legion::LLM::Inference::Prompt', Class.new)
      allow(runtime).to receive(:chat).and_return('{"topic":"ready"}')
      expect { client.transform(**request) }.to raise_error(RuntimeError, unavailable)

      allow(runtime).to receive(:started?).and_return(false, true)
      expect { client.transform(**request) }.to raise_error(RuntimeError, unavailable)
      expect(runtime).not_to have_received(:chat)
      expect(client.transform(**request)).to include(success: true, result: { topic: 'ready' })
      expect(runtime).to have_received(:started?).twice
      expect(runtime).to have_received(:chat).once
    end

    it 'propagates errors from an installed readiness method' do
      allow(provider).to receive(:started?).and_raise(NoMethodError, 'invalid runtime state')
      expect { client.transform(**request) }.to raise_error(NoMethodError, /invalid runtime state/)
      expect(provider).to have_received(:started?).once
    end
  end

  it 'rejects scalar provider JSON instead of succeeding without a dispatchable payload' do
    allow(provider).to receive(:chat).and_return('42')
    result = client.transform(transformation: 'Transform', engine: :llm, payload: {})
    expect(result).to include(success: false, status: 'transformer.failed')
  end

  it 'preserves the timeout code on an exhausted client failure' do
    allow(provider).to receive(:chat).and_raise(Timeout::Error, 'provider unavailable')
    result = client.transform(transformation: 'Transform', engine: :llm, engine_options: { max_retries: 0 }, payload: {})
    expect(result).to include(success: false, status: 'transformer.failed', error: 'timeout')
  end

  it 'accepts a text payload and reads the canonical chat response message' do
    response = Struct.new(:message).new({ role: :assistant, content: '{"topic":"done"}' })
    allow(provider).to receive(:chat).and_return(response)
    result = client.transform(transformation: 'Summarize', payload: 'plain text', engine: :llm, engine_options: { caller: { extension: 'lex-synapse' } })
    expect(result).to include(success: true, result: { topic: 'done' })
    expect(provider).to have_received(:chat).with(hash_including(message: including('plain text'), caller: { extension: 'lex-synapse' })).once
  end

  it 'uses the canonical structured request and returns only validated response data' do
    schema = { type: 'object', required: ['summary'] }
    allow(provider).to receive(:structured) do |messages:, schema:, **|
      expect(messages).to contain_exactly(include(role: :user, content: including('Summarize')))
      expect(schema[:required]).to eq(['summary'])
      { valid: true, data: { summary: 'done' }, raw: '{"summary":"done"}' }
    end
    result = client.transform(transformation: 'Summarize', payload: {}, engine: :llm, schema: schema,
                              engine_options: { structured: true, schema: schema })
    expect(result).to include(success: true, result: { summary: 'done' })
    expect(provider).to have_received(:structured).once
  end

  it 'rejects incomplete structured output without retrying a provider effect' do
    allow(provider).to receive(:structured).and_return(valid: false, error: 'incomplete', data: { partial: true })
    result = client.transform(transformation: 'Extract', payload: {}, engine: :llm,
                              engine_options: { structured: true, schema: { type: 'object' } })
    expect(result).to include(success: false, message: 'incomplete')
    expect(provider).to have_received(:structured).once
  end

  it 'lets programming errors propagate from the provider through both engine and client' do
    [NoMethodError, ArgumentError, TypeError].each do |error|
      allow(provider).to receive(:chat).and_raise(error, 'incorrect provider call')
      expect { client.transform(engine: :llm, transformation: 'Send', payload: {}) }.to raise_error(error, /incorrect provider call/)
    end
  end

  it 'stops a mixed-engine chain when provider output fails the schema' do
    allow(provider).to receive(:chat).and_return('{"name":"Alice"}')
    result = client.transform_chain(payload: {}, steps: [
                                      { transformation: 'Extract', engine: :llm, schema: { required_keys: ['email'] } },
                                      { transformation: '{"value":"<%= raise "executed" %>"}' }
                                    ])
    expect(result).to include(success: false, status: 'transformer.validation_failed')
  end
end
