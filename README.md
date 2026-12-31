# lex-transformer

Payload transformation for [LegionIO](https://github.com/LegionIO/LegionIO). The standalone client renders and validates data. The subscription stage forwards only the final output. A Hash dispatches one task and an Array of Hashes fans out into child tasks. Invalid JSON, scalar output, failed conditions, and invalid schemas never dispatch.

## Installation

```ruby
gem 'lex-transformer', '~> 0.4'
```

Ruby 3.4+ is required. This release uses `legion-settings >= 1.4.5`, `legion-data >= 1.11.0`, `legion-transport >= 1.4.32`, and `lex-conditioner >= 0.4.0`. Install Conditioner 0.4.0 before upgrading Transformer. PR checks pin Conditioner and resolve the foundation gems from RubyGems. Standalone rendering does not start or require a database, broker, or LegionIO runtime.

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

`transform(payload:, transformation: nil, engine: nil, schema: nil, engine_options: {}, name: nil, steps: nil)` returns a Hash. Standalone calls accept text input, plain text output and JSONPath scalars. Missing definitions return `error: 'definition_not_found'`. A failed condition returns `success: false`, `status: 'task.skipped'` and the Conditioner explanation. Malformed conditions and engine errors fail the call. Schema failures include `errors`.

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

Configure `extensions.transformer` through Legion Settings. The extension registers its defaults at startup. The SDK and host read the same live settings and request overlays. The following example defines a conditional notification.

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
          "conditions": {"all": [{"fact": "allowed", "operator": "equal", "value": true}]},
          "schema": {"required_keys": ["accepted"], "types": {"accepted": "boolean"}}
        }
      }
    }
  }
}
```

```ruby
client.transform(name: 'notify', payload: { allowed: true })
```

Definitions may contain `transformation`, `engine`, `engine_options`, `schema`, `conditions`, or `steps`. An omitted or null condition leaves the definition unconditional; a malformed non-null condition fails closed. Per-call engine options override definition options. An explicit transformation takes precedence over a name. String and symbol configuration keys are accepted at the schema and definition boundaries. Existing `lex-transformer.definitions` entries remain available. An entry in `extensions.transformer.definitions` wins when both define the same name.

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

- A persisted single-output task retains its original `task_id`, parent/master lineage, policy context, schema, engine options, schedule/occurrence, correlation and definition revision.
- The stage updates the ordinary Task model with `task.queued`, JSON-serialized `function_args` and the outgoing `payload`, then publishes directly with `publish!`. Rendering and validation failures update the task status and JSON-serialized `results` without publishing.
- With connected Data, fanout creates one ordinary Task model per child, including for legacy requests without a parent task ID, with distinct task and message identities, serialized child arguments, `parent_id` pointing to the transform task when present, and preserved master lineage. Each child is published directly. After all publications succeed, an existing parent becomes `task.multiplied`, denoting handoff rather than completion of child effects. Child IDs are created here because downstream actors default to `generate_task? false`.
- Cancelled, terminal, or already-running tasks are not dispatched again, including legacy `running` and completed status names. Previously completed deliveries return successful duplicate outcomes without rewriting the task. Child depth and fanout limits are checked before creation.
- Publication rejection raises. Task rows and broker publication are not an atomic operation: interrupted fanout may leave some children published, and redelivery may repeat work. There is no transactional outbox, execution lease, recorded-transformation replay, or exactly-once guarantee. Responses report `durable: false` even when Task rows are stored.
- Without connected Data/task storage, publication still uses `publish!`. An explicit `function` and full `runner_routing_key` are required when no database-backed `function_id` can be resolved. Use the full registered route, for example `lex.proof.runners.business.deliver` on exchange `lex.proof`. The original `<exchange>.<queue>.<function>` form also works.

The subscription inherits the framework's prefetch default of two deliveries. Persistence uses the Task model's `create` and `update` methods.

## Development

Guarded companion Gemfile paths prefer `.ci-dependencies/<repo>`, then existing sibling extension or workspace gem checkouts. Run the complete checks from the repository root.

```bash
bundle exec rubocop -A
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
```

The regression suite uses real Legion JSON, Settings, Logging, Conditioner, SQLite task persistence, and local transport. No broker or LLM credentials are required.

## License

MIT
