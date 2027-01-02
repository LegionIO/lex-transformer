# frozen_string_literal: true

require 'spec_helper'
require 'amq/protocol'
require 'tmpdir'
require 'legion/extensions/transformer/runners/transform'
require 'legion/transport/exchanges/task'
require 'transformer_stage'

RSpec.describe Legion::Extensions::Transformer::Runners::Transform do
  include TransformerStage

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

  context 'with a bound relationship' do
    [true, 'false', nil].each do |location|
      it "refuses fleet delivery to a remote-capable action with saved local_operation=#{location.inspect}" do
        packet = managed_packet(edge_options: { local_operation: location })
        saved = managed_child.values
        bind_destination
        outcome = runner.transform(**packet, local_operation: false)
        expect(received).to be_empty
        expect(managed_child.values).to eq(saved)
        expect(outcome).to include(status: 'task.blocked', reason: :stage_identity_mismatch)
      end
    end

    it 'keeps a fleet mapping on its saved route despite a caller claiming local delivery' do
      condition = '{"all":[{"fact":"results.outcome","operator":"equal","value":"accepted"}]}'
      packet = managed_packet(condition: condition, edge_options: { local_operation: false })
      bind_destination
      expect(runner.transform(**packet, local_operation: true)).to include(success: true)
      expect(received).to contain_exactly(include(task_id: 12, args: { value: 2 }))
    end

    [0, 5].each do |delay|
      it "hands off one mapped child of a local root after a #{delay}s relationship delay" do
        condition = '{"all":[{"fact":"results.outcome","operator":"equal","value":"accepted"}]}' if delay.positive?
        packet = managed_packet(direct: true, delay: delay, source: { remote_invocable: false }, source_exchange: nil, condition: condition)
        root = Legion::Data::Model::Task[10].values
        bind_destination
        expect(runner.transform(**packet)).to include(success: true, task_id: 12, args: { value: 2 }, durable: false)
        expect(runner.transform(**packet)).to include(duplicate: true, status: 'task.queued')
        expect(received).to contain_exactly(include(task_id: 12, parent_id: 10, master_id: 10, chain_id: 4, relationship_id: 5,
                                                    function_id: packet[:function_id], args: { value: 2 }))
        expect(managed_child.task_delay).to eq(delay)
        expect(json_load(managed_child.payload)).to include(json_load(root[:payload]))
        expect(Legion::Data::Model::Task[10].values).to eq(root)
      end
    end

    it 'accepts a completed local trigger with a canonical envelope and checks its deadline' do
      packet = managed_packet(source: { remote_invocable: false })
      bind_destination
      parent = Legion::Data::Model::Task[11]
      saved = json_load(parent.payload)
      parent.update(payload: json_dump(saved.merge(options: saved[:options].merge(deadline_at: '2001-01-01T00:00:00Z'))))
      expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
      expect(received).to be_empty
      parent.update(payload: json_dump(saved))
      expect(runner.transform(**packet)).to include(success: true, task_id: 12)
      expect(received).to contain_exactly(include(args: { value: 2 }))
    end

    it 'recognizes a locally run remote-capable root on a later hop with a separate parent' do
      packet = managed_packet
      root = Legion::Data::Model::Task[10]
      root.update(payload: json_dump(json_load(root.payload).slice(:entry_binding)))
      bind_destination
      expect(runner.transform(**packet)).to include(success: true)
      expect(received).to contain_exactly(include(parent_id: 11, master_id: 10, args: { value: 2 }))
    end

    [{ child_remote: false }, { child_remote: false, delay: 5 }, { child_exchange: ' ' }, { source: { active: false } },
     { source: { tenant_id: 'other' } }].each do |attributes|
      it "holds an ineligible registration even under its own graph revision: #{attributes}" do
        source = attributes.fetch(:source, {}).merge(remote_invocable: false)
        packet = managed_packet(direct: true, **attributes, source: source)
        original = managed_child.values
        bind_destination
        expect(runner.transform(**packet)).to include(status: 'task.blocked', reason: :stage_identity_mismatch)
        expect(managed_child.values).to eq(original)
        expect(received).to be_empty
      end
    end

    it 'rejects an incomplete canonical envelope or cancelled local root' do
      packet = managed_packet(direct: true, source: { remote_invocable: false })
      bind_destination
      root = Legion::Data::Model::Task[10]
      payload = root.payload
      [{ message_type: 'dynamic' }, { options: nil }, { execution: {} }].each do |fields|
        root.update(payload: json_dump(json_load(payload).merge(fields)))
        expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
      end
      root.update(payload: payload, bound_submission_key: 'b' * 64)
      expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
      root.update(bound_submission_key: nil, cancelled_at: Time.now)
      expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
      expect(received).to be_empty
    end

    it 'claims two concurrent decoded deliveries once and publishes the mapped arguments under the original identity' do
      packet = managed_packet
      original = json_load(managed_child.payload)
      bind_destination
      receiver = runner
      ready = Queue.new
      start = Queue.new
      allow(Legion::Data::Model::Task).to receive(:update_bound).and_wrap_original do |write, **args|
        if args[:expected_task][:status] == 'transformer.queued'
          ready << true
          raise 'claim rendezvous timed out' unless start.pop(timeout: 10)
        end
        write.call(**args)
      end
      engine = Legion::Extensions::Transformer::Engines::Registry.fetch(:jsonpath)
      expect(engine).to receive(:render).twice.and_call_original
      expect(receiver).to receive(:send_task).once.and_wrap_original do |send_task, **options|
        expect(managed_child.status).to eq('task.queued')
        expect(json_load(managed_child.function_args)).to eq(value: 2)
        send_task.call(**options)
      end
      workers = Array.new(2) do
        Thread.new do
          Legion::Settings.with_overlay(transport: { messages: { encrypt: false } }) { receiver.transform(**packet) }
        end
      end
      begin
        2.times { expect(ready.pop(timeout: 10)).to be(true) }
      ensure
        2.times { start << true }
        outcomes = workers.map(&:value)
      end
      expect(outcomes).to contain_exactly(include(success: true, args: { value: 2 }, result: { value: 2 }, task_id: 12, durable: false),
                                          include(duplicate: true, task_id: 12, durable: false))
      expect(receiver.transform(**packet)).to include(duplicate: true, status: 'task.queued')
      expect(Legion::Data::Model::Task.count).to eq(3)
      metadata = original[:options].slice(*Legion::Transport::Task::Protocol::METADATA_FIELDS, :runner_id)
      expect(received).to contain_exactly(include(metadata.merge(args: { value: 2 })))
      expect(published_headers.first).to include(metadata.except(:runner_id))
      expect(received.first).not_to have_key(:entry_binding)
      expect(managed_child.status).to eq('task.queued')
      saved = json_load(managed_child.payload)
      expect(saved).to include(original.except(:options, :message_type))
      expect(saved[:message_type]).to eq('dynamic')
      expect(saved[:options]).to eq(original[:options].except(:type).merge(args: { value: 2 }, exchange: 'lex.example',
                                                                           routing_key: packet[:runner_routing_key],
                                                                           definition_version: received.first[:definition_version]))
    end

    it 'requires the saved passing stage for a conditional edge and keeps mapped identity fields inside args' do
      mapped = { value: 2, task_id: 9, tenant_id: 'other', function: 'other', routing_key: 'other' }
      packet = managed_packet(mapping: mapped, condition: '{"all":[{"fact":"results.outcome","operator":"equal","value":"accepted"}]}')
      bind_destination
      original = json_load(managed_child.payload)
      managed_child.update(payload: json_dump(original.except(:conditioner_publication)))
      expect(runner.transform(**packet, passed: true)).to include(success: false, reason: :stage_identity_mismatch)
      expect(received).to be_empty
      managed_child.update(payload: json_dump(original))
      expect(runner.transform(**packet)).to include(success: true, args: mapped)
      expect(received).to contain_exactly(include(task_id: 12, tenant_id: 'tenant-1', function: 'run', args: mapped))
      expect(json_load(managed_child.payload)[:conditioner_publication]).to eq(original[:conditioner_publication])
    end

    it 'refuses input, tenant, lineage, route, rule, parent or graph drift before rendering' do
      packet = managed_packet
      original = managed_child.values
      expect(Legion::Extensions::Transformer::Client).not_to receive(:new)
      [{ args: { bad: true } }, { results: {} }, { function_args: {} }, { message_id: 15 }, { correlation_id: 'other' },
       { tenant_id: 'other' }, { parent_id: 10 }, { runner_routing_key: 'other' }, { routing_key: 'other' }, { schema: {} },
       { engine: 'static' }, { transformation: '{}' }, { name: 'other' }, { steps: [] }, { engine_options: {} }].each do |change|
        expect(runner.transform(**packet, **change)).to include(success: false, reason: :stage_identity_mismatch)
      end
      parent = Legion::Data::Model::Task[11]
      results = parent.results
      parent.update(results: '{}')
      expect(runner.transform(**packet)).to include(success: false, reason: :stage_identity_mismatch)
      parent.update(results: results)
      Legion::Data::Model::Relationship[5].update(delay: 1, allow_new_chains: true)
      expect(runner.transform(**packet)).to include(success: false, reason: :stage_identity_mismatch)
      expect(managed_child.values).to eq(original)
      expect(received).to be_empty
    end

    it 'checks the entire graph again after storing the mapped payload and restores on a lost guard' do
      packet = managed_packet
      original = managed_child.values
      allow(Legion::Data::Model::Task).to receive(:update_bound).and_wrap_original do |write, **args|
        if args[:values][:status] == 'task.queued'
          expect(json_load(managed_child.function_args)).to eq(value: 2)
          Legion::Data::Model::Relationship[6].update(active: true)
        end
        write.call(**args)
      end
      expect(runner.transform(**packet)).to include(success: false, reason: :stage_identity_mismatch)
      expect(managed_child.values).to eq(original)
      expect(received).to be_empty
    end

    it 'does not adopt an intervening cancellation as a new preparation snapshot' do
      packet = managed_packet
      allow(Legion::Data::Model::Task).to receive(:update_matching).and_wrap_original do |write, **args|
        managed_child.update(status: 'task.cancelled', cancelled_at: Time.now)
        write.call(**args)
      end
      expect(runner.transform(**packet)).to include(success: false)
      expect(managed_child.status).to eq('task.cancelled')
      expect(json_load(managed_child.function_args)).to eq(packet[:args])
      expect(received).to be_empty
    end

    it 'does not overwrite a newer outcome when a slow engine fails' do
      packet = managed_packet
      allow(Legion::Extensions::Transformer::Engines::Registry.fetch(:jsonpath)).to receive(:render) do
        managed_child.update(status: 'task.completed', results: '{"saved":true}')
        { success: false, error: 'late failure' }
      end
      expect(runner.transform(**packet)).to include(duplicate: true, status: 'task.completed')
      expect(json_load(managed_child.results)).to eq(saved: true)
      expect(received).to be_empty
    end

    it 'blocks a missing or disconnected Task without falling back to the explicit route' do
      packet = managed_packet
      expect(Legion::Extensions::Transformer::Client).not_to receive(:new)
      Legion::Settings.with_overlay(data: { connected: false }) do
        expect(runner.transform(**packet)).to include(status: 'task.blocked', reason: :stage_storage_unavailable)
        expect(runner.send_task(**packet)).to include(status: 'task.blocked', reason: :stage_storage_unavailable)
      end
      expect(runner.transform(**packet, task_id: 99)).to include(status: 'task.blocked', reason: :stage_storage_unavailable)
      expect(runner.transform(**packet.except(:task_id))).to include(status: 'task.blocked')
      expect(received).to be_empty
    end

    it 'does not let direct helpers bypass a managed claim or mistake a stripped binding for legacy work' do
      packet = managed_packet
      bind_destination
      expect(runner.dispatch_transformed(packet)).to include(status: 'task.blocked')
      expect(runner.send_task(**packet)).to include(status: 'task.blocked')
      expect(runner.dispatch_multiplied(packet.merge(args: [{ value: 2 }]))).to include(status: 'task.blocked')
      stripped = json_load(managed_child.payload).slice(:message_type, :options)
      managed_child.update(payload: json_dump(stripped), bound_submission_key: nil)
      expect(runner.transform(**packet)).to include(status: 'task.blocked')
      expect(managed_child.status).to eq('transformer.queued')
      expect(Legion::Data::Model::Task.count).to eq(3)
      expect(received).to be_empty
    end

    it 'blocks connected deliveries before accessing unloaded Task or graph models' do
      packet = managed_packet
      original = managed_child.values
      bind_destination
      [[], %w[task function runner extension]].each do |loaded|
        allow(Legion::Data::Models).to receive(:loaded_models).and_return(loaded)
        expect(runner.transform(**packet)).to include(status: 'task.blocked', reason: :stage_storage_unavailable, durable: false)
      end
      expect(managed_child.values).to eq(original)
      expect(received).to be_empty
    end

    it 'checks the saved deadline before rendering' do
      packet = managed_packet(deadline: '2001-01-01T00:00:00Z')
      expect(runner.transform(**packet)).to include(success: false, status: 'task.blocked')
      expect(received).to be_empty
    end

    [{ mapping: {} }, { mapping: [{ value: 2 }] }, { engine: 'unavailable' }].each do |invalid|
      it "settles #{invalid.inspect} once without fanout or publication" do
        packet = managed_packet(**invalid)
        expect(Legion::Data::Model::Task).not_to receive(:update_bound)
        status = invalid.key?(:engine) ? 'transformer.failed' : 'transformer.validation_failed'
        expect(runner.transform(**packet)).to include(success: false, status: status)
        expect(json_load(managed_child.results)).to include(success: false, status: status)
        expect(runner.transform(**packet)).to include(duplicate: true, status: status)
        expect(Legion::Data::Model::Task.count).to eq(3)
        expect(received).to be_empty
      end
    end

    it 'restores exactly the original input after a definite unroutable result and allows native retry' do
      packet = managed_packet
      original = managed_child.values
      expect { runner.transform(**packet) }.to raise_error(Legion::Transport::PublishRejected) { |error| expect(error.result[:status]).to eq(:unroutable) }
      expect(managed_child.values).to eq(original)
      bind_destination
      expect(runner.transform(**packet, routing_key: 'task.transform')).to include(success: true)
      expect(received).to contain_exactly(include(task_id: 12, message_id: 12, args: { value: 2 }))
    end

    it 'allows retry after a native preparation error without adopting later parent changes' do
      packet = managed_packet
      original = managed_child.values
      bind_destination
      Legion::Settings.with_overlay(transport: { max_payload_bytes: 1 }) do
        expect { runner.transform(**packet) }.to raise_error(Legion::Transport::PayloadTooLarge)
      end
      expect(managed_child.values).to eq(original)
      Legion::Data::Model::Task[11].update(cancelled_at: Time.now)
      expect(runner.transform(**packet)).to include(status: 'task.blocked')
      expect(received).to be_empty
    end

    it 'does not confirm or retry based on another message’s receipt' do
      packet = managed_packet
      bind_destination
      allow(runner).to receive(:send_task).and_wrap_original do |publish, **options|
        publish.call(**options).merge(message_id: 99)
      end
      expect { runner.transform(**packet) }.to raise_error(Legion::Transport::PublishRejected)
      expect(json_load(managed_child.payload)[:transformer_publication]).to include(message_id: 12, status: 'identity_mismatch', accepted: nil)
      expect(runner.transform(**packet)).to include(status: 'task.unknown', duplicate: true)
      expect(received.size).to eq(1)
    end

    it 'retains unknown confirmation evidence for the original packet after local acceptance and never resends it' do
      packet = managed_packet
      bind_destination
      allow(Legion::Transport::Publisher).to receive(:publish).and_wrap_original do |publish, **options|
        expect(options).to include(publisher_confirm: true, mandatory: true)
        publish.call(**options).merge(accepted: false, status: :confirm_timeout)
      end
      expect { runner.transform(**packet) }.to raise_error(Legion::Transport::PublishRejected)
      expect(managed_child.status).to eq('task.unknown')
      saved = json_load(managed_child.payload)
      expect(saved[:transformer_publication]).to include(status: 'confirm_timeout', accepted: nil, message_id: 12, correlation_id: 'correlation-1',
                                                         routing_key: packet[:runner_routing_key], exchange: 'lex.example')
      expect(saved[:options][:args]).to eq(value: 2)
      expect(runner.transform(**packet)).to include(duplicate: true, status: 'task.unknown')
      expect(received).to contain_exactly(include(task_id: 12, message_id: 12))
    end

    it 'preserves a receiver claim if confirmation is lost after pickup' do
      packet = managed_packet
      bind_destination
      allow(runner).to receive(:send_task).and_wrap_original do |publish, **options|
        publish.call(**options)
        saved = json_load(managed_child.payload)
        managed_child.update(status: 'task.running', payload: json_dump(saved.merge(execution: { attempt_id: 'first' })))
        raise IOError, 'confirmation lost'
      end
      expect { runner.transform(**packet) }.to raise_error(IOError)
      expect(managed_child.status).to eq('task.running')
      expect(json_load(managed_child.payload)[:execution]).to eq(attempt_id: 'first')
      expect(runner.transform(**packet)).to include(duplicate: true)
      expect(received.size).to eq(1)
    end

    it 'holds an interrupted queued handoff without a receiver claim' do
      packet = managed_packet
      bind_destination
      allow(runner).to receive(:send_task).and_wrap_original do |publish, **options|
        publish.call(**options)
        raise IOError, 'confirmation lost'
      end
      expect { runner.transform(**packet) }.to raise_error(IOError)
      expect(json_load(managed_child.payload)[:transformer_publication]).to include(status: 'interrupted', message_id: 12)
      expect(runner.transform(**packet)).to include(status: 'task.unknown', duplicate: true)
      expect(received).to contain_exactly(include(task_id: 12, args: { value: 2 }))
    end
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

    expect(runner.transform(task_id: task[:id], **options, args: {})).to include(reason: :stage_identity_mismatch)
    expect(runner.transform(task_id: task[:id], **options, transformation: '{}')).to include(reason: :stage_identity_mismatch)
    expect(runner.transform(task_id: task[:id], **options, runner_routing_key: 'other')).to include(reason: :stage_identity_mismatch)
    expect(received).to be_empty
    expect(runner.transform(task_id: task[:id], **options)).to include(success: true, args: receipt)
    stored = Legion::Data::Model::Task[task[:id]]
    expect(json_load(stored.payload)).to eq(canonical.merge(options: options.merge(task_id: task[:id],
                                                                                   definition_version: received.first[:definition_version],
                                                                                   schema: nil, engine_options: {})))
    expect(json_load(stored.function_args)).to eq(json_load(Legion::Data::Model::Task[parent[:id]].results))
    expect(received).to contain_exactly(include(options.slice(:function_id, :function, :parent_id, :master_id, :chain_id, :relationship_id, :tenant_id)
                                                     .merge(task_id: task[:id], args: receipt)))
  end

  it 'accepts the retained flat schedule envelope and retries only a definite refusal' do
    extension = Legion::Data::Model::Extension.create(name: 'proof', namespace: 'Proof', exchange: 'lex.proof')
    worker = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'business', namespace: 'Proof::Business',
                                                queue: 'business', routing_key: 'lex.proof.runners.business')
    action = Legion::Data::Model::Function.create(runner_id: worker.id, name: 'deliver')
    options = { function_id: action.id, function: 'deliver', runner_class: worker.namespace, args: { batch: 1 },
                runner_routing_key: 'lex.proof.runners.business.deliver', routing_key: 'task.subtask.transform',
                transformation: '{"value":2}', schedule_id: 8, occurrence_id: 3, definition_version: 7 }
    task = task_create(function_id: action.id, payload: json_dump(options), function_args: json_dump(options[:args]))
    packet = decoded_transform(**options, task_id: task[:id])
    expect { runner.transform(**packet) }.to raise_error(Legion::Transport::PublishRejected)
    expect(Legion::Data::Model::Task[task[:id]].values).to eq(task)
    @queue.bind('lex.proof', routing_key: options[:runner_routing_key])
    expect(runner.transform(**packet, tenant_id: 'other')).to include(reason: :stage_identity_mismatch)
    worker.update(routing_key: 'lex.proof.changed')
    expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
    worker.update(routing_key: 'lex.proof.runners.business')
    expect(runner.transform(**packet)).to include(success: true, args: { value: 2 })
    expect(runner.transform(**packet)).to include(duplicate: true, status: 'task.queued')
    expect(received).to contain_exactly(include(task_id: task[:id], args: { value: 2 }, schedule_id: 8, occurrence_id: 3, definition_version: 7))
    expect(json_load(Legion::Data::Model::Task[task[:id]].payload)).to include(definition_version: 7)
  end

  it 'hands off a mapped canonical source once under its saved revision and registered route' do
    action = managed_graph(rules: {}, condition: nil, engine: 'jsonpath', delay: 0)[:functions].last
    identity = { schedule_id: 8, occurrence_id: 3, definition_version: 7, chain_id: 4, tenant_id: 'tenant-1',
                 function_id: action[:id], function: 'run', runner_class: 'Example::Worker' }
    options = identity.merge(source: 'scheduler', depth: 0, runner_routing_key: 'lex.example.runners.worker.run', routing_key: 'task.subtask.transform',
                             args: { batch: 1 }, transformation: '{"value":2,"definition_version":99}')
    saved = identity.merge(message_type: 'transform', options: options, graph_revision: 'a' * 64)
    task = task_create(function_id: action[:id], tenant_id: identity[:tenant_id], depth: 0, payload: json_dump(saved), function_args: json_dump(options[:args]))
    packet = decoded_transform(**options, task_id: task[:id])
    bind_destination
    expect(runner.transform(**packet, definition_version: 8)).to include(reason: :stage_identity_mismatch)
    expect(Legion::Data::Model::Task[task[:id]].values).to eq(task)
    row = Legion::Data::Model::Task[task[:id]]
    [saved.merge(definition_version: 8), saved.merge(options: options.merge(local_operation: true))].each do |changed|
      row.update(payload: json_dump(changed))
      expect(runner.transform(**packet)).to include(reason: :stage_identity_mismatch)
      expect(row.refresh.status).to eq('transformer.queued')
    end
    expect(received).to be_empty
    row.update(payload: json_dump(saved))
    args = { value: 2, definition_version: 99 }
    expect(runner.transform(**packet)).to include(success: true, definition_version: /\A[0-9a-f]{64}\z/, args: args)
    expect(runner.transform(**packet)).to include(duplicate: true, status: 'task.queued')
    expect(received).to contain_exactly(include(identity.merge(task_id: task[:id], args: args)))
    expect(published_headers.first).to include(identity)
    expect(json_load(row.refresh.function_args)).to eq(args)
    destination = options.merge(task_id: task[:id], args: args, routing_key: options[:runner_routing_key])
    expect(json_load(row.payload)).to match(saved.merge(message_type: 'dynamic', options: include(destination)))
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

  it 'does not reuse a previously loaded Task after connecting with model autoload disabled' do
    task = task_create
    Legion::Data.shutdown
    Legion::Settings.loader.settings[:data][:models][:autoload] = false
    Legion::Data.setup_global
    expect(Legion::Data.connected?).to be(true)
    expect(runner.transform(transformation: '{}', task_id: task[:id], **target))
      .to include(status: 'task.blocked', reason: :stage_storage_unavailable, durable: false)
    expect(received).to be_empty
  end

  it 'leaves tracked legacy mappings untouched on fallback storage' do
    task = task_create
    allow(Legion::Data::Connection).to receive(:fallback_active?).and_return(true)
    expect(runner.transform(transformation: '{}', task_id: task[:id], **target))
      .to include(success: false, task_id: task[:id], status: 'task.blocked', reason: :stage_storage_unavailable)
    expect(runner.transform(transformation: '[{}]', **target)).to include(success: false, reason: :stage_storage_unavailable)
    expect(Legion::Data::Model::Task.count).to eq(1)
    expect(Legion::Data::Model::Task[task[:id]].values).to eq(task)
    expect(received).to be_empty
  end

  it 'requires registration models only for a registered legacy destination' do
    task = task_create
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[task])
    expect(runner.transform(transformation: '{broken', task_id: task[:id], function_id: 1))
      .to include(status: 'task.blocked', reason: :stage_storage_unavailable)
    expect(runner.transform(transformation: '{}', task_id: task[:id], **target)).to include(success: true)
    expect(received).to contain_exactly(include(task_id: task[:id], args: {}))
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

  it 'exposes the partial replay limitation of an interrupted legacy Array' do
    parent = task_create
    input = target.merge(task_id: parent[:id], transformation: '[{"id":1},{"id":2}]')
    allow(runner).to receive(:send_task).and_wrap_original do |send_task, **options|
      send_task.call(**options)
      raise IOError, 'interrupted after first child'
    end
    expect { runner.transform(**input) }.to raise_error(IOError)
    children = Legion::Data::Model::Task.where(parent_id: parent[:id]).order(:id)
    expect(children.count).to eq(1)
    first = children.first.values
    expect(received).to contain_exactly(include(task_id: first[:id], args: { id: 1 }))
    expect(Legion::Data::Model::Task[parent[:id]].status).to eq('transformer.queued')

    allow(runner).to receive(:send_task).and_call_original
    expect(runner.transform(**input)).to include(success: true)
    expect(children.count).to eq(3)
    expect(children.first.values).to eq(first)
    expect(received.map { |message| message[:args] }).to eq([{ id: 1 }, { id: 1 }, { id: 2 }])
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
    expect { runner.transform(transformation: '{}', task_id: task[:id], **target) }.to raise_error(Legion::Transport::PublishRejected) do |error|
      expect(error.result[:status]).to eq(:unroutable)
    end
    expect(Legion::Data::Model::Task[task[:id]].values).to eq(task)
  end
end
