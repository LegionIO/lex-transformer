# frozen_string_literal: true

require 'spec_helper'
require 'amq/protocol'
require 'legion/extensions/transformer/runners/transform'
require 'legion/transport/exchanges/task'
require 'legion/extensions/transformer/transport/exchanges/task'

RSpec.describe 'Transformer stage publication' do
  subject(:runner) do
    stub_const('Legion::Extensions::Transformer::Runners::TransformHarness', Class.new do
      include Legion::Settings::Helper
      include Legion::Extensions::Transformer::Runners::Transform
    end).new
  end

  let(:target) { { function: 'deliver', runner_routing_key: 'test.receiver.deliver', runner_class: 'Test::Receiver' } }
  let(:received) { [] }
  let(:published_headers) { [] }

  before do
    Legion::Transport::Connection.setup
    @channel = Legion::Transport::Connection.session.create_channel
    @queue = @channel.queue_declare_without_recording_topology('transformer-test-target')
    @queue.bind('test', routing_key: 'test.receiver.deliver')
    @queue.subscribe(manual_ack: false) do |_delivery, properties, body|
      published_headers << properties.headers
      received << json_load(body)
    end
  end

  after do
    @channel.close
    Legion::Transport::Local.reset!
  end

  around do |example|
    Legion::Settings.with_overlay(data: { connected: false }, transport: { messages: { encrypt: false } }) { example.run }
  end

  it 'resolves the discovered task exchange and its original Ruby name to the shared task exchange' do
    exchange = Legion::Extensions::Transformer::Transport::Exchanges::Task.new
    expect(exchange.exchange_name).to eq('task')
    expect(Legion::Extensions::Transformer::Transport::Exchanges::Transformer).to equal(exchange.class)
  end

  it 'encodes class-based schemas in real AMQP table headers without changing caller options' do
    schema = { types: { id: Integer, name: String } }
    options = { schema: { types: { id: Integer } } }
    runner.transform(transformation: '{"id":2,"name":"Ada"}', schema: schema, engine_options: options, **target)
    expect(published_headers.size).to eq(1)
    expect(AMQ::Protocol::Table.encode(published_headers.first)).not_to be_empty
    expect(published_headers.first[:schema]).to eq(types: { id: 'Integer', name: 'String' })
    expect(received.first[:engine_options]).to eq(schema: { types: { id: 'Integer' } })
    expect(schema[:types][:id]).to equal(Integer)
    expect(options[:schema][:types][:id]).to equal(Integer)
  end

  it 'dispatches a disconnected generated route on the full nested exchange' do
    @queue.bind('lex.proof.nested', routing_key: 'lex.proof.nested.runners.business.deliver')
    runner.transform(transformation: '{"deliver":true}', function: 'deliver',
                     runner_routing_key: 'lex.proof.nested.runners.business.deliver')
    expect(received).to contain_exactly(include(args: { deliver: true }))
  end

  it 'retains the public Ruby methods and keeps dispatch helpers out of runner discovery' do
    runner_module = Legion::Extensions::Transformer::Runners::Transform
    expect(runner_module.public_instance_methods(false) | runner_module.methods(false)).to contain_exactly(:transform, :transform_chain)
    expect(runner_module.private_instance_methods(false)).to be_empty
    expect(runner.render_transformation('{"name":"<%= name %>"}', { name: 'Ada' })).to eq(name: 'Ada')
    runner.dispatch_transformed(target.merge(args: { value: 1 }))
    runner.dispatch_multiplied(target.merge(args: [{ value: 2 }, { value: 3 }]))
    runner.send_task(**target, args: { value: 4 }, engine: 'static')
    expect(received.map { |message| message[:args] }).to eq([{ value: 1 }, { value: 2 }, { value: 3 }, { value: 4 }])
    expect(received.last).to include(engine: 'static')
  end

  it 'returns accumulated data without publishing from transform_chain' do
    result = runner.transform_chain(steps: [{ transformation: '{"value":1}' }, { transformation: '{"final":<%= value + 1 %>}' }], task_id: 3)
    expect(result).to include(success: true, task_id: 3, value: 1, final: 2, args: { final: 2 })
    failed = runner.transform_chain(steps: [{ transformation: '{}', schema: { required: ['missing'] } }])
    expect(failed).to include(success: false, status: 'transformer.validation_failed')
    expect(received).to be_empty
  end

  it 'publishes only the final chain output through the real transport' do
    result = runner.transform(steps: [{ transformation: '{"value":1}' }, { transformation: '{"final":<%= value + 1 %>}' }], **target)
    expect(result).to include(success: true, result: { final: 2 }, durable: false)
    expect(received.map { |message| message[:args] }).to eq([{ final: 2 }])
  end

  it 'gives ephemeral fanout distinct message identities without inheriting the parent task identity' do
    outcome = runner.transform(transformation: '[{"value":1},{"value":2}]', task_id: 12, message_id: 'parent-message', **target)
    expect(outcome).to include(success: true, durable: false)
    expect(received.map { |message| message[:args] }).to eq([{ value: 1 }, { value: 2 }])
    expect(received.map { |message| message[:message_id] }.uniq.size).to eq(2)
    expect(received.map { |message| message[:message_id] }).not_to include('parent-message')
    expect(received).to all(include(parent_id: 12, master_id: 12, depth: 1))
    expect(received).to all(satisfy { |message| !message.key?(:task_id) })
  end

  it 'does not publish malformed JSON or scalar output' do
    expect(runner.transform(transformation: '{broken', **target)).to include(success: false)
    expect(runner.transform(transformation: '42', **target)).to include(success: false)
    expect(received).to be_empty
  end

  it 'executes named conditions with the real Conditioner client and never fails open' do
    definition = { transformation: '{"accepted":true}', conditions: { all: [{ fact: 'allowed', operator: 'equal', value: true }] } }
    metadata = { task_id: 17, parent_id: 11, master_id: 5, chain_id: 4, relationship_id: 9 }
    Legion::Settings.with_overlay(extensions: { transformer: { definitions: { gate: definition } } }) do
      expect(runner.transform(name: 'gate', args: { allowed: true }, **target, **metadata)).to include(success: true)
      expect(runner.transform(name: 'gate', args: { allowed: false }, **target, **metadata)).to include(success: false, status: 'task.skipped')
      definition[:conditions][:all].first[:operator] = 'invalid'
      expect(runner.transform(name: 'gate', args: { allowed: true }, **target, **metadata)).to include(success: false, status: 'transformer.failed')
      definition[:conditions] = {}
      expect(runner.transform(name: 'gate', args: {}, **target, **metadata)).to include(success: false, status: 'transformer.failed')

      definition[:conditions] = { all: [{ fact: 'allowed', operator: 'is_true' }, nil] }
      native = Legion::Extensions::Conditioner::Client.new
      expect(Legion::Extensions::Conditioner::Client).to receive(:new).once.and_return(native)
      expect(native).to receive(:evaluate).once.and_call_original
      expect { runner.transform(name: 'gate', args: { allowed: false }, **target, **metadata) }.to raise_error(NoMethodError)
    end
    expect(received).to contain_exactly(include(metadata.merge(target).merge(args: { accepted: true })))
  end

  it 'raises a rejected publication rather than reporting a successful handoff' do
    @channel.close
    Legion::Transport::Local.reset!
    expect { runner.transform(transformation: '{}', **target) }.to raise_error(Legion::Transport::PublishRejected)
  end
end
