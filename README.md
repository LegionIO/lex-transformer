# lex-transformer

Payload transformation for [LegionIO](https://github.com/LegionIO/LegionIO). The standalone client renders and validates data. The subscription stage forwards only the final output. A Hash dispatches one task and an Array of Hashes fans out into child tasks. Invalid JSON, scalar output, failed conditions, and invalid schemas never dispatch.

## Installation

```ruby
gem 'lex-transformer', '~> 0.4'
```

Ruby 3.4+ is required. This release uses `legion-settings >= 1.4.5`, `legion-data >= 1.11.29` and `legion-transport >= 1.4.32`. Transformer installs independently of other extensions. Standalone rendering does not start or require a database, broker, or LegionIO runtime.

## Standalone client

```ruby
require 'legion/extensions/transformer/client'

client = Legion::Extensions::Transformer::Client.new
result = client.transform(
  transformation: '{"greeting":"hello"}',
  payload: { name: 'world' },
  schema: { required_keys: ['greeting'], types: { greeting: 'string' } }
)
result[:success]             # true
result[:result]              # { greeting: 'hello' }
result[:definition_version]  # SHA-256 revision of the executed transform
```

`transform(payload:, transformation: nil, engine: nil, schema: nil, engine_options: {}, name: nil, steps: nil)` returns a Hash. Standalone calls accept text input, plain text output and JSONPath scalars. Missing definitions return `error: 'definition_not_found'`. Schema failures include `errors`.

### Chains

```ruby
steps = [
  { transformation: '{"user":{"name":"Alice"}}' },
  { transformation: 'user', engine: :jsonpath }
]
result = client.transform_chain(payload: { id: 1 }, steps: steps)
result[:result] # { id: 1, user: { name: 'Alice' }, name: 'Alice', args: { name: 'Alice' } }

client.transform(payload: { id: 1 }, steps: steps)[:result] # { name: 'Alice' }
```

Each step receives the accumulated input, previous object fields and the immediate output in `args`. A failed step stops the chain. The runner's `transform_chain(steps:, **payload)` returns the accumulated fields at the top level without publishing. The actor uses `transform(steps:)` to dispatch only the final rendering. A final Array generates a single bounded fanout.

## Settings and named definitions

Configure `extensions.transformer` through Legion Settings. The extension registers its defaults at startup. The SDK and host read the same live settings and request overlays.

```json
{
  "extensions": {
    "transformer": {
      "allowed_engines": {"static": true, "liquid": true, "jsonpath": true, "erb": false, "llm": false},
      "default_engine": "static",
      "allow_trusted_engines": false,
      "definitions": {
        "notify": {
          "transformation": "{\"accepted\":true}",
          "engine": "static",
          "schema": {"required_keys": ["accepted"], "types": {"accepted": "boolean"}}
        }
      }
    }
  }
}
```

```ruby
client.transform(name: 'notify', payload: {}) # result includes { accepted: true }
```

Definitions may contain `transformation`, `engine`, `engine_options`, `schema`, or `steps`. Per-call engine options override definition options. An explicit transformation takes precedence over a name. String and symbol configuration keys are accepted at the schema and definition boundaries. Existing `lex-transformer.definitions` entries remain available. An entry in `extensions.transformer.definitions` wins when both define the same name.

### Upgrading conditional definitions

**Compatibility change in 0.4.6.** The released client could skip a condition when Conditioner was unavailable or evaluation failed. The client now treats only missing or null `conditions` as unconditional. Any other value, including `false` or an empty object, stops that step before rendering or sending and returns `{ success: false, status: 'transformer.failed', reason: :condition_requires_relationship }`. Loading Conditioner or supplying a pass flag cannot change this result. Duplicate string and symbol condition keys are invalid configuration.

Before upgrading, identify callers that expect a synchronous condition verdict. Move the predicate and the literal mapping onto a persisted Tasker relationship between registered functions. For example, test `results.outcome` for equality with `accepted` and map `$.results.dispatch` with `engine: 'jsonpath'` and `schema: { type: 'object', required: ['value'] }`. Tasker routes the predicate to Conditioner first. Only a passing stage forwards the original result to Transformer. The SDK never submits a job on the caller's behalf.

| Setting | Default | Purpose |
|---|---|---|
| `definitions` | `{}` | Named transformation configuration |
| `allowed_engines` | `{static: true, erb: true, liquid: true, jsonpath: true, llm: true}` | Boolean grants. Explicit `false` disables an inherited engine |
| `default_engine` | `static` | Non-template auto-detection |
| `template_engine` | `erb` | Auto-detection when a template marker appears |
| `template_markers` | `<%`, `%>` | Marker strings |
| `trusted_engines` | `erb` | Engines requiring explicit trusted-code opt-in |
| `allow_trusted_engines` | `false` | Administrator-controlled trusted-code opt-in |
| `llm.max_retries` | `1` | Retries after transient errors/invalid JSON |
| `llm.retry_delay_seconds` | `1` | Delay between LLM retries |
| `llm.caller` | `{extension: 'lex-transformer', mode: :transform}` | Default LLM attribution |
| `execution.max_fanout` | `1000` | Local admission limit on output and child count |
| `execution.max_depth` | `100` | Local admission limit on task/child depth |

Depth and fanout limits are local policy. The fixed `task.transform` queue on the `task` exchange receives `task.subtask.transform` and the original `task.conditioner.succeeded` route. Task statuses and metadata use `Legion::Transport::Task::Protocol`.

Use Boolean engine grants. An explicit `false` disables an inherited grant. Duplicate string and symbol spellings of a key are rejected.

## Engines and trust boundary

| Engine | Behavior |
|---|---|
| `static` | Plain text, JSON or a Ruby Hash/Array |
| `erb` | Tilt rendering for administrator-owned templates only |
| `liquid` | Liquid templates require the `liquid` gem |
| `jsonpath` | Dot-path extraction with numeric array indexes and standalone scalar results |
| `llm` | Chat or structured output through a running `legion-llm` |

Ruby callers can continue to use `Registry.register(CustomEngine)`, `Registry.fetch(:static)`, `Registry.detect(template)`, `Registry.reset!`, `Definitions.fetch(name)` and `Definitions.merge_options(definition, **overrides)`. The registry lives in `Legion::Extensions::Transformer::Engines` and definitions in `Legion::Extensions::Transformer`.

Register custom engines and enable their names in `allowed_engines`. The client supports `render(template, payload, **options)` and `render(template:, payload:, **options)`. Positional calls keep template first and payload second; supplied positional values take precedence over extra keywords of the same name. It determines the signature before making a single call. A Ruby engine can raise or return a failure Hash with `success: false`; an `error` field is optional. Rendered JSON containing `success: false` stays business data.

ERB executes arbitrary Ruby. It stays disabled by default in this PR, deliberately differing from 0.3.8. Enable `extensions.transformer.allow_trusted_engines: true` only for administrator-owned templates while retaining the existing `erb: true` engine grant and operation controls. Valid Ruby identifiers become locals. The reserved `payload` local exposes the complete original Hash, including entries such as `payload[:"x-legion-version"]`. Referenced `settings`, `crypt` and `cache` retain their native module bindings from the declared dependencies; loading them does not start their services. A referenced `task` is the original native Task model when the row exists. The root Settings binding and Task model are exposed only after the existing ERB operation opt-in passes.

Choose `engine: :llm` explicitly. The LLM engine accepts `model`, `provider`, `temperature`, `system_prompt`, `caller`, `structured`, `schema`, `max_retries` and `retry_delay_seconds`. Use `engine_options: { structured: true, schema: schema }` to request structured output. Only transient failures or invalid JSON trigger bounded retries. Original positional calls return the established `timeout` or `invalid_json` error. Direct keyword calls raise the underlying exception.

The host owns LLM startup. An absent, partially loaded or stopped runtime raises `RuntimeError` before the first provider call. Once the host starts it, the same client can use the engine. Other engines remain available throughout.

## Schema boundary

The validator checks required fields and types. Supported forms are `required_keys`/`types` and the equivalent JSON-style `required`/`properties.<field>.type`. A declared root `type` is checked first: `type: 'object'` rejects Arrays, including empty Arrays. Omitting the root type retains legacy per-object fanout validation. Every object in a fanout is checked. A missing required field or wrong type returns `transformer.validation_failed`.

Supported type names are `string`, `integer`, `number`, `float`, `boolean`, `object`/`hash`, `array`, and `null`/`nilclass`. Native Ruby Class/Module values such as `String`, `Integer`, `Hash`, `Numeric` and `Comparable` also work; string type names use only the supported table. An empty schema remains a no-op for standalone scalar or null results. Names are case-insensitive. Unsupported types fail clearly rather than silently disabling checks.

## Runtime handoff

The actor uses `transform` to publish a task for the target runner. Its success response contains both `args` and `result`. Transformed business fields remain in `args` and cannot overwrite routing, identity or lineage. Ruby callers can still invoke `render_transformation`, `dispatch_transformed`, `dispatch_multiplied` and `send_task` directly. The host exposes only the two transformation entry points.

The runner returns the mapping digest as `definition_version`. When the saved input already has a revision, the Task and destination message keep that value. For example, a schedule at revision 7 keeps `definition_version: 7` through mapping. A canonical source Task advances from `transform` to `dynamic` with its registered destination route and mapped arguments. Without a saved revision, the outgoing message carries the mapping digest.

Tracked Hash mappings require the Task model on the current shared Data connection. Registered targets also need Function, Runner and Extension. Managed relationships additionally need Chain and Relationship. Connected workers check storage before creating any fanout children, even without a parent Task. Fallback storage, missing models and stale model bindings return `task.blocked` with `reason: :stage_storage_unavailable` without sending.

### Managed relationships

The worker needs connected, shared Data storage supporting the bound Task operations (SQLite or PostgreSQL in Data 1.11.29). The decoded delivery must match the saved stage, input, tenant, lineage, parent result, literal mapping and destination. Transformer checks the complete graph revision and registered route, including the saved Conditioner handoff when applicable. Missing storage or a mismatched delivery returns `task.blocked` without publication.

A completed local source can trigger an immediate or delayed mapping without exposing the source remotely or assigning it a broker exchange. Its root Task may carry only the original `entry_binding` in its payload.

The saved relationship controls delivery. For a local action (`options.local_operation: true`), Tasker can use `Client#transform` to select a Hash such as `$.results.next` before creating the child. The client only maps and validates the input. The fleet stage refuses local relationships and non-Boolean values even when the action has a broker route. A caller flag cannot change that decision.

With `local_operation` omitted or set to `false`, the fleet destination must be registered, remotely invocable and reachable through its own exchange and route.

1. Transformer verifies the original input and renders one Hash before claiming publication. Validation and rendering failures settle against the unchanged input without sending. Concurrent deliveries may render more than once, so use pure mappings. Only the winner of the `Task.update_bound` comparison can advance `transformer.queued` to `task.dispatching` against the saved graph and completed parent.
2. `Task.update_matching` checks that exact claim and stores the mapped `function_args` and dynamic destination on the original Task. The original input, results, relationship, entry binding and graph revision remain in the payload.
3. `Task.update_bound` rechecks the graph, parent and prepared Task before changing the status to `task.queued`. The winner publishes a native dynamic message to the registered exchange and route with the same Task, message and correlation IDs. Only the destination can report completion.

Confirmed unroutable or negatively acknowledged sends and known pre-send refusals can restore the original stage for normal delivery retry. On uncertain confirmation the worker records `task.unknown` and `transformer_publication` evidence if it still owns the unchanged queued row. A late failure cannot overwrite an advanced receiver. Duplicates never take over a dispatching, queued or unknown Task. Task writes and publication are separate operations. [Issue #14](https://github.com/LegionIO/lex-transformer/issues/14) tracks restart and confirmation recovery. A successful handoff reports `durable: false`.

**Deployment gate.** Keep managed routes inactive until Tasker and Conditioner stage claims and the Host's pre-execution receiver claim are active and verified together. Exercise real RabbitMQ delivery, restart and duplicate pickup on the originating and remote workers. Do not mix unguarded consumers into those routes.

### Legacy and untracked delivery

- Unbound single-output tasks retain the existing flat or nested payload shape, including scheduled mappings. Transformer checks saved inputs and routing before handoff. A tracked Hash requires its Task and uses conditional writes, mandatory routing and publisher confirmation. Definite rejection can restore the original stage. Uncertain publication holds the prepared Task as `task.unknown` unless a receiver already advanced it. A call without a Task ID may publish directly.
- With connected Data, fanout creates one ordinary Task model per child, including for legacy requests without a parent task ID, with distinct task and message identities, serialized child arguments, `parent_id` pointing to the transform task when present, and preserved master lineage. Each child is published directly. After all publications succeed, an existing parent becomes `task.multiplied`, denoting handoff rather than completion of child effects. Child IDs are created here because downstream actors default to `generate_task? false`.
- Cancelled, terminal, or already-running tasks are not dispatched again, including legacy `running` and completed status names. Previously completed deliveries return successful duplicate outcomes without rewriting the task. Child depth and fanout limits are checked before creation.
- Publication rejection raises. If a two-item fanout stops after publishing the first item, retrying the unfinished parent can publish the first item again, followed by the second. There is no exactly-once guarantee.
- Without connected Data/task storage, publication still uses `publish!`. An explicit `function` and full `runner_routing_key` are required when no database-backed `function_id` can be resolved. Use the full registered route, for example `lex.proof.runners.business.deliver` on exchange `lex.proof`. The original `<exchange>.<queue>.<function>` form also works.

The subscription inherits the framework's prefetch default of two deliveries. It handles the handoff directly so the host does not create or complete another Task.

## Development

Guarded companion Gemfile paths prefer `.ci-dependencies/<repo>`, then existing sibling extension or workspace gem checkouts. Run the complete checks from the repository root.

```bash
bundle exec rubocop -A
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
```

The regression suite uses real Legion JSON, Settings, Logging, disposable SQLite task persistence and local Transport. No broker or LLM credentials are required.

## License

MIT
