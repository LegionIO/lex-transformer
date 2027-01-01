# frozen_string_literal: true

require 'legion/transport/messages/subtask'

module TransformerStage
  def managed_graph(rules:, condition:, engine:, **)
    extension = Legion::Data::Model::Extension.create(name: 'example', namespace: 'Example', exchange: 'lex.example')
    worker = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'worker', namespace: 'Example::Worker',
                                                queue: 'worker', routing_key: 'lex.example.runners.worker')
    trigger = Legion::Data::Model::Function.create(runner_id: worker.id, name: 'produce')
    action = Legion::Data::Model::Function.create(runner_id: worker.id, name: 'run')
    Legion::Data::Model::Chain.insert(id: 4, name: 'example.workflow')
    Legion::Data::Model::Relationship.insert(id: 5, trigger_id: trigger.id, action_id: action.id, chain_id: 4, conditions: condition,
                                             transformation: '$.results.dispatch', engine: engine, options: json_dump(rules))
    Legion::Data::Model::Relationship.insert(id: 6, trigger_id: action.id, action_id: trigger.id, chain_id: 4, active: false)

    # Produce the operational commitment independently from the receiver.
    edges = Legion::Data::Model::Relationship.where(chain_id: 4).order(:id).all.map { |row| row.values.except(:created, :updated) }
    functions = [trigger, action].map { |row| row.values.except(:created, :updated, :embedding, :embedding_vector) }
    { chain: Legion::Data::Model::Chain[4].values.except(:created, :updated), relationships: edges, functions: functions,
      runners: [worker.values.except(:created, :updated)], extensions: [extension.values.except(:created, :updated)] }
  end

  def managed_packet(mapping: { value: 2 }, condition: nil, engine: 'jsonpath', deadline: nil, **)
    rules = { schema: { type: 'object', required: ['value'] }, engine_options: { strict: true } }
    graph = managed_graph(rules: rules, condition: condition, engine: engine)
    trigger, action = graph[:functions]
    worker = graph[:runners].first
    tenant = 'tenant-1'
    binding = { chain_id: 4, chain_name: 'example.workflow', root_function_id: trigger[:id], tenant_id: tenant, scope_kind: 'workflow',
                scope_ref: 'example', request_revision: 2, request_digest: 'a' * 64, extra: { revision: 7 },
                graph_revision: Legion::Data::Model::Task.idempotency_key_for({ tenant_id: tenant, graph: graph }) }
    args = { batch: 1 }
    results = { outcome: 'accepted', dispatch: mapping }
    parent = { function_id: trigger[:id], status: 'task.completed', tenant_id: tenant, function_args: json_dump(args), results: json_dump(results),
               payload: json_dump({ entry_binding: binding, message_type: 'dynamic', options: { args: args } }) }
    Legion::Data::Model::Task.insert(**parent, id: 10, depth: 0)
    Legion::Data::Model::Task.insert(**parent, id: 11, parent_id: 10, master_id: 10, depth: 1)

    input = {
      task_id: 12, message_id: 12, correlation_id: 'correlation-1', parent_id: 11, master_id: 10, depth: 2, chain_id: 4, relationship_id: 5,
      function_id: action[:id], runner_id: worker[:id], function: 'run', runner_class: worker[:namespace], runner_routing_key: 'lex.example.runners.worker.run',
      trigger_function_id: trigger[:id], trigger_runner_id: worker[:id], tenant_id: tenant, principal_id: 'alice', principal_type: 'user',
      source: 'scheduler', schedule_id: 8, occurrence_id: 'occurrence-1', deadline_at: deadline, debug: false,
      transformation: '$.results.dispatch', engine: engine, **rules, function_args: args, args: results, results: results
    }.compact
    options = input.merge(type: 'transform', exchange: 'task', routing_key: 'task.subtask.transform')
    target = { function: action, runner: worker, extension: graph[:extensions].first }
    dispatch = { message_type: 'transform', options: options, entry_binding: binding, relationship_type: 'chain', child_index: 0,
                 relationship_snapshot: graph[:relationships].first, target_revision: Legion::Data::Model::Task.idempotency_key_for(target) }
    if condition
      digest = Legion::Data::Model::Task.idempotency_key_for(input.merge(conditions: condition))
      dispatch[:conditioner_publication] = options.slice(:message_id, :correlation_id, :exchange, :routing_key)
                                                  .merge(input_digest: digest, status: 'prepared', accepted: nil)
    end
    key = Legion::Data::Model::Task.idempotency_key_for('task:11:relationship:5:child:0')
    Legion::Data::Model::Task.insert(id: 12, status: 'transformer.queued', payload: json_dump(dispatch), function_args: json_dump(results),
                                     tenant_id: tenant, parent_id: 11, master_id: 10, relationship_id: 5, depth: 2, task_delay: 0,
                                     function_id: action[:id], idempotency_key: key, bound_submission_key: key)
    decoded_transform(**options.except(:exchange))
  end

  def decoded_transform(**)
    message = Legion::Transport::Messages::SubTask.new(**)
    headers = AMQ::Protocol::Table.decode(AMQ::Protocol::Table.encode(message.headers))
    json_load(message.encode_message).merge(headers.transform_keys(&:to_sym), routing_key: message.routing_key)
  end

  def managed_child
    Legion::Data::Model::Task[12]
  end

  def bind_destination
    @queue.bind('lex.example', routing_key: 'lex.example.runners.worker.run')
  end
end
