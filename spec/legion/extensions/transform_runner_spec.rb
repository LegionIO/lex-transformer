# frozen_string_literal: true

require 'spec_helper'
require 'amq/protocol'
require 'tmpdir'
require 'legion/extensions/transformer/runners/transform'
require 'legion/transport/exchanges/task'

RSpec.describe Legion::Extensions::Transformer::Runners::Transform do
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
    @queue = @channel.queue_declare_without_recording_topology('transformer-persisted-target')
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
    Dir.mktmpdir('transformer-tasks') do |directory|
      configuration = { adapter: 'sqlite', connected: false, creds: { database: File.join(directory, 'tasks.db') },
                        local: { enabled: false }, cache: { static_cache: false, auto_enable: false },
                        migrations: { auto_migrate: true }, models: { autoload: true, continue_on_load_fail: false } }
      previous = Legion::Settings.loader.settings[:data]
      Legion::Settings.loader.settings[:data] = Legion::Settings::DeepMerge.deep_merge(previous, configuration)
      begin
        Legion::Settings.with_overlay(transport: { messages: { encrypt: false } }) do
          Legion::Data.setup_global
          example.run
        ensure
          Legion::Data.shutdown
        end
      ensure
        Legion::Settings.loader.settings[:data] = previous
      end
    end
  end

  def task_create(**values)
    Legion::Data::Model::Task.create({ status: 'transformer.queued' }.merge(values)).values
  end

  it 'delivers function-backed tasks to generated and explicit routes on the registered extension exchange' do
    extension = Legion::Data::Model::Extension.create(name: 'proof', namespace: 'Proof', exchange: 'lex.proof')
    receiver = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'business', queue: 'business',
                                                  namespace: 'Proof::Business', routing_key: 'lex.proof.runners.business')
    action = Legion::Data::Model::Function.create(runner_id: receiver.id, name: 'deliver')
    @queue.bind('lex.proof', routing_key: 'lex.proof.runners.business.deliver')
    @queue.bind('lex.proof', routing_key: 'lex.proof.custom.deliver')
    task = task_create(function_id: action.id)
    result = runner.transform(transformation: '{"x":1}', function_id: action.id, runner_id: receiver.id, task_id: task[:id],
                              schema: { types: { x: Integer } }, relationship_id: 7)
    expect(result).to include(success: true, args: { x: 1 }, task_id: task[:id], relationship_id: 7)
    runner.send_task(function_id: action.id, runner_routing_key: 'lex.proof.custom.deliver', args: { y: 2 }, engine: 'static')
    expect(received).to contain_exactly(include(args: { x: 1 }, runner_id: receiver.id, function: 'deliver'), include(args: { y: 2 }, engine: 'static'))
    expect(published_headers.map { |headers| AMQ::Protocol::Table.encode(headers) }).to all(be_a(String))
    expect(published_headers.first[:schema]).to eq(types: { x: 'Integer' })
  end
  it 'uses the registered route when a function target also carries the legacy runner route' do
    extension = Legion::Data::Model::Extension.create(name: 'proof', namespace: 'Proof', exchange: 'lex.proof')
    receiver = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'business', queue: 'business',
                                                  namespace: 'Proof::Business', routing_key: 'lex.proof.runners.business')
    action = Legion::Data::Model::Function.create(runner_id: receiver.id, name: 'deliver')
    @queue.bind('lex.proof', routing_key: 'lex.proof.runners.business.deliver')

    runner.send_task(function_id: action.id, runner_routing_key: 'lex.proof.business.deliver',
                     args: { value: 3 }, engine: 'static')

    expect(received).to contain_exactly(include(args: { value: 3 }, function: 'deliver'))
  end

  it 'retains the existing canonical receipt and native lineage through an identity mapping' do
    extension = Legion::Data::Model::Extension.create(name: 'proof', namespace: 'Proof', exchange: 'lex.proof')
    receiver = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'business', queue: 'business',
                                                  namespace: 'Proof::Business', routing_key: 'lex.proof.runners.business')
    trigger = Legion::Data::Model::Function.create(runner_id: receiver.id, name: 'collect')
    action = Legion::Data::Model::Function.create(runner_id: receiver.id, name: 'deliver')
    chain = Legion::Data::Model::Chain.create(name: 'proof-chain')
    relationship = Legion::Data::Model::Relationship.create(trigger_id: trigger.id, action_id: action.id, chain_id: chain.id,
                                                            transformation: '$.results', options: json_dump({ engine: 'jsonpath' }))
    receipt = { success: true, repository: 'example/project', events: [{ id: 'event-1' }] }
    parent = task_create(function_id: trigger.id, status: 'task.completed', tenant_id: 'tenant-1', results: json_dump(receipt))
    original = { repository: 'example/project' }
    options = { function_id: action.id, function: 'deliver', runner_class: receiver.namespace,
                runner_routing_key: 'lex.proof.runners.business.deliver', routing_key: 'task.subtask.transform',
                parent_id: parent[:id], master_id: parent[:id],
                chain_id: chain.id, relationship_id: relationship.id, tenant_id: 'tenant-1',
                args: receipt, results: receipt, function_args: original, transformation: '$.results', engine: 'jsonpath' }
    canonical = { message_type: 'transform', options: options }
    task = task_create(function_id: action.id, parent_id: parent[:id], master_id: parent[:id], relationship_id: relationship.id, tenant_id: 'tenant-1',
                       payload: json_dump(canonical), function_args: json_dump(receipt))
    @queue.bind('lex.proof', routing_key: options[:runner_routing_key])

    expect(runner.transform(task_id: task[:id], **options)).to include(success: true, args: receipt)
    stored = Legion::Data::Model::Task[task[:id]]
    expect(json_load(stored.payload)).to eq(canonical.merge(options: options.merge(task_id: task[:id],
                                                                                   definition_version: received.first[:definition_version],
                                                                                   schema: nil, engine_options: {})))
    expect(json_load(stored.function_args)).to eq(json_load(Legion::Data::Model::Task[parent[:id]].results))
    expect(received).to contain_exactly(include(options.slice(:function_id, :function, :parent_id, :master_id, :chain_id, :relationship_id, :tenant_id)
                                                     .merge(task_id: task[:id], args: receipt)))
  end

  it 'preserves the native Task template binding only for enabled ERB operations' do
    task = task_create
    engine = Legion::Extensions::Transformer::Engines::Erb.new
    template = '<%= task.status %>'
    RSpec::Mocks.with_temporary_scope do
      Legion::Settings.with_overlay(extensions: { transformer: { allow_trusted_engines: false } }) do
        expect(Legion::Data::Model::Task).not_to receive(:[])
        expect { engine.render(template, { task_id: task[:id] }) }.to raise_error(Legion::Extensions::Transformer::InvalidTransformation)
      end
    end
    expect(engine.render(template, { task_id: task[:id] })).to eq('transformer.queued')
    expect(Legion::Data::Model::Task[task[:id]].status).to eq('transformer.queued')
    expect(received).to be_empty
  end

  it 'records scalar client output as a failed stage without dispatch' do
    task = task_create
    result = runner.transform(transformation: 'value', engine: :jsonpath, args: { value: 'plain text' }, task_id: task[:id], **target)
    expect(result).to include(success: false, status: 'transformer.failed')
    expect(Legion::Data::Model::Task[task[:id]].status).to eq('transformer.failed')
    expect(received).to be_empty
  end

  it 'creates distinct fanout children and directly publishes their own identities and arguments' do
    parent = task_create
    first = runner.transform(transformation: '[{"id":1},{"id":2}]', task_id: parent[:id], message_id: 'parent-message', **target)
    children = Legion::Data::Model::Task.where(parent_id: parent[:id]).order(:id).all.map(&:values)
    expect(first).to include(success: true, durable: false)
    expect(children.size).to eq(2)
    expect(children.map { |child| json_load(child[:function_args]) }).to eq([{ id: 1 }, { id: 2 }])
    expect(children.map { |child| json_load(child[:payload])[:args] }).to eq([{ id: 1 }, { id: 2 }])
    expect(children).to all(include(status: 'task.queued', master_id: parent[:id], depth: 1))
    expect(received.map { |message| message[:args] }).to eq([{ id: 1 }, { id: 2 }])
    expect(received.map { |message| message[:task_id] }).to eq(children.map { |child| child[:id] })
    expect(received.map { |message| message[:message_id] }.uniq.size).to eq(2)
    expect(received.map { |message| message[:message_id] }).not_to include('parent-message')
    expect(Legion::Data::Model::Task.where(id: parent[:id]).get(:status)).to eq('task.multiplied')

    second = runner.transform(transformation: '[{"id":3}]', task_id: parent[:id], **target)
    expect(second).to include(success: true, duplicate: true, status: 'task.multiplied')
    expect(received.size).to eq(2)
  end

  it 'tracks every connected legacy scheduled fanout item without requiring a parent task' do
    extension = Legion::Data::Model::Extension.create(name: 'proof', namespace: 'Proof', exchange: 'lex.proof')
    receiver = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'business', queue: 'business',
                                                  namespace: 'Proof::Business', routing_key: 'lex.proof.runners.business')
    action = Legion::Data::Model::Function.create(runner_id: receiver.id, name: 'deliver')
    @queue.bind('lex.proof', routing_key: 'lex.proof.runners.business.deliver')

    outcome = runner.transform(transformation: '[{"id":1},{"id":2}]', function_id: action.id,
                               function: 'deliver', runner_class: receiver.namespace, args: { batch: 1 })
    children = Legion::Data::Model::Task.where(function_id: action.id).order(:id).all
    expect(outcome).to include(success: true, durable: false)
    expect(children.size).to eq(2)
    expect(children.map(&:id).uniq.size).to eq(2)
    expect(children.map { |child| json_load(child.function_args) }).to eq([{ id: 1 }, { id: 2 }])
    expect(children.map(&:values)).to all(include(status: 'task.queued', parent_id: nil, master_id: nil, depth: 1))
    expect(received.map { |message| message[:task_id] }).to eq(children.map(&:id))
    expect(received.map { |message| message[:args] }).to eq([{ id: 1 }, { id: 2 }])
    expect(received.map { |message| message[:message_id] }.uniq.size).to eq(2)
  end

  it 'rejects Array output under an object schema before creating or publishing children' do
    task = task_create
    outcome = runner.transform(transformation: '$.results.dispatch', engine: :jsonpath, schema: { type: 'object', required: ['value'] },
                               results: { dispatch: [{ value: 2 }] }, task_id: task[:id], **target)
    expect(outcome).to include(success: false, status: 'transformer.validation_failed')
    expect(Legion::Data::Model::Task[task[:id]].status).to eq('transformer.validation_failed')
    expect(Legion::Data::Model::Task.where(parent_id: task[:id]).count).to eq(0)
    expect(received).to be_empty
  end

  it 'preserves metadata and serializes only final chain output into the ordinary task row' do
    parent = task_create
    task = task_create(parent_id: parent[:id], master_id: parent[:id])
    metadata = { parent_id: parent[:id], master_id: parent[:id], principal_id: 'principal-1', principal_type: 'service',
                 worker_id: 'worker-1', tenant_id: 'tenant-1', correlation_id: 'correlation', source: 'scheduler',
                 schedule_id: 'schedule', occurrence_id: 'occurrence', depth: 1, schema: { required_keys: ['final'] }, engine_options: { custom: true } }
    outcome = runner.transform(steps:   [{ transformation: '{"initial":"input"}' }, { transformation: '{"final":"<%= initial %>"}' }],
                               task_id: task[:id], **metadata, **target)
    expect(outcome).to include(success: true, result: { final: 'input' }, durable: false)
    expect(received.size).to eq(1)
    expect(received.first).to include(metadata.merge(task_id: task[:id], args: { final: 'input' }))
    stored = Legion::Data::Model::Task[task[:id]].values
    expect(stored[:status]).to eq('task.queued')
    expect(json_load(stored[:function_args])).to eq(final: 'input')
    expect(json_load(stored[:payload])).to include(metadata.merge(definition_version: outcome[:definition_version]))
  end

  it 'keeps rendered identity and routing fields inside business arguments' do
    task = task_create
    outcome = runner.transform(transformation: '{"task_id":999,"function":"wrong","principal_id":"wrong"}',
                               task_id: task[:id], principal_id: 'trusted', **target)
    expect(outcome).to include(success: true)
    expect(received.first).to include(task_id: task[:id], function: 'deliver', principal_id: 'trusted',
                                      args: { task_id: 999, function: 'wrong', principal_id: 'wrong' })
  end

  it 'records schema failures as JSON without publishing a target' do
    task = task_create
    outcome = runner.transform(transformation: '{"id":"wrong"}', schema: { types: { id: 'integer' } }, task_id: task[:id], **target)
    expect(outcome).to include(success: false, status: 'transformer.validation_failed')
    expect(received).to be_empty
    stored = Legion::Data::Model::Task[task[:id]].values
    expect(stored[:status]).to eq('transformer.validation_failed')
    expect(json_load(stored[:results])).to include(success: false, status: 'transformer.validation_failed')
  end

  it 'records rendering errors without publishing a target' do
    task = task_create
    expect(runner.transform(transformation: '{broken', task_id: task[:id], **target)).to include(success: false, status: 'transformer.failed')
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('transformer.failed')
    expect(received).to be_empty
  end

  it 'does not interfere with running or terminal target tasks' do
    %w[task.running running task.failed task.completed task.cancelled].each do |status|
      task = task_create(status: status)
      expect(runner.transform(transformation: '{}', task_id: task[:id], **target)).to include(duplicate: true, status: status)
      expect(Legion::Data::Model::Task[task[:id]][:status]).to eq(status)
    end
    expect(received).to be_empty
  end

  it 'accepts legacy completed deliveries without dispatching or changing the target' do
    %w[completed complete multiplied].each do |status|
      task = task_create(status: status)
      expect(runner.transform(transformation: '{}', task_id: task[:id], **target))
        .to include(success: true, duplicate: true, status: status)
      expect(Legion::Data::Model::Task[task[:id]][:status]).to eq(status)
    end
    expect(received).to be_empty
  end

  it 'does not dispatch cancelled tasks' do
    task = task_create(cancelled_at: Time.now)
    expect(runner.transform(transformation: '{}', task_id: task[:id], **target)).to include(success: false, status: 'task.cancelled')
    expect(received).to be_empty
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('task.cancelled')
  end

  it 'bounds fanout before creating any child' do
    task = task_create
    Legion::Settings.with_overlay(extensions: { transformer: { execution: { max_fanout: 1 } } }) do
      expect(runner.transform(transformation: '[{},{}]', task_id: task[:id], **target)).to include(success: false)
    end
    expect(Legion::Data::Model::Task.where(parent_id: task[:id]).count).to eq(0)
    expect(received).to be_empty
  end

  it 'checks child depth before changing task rows or publishing' do
    task = task_create
    Legion::Settings.with_overlay(extensions: { transformer: { execution: { max_depth: 1 } } }) do
      expect { runner.transform(transformation: '[{}]', task_id: task[:id], depth: 1, **target) }
        .to raise_error(ArgumentError, 'fanout depth exceeds 1')
    end
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('transformer.queued')
    expect(Legion::Data::Model::Task.where(parent_id: task[:id]).count).to eq(0)
    expect(received).to be_empty
  end

  it 'raises rejected publication without pretending persisted rows guarantee delivery' do
    task = task_create
    @channel.close
    Legion::Transport::Local.reset!
    expect { runner.transform(transformation: '{}', task_id: task[:id], **target) }.to raise_error(Legion::Transport::PublishRejected)
    expect(Legion::Data::Model::Task[task[:id]][:status]).to eq('task.queued')
  end
end
