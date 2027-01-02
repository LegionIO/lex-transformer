# Changelog

## [0.4.11] - 2027-01-02

### Fixed
- Preserve the saved source revision in the Task and destination message during mapping. The runner still returns the mapping digest. Canonical roots advance to the registered dynamic route with their original occurrence metadata.

## [0.4.10] - 2027-01-01

### Fixed
- Block fleet mapping when the saved relationship specifies `local_operation: true` or a non-Boolean value, even if the action accepts remote delivery. Omitted and explicit `false` values keep existing fleet behavior.

## [0.4.9] - 2027-01-01

### Fixed
- Allow a completed local source to trigger a mapped fleet child, including after a relationship delay. Recognize a local root stored with only its original entry binding. Keep active registration, tenant, graph, input and deadline checks, and require a remotely invocable destination with an exchange.

## [0.4.8] - 2027-01-01

### Fixed
- Block tracked mappings when Data is using fallback storage or the required models are missing or bound to a previous connection. Return `task.blocked` with `reason: :stage_storage_unavailable` before publishing or changing the Task.
- Check storage before creating legacy fanout children on connected workers and stop if a child handoff is refused.

## [0.4.7] - 2027-01-01

### Fixed
- Validate mapped output before claiming a tracked Hash handoff. Persist rendering and schema failures against the original Task without entering dispatch.
- Recognize retained flat scheduled mappings and verify saved inputs, mapping options and destination on unbound deliveries. Use the original Task for the dispatch claim, confirmed send, conditional retry after definite rejection and hold after uncertain publication.

## [0.4.6] - 2026-12-31

### Fixed
- Claim a managed mapping on the original Task before rendering. Verify the saved graph, relationship, parent input, tenant, lineage and registered route. Store the mapped arguments and dynamic destination under the winning snapshot and recheck the graph before publication.
- Preserve Task and message identity on handoff. A definite rejection allows retry. An uncertain send retains evidence on the original Task without replaying or overwriting a receiver claim. [Issue #14](https://github.com/LegionIO/lex-transformer/issues/14) tracks recovery after interruption and lost confirmation.

### Upgrade notes
- Require `legion-data >= 1.11.29`. Remove the Conditioner dependency and inline evaluation. `Client#transform(name:, payload:)` still supports unconditional definitions. Any non-null `conditions` value now fails with `reason: :condition_requires_relationship` before rendering. Move the predicate and literal mapping to a Tasker relationship.
- Managed mappings require one Hash. Legacy Array fanout can repeat items after interruption. Activate managed routes only after Tasker, Conditioner and Host receiver claims have been deployed and verified together.

## [0.4.5] - 2026-12-31

### Fixed
- Log ordinary negative-condition skips at info while retaining warning/error visibility for invalid or failed stages.
- Preserve the original template-first/payload-second positional engine calls, including positional precedence over extra keyword options, alongside keyword-only calls and required-pair argument validation.
- Use native Settings helpers with the Transformer owner segments for SDK, registry and engine settings; preserve live overlays and published template settings/Task bindings.
- Preserve the existing canonical Task payload container, mapping rule, original result/input and lineage during Hash handoff; retain flat legacy snapshot shape without adding a second envelope.
- Restore the released Cache/Crypt package dependencies used by established template integrations without requiring their services or adding sibling selectors.
- Retain custom-engine failure Hashes without an error field, empty-schema no-op behavior and native Ruby Class/Module schema types. Arbitrary string type names still fail clearly.
- Cover the real Conditioner consumer verdict/raw-diagnostic distinction, absent/null conditions, original failure controls and native diagnostic exceptions without retries or extra task publication.

### Upgrade notes
- ERB remains disabled by default in this PR, a deliberate difference from released 0.3.8. Enable only administrator-owned templates with `extensions.transformer.allow_trusted_engines: true`, retain an `erb: true` engine grant and the existing operation controls. No new role, capability or trust switch is introduced.
- An enabled ERB template receives the original native Task model and root Settings binding. Denied ERB calls do not render or look up the Task binding. This release does not claim complete behavioral compatibility with 0.3.8 or durable exactly-once handoff.

## [0.4.4] - 2026-12-31

### Fixed
- Restore distinct persisted fanout child tasks for connected legacy callers without an incoming parent task ID.
- Treat a named definition's null condition as absent while retaining validation of non-null conditions.
- Enforce a declared schema root type before per-object validation; an object schema cannot admit Array fanout, including an empty Array. Untyped legacy fanout remains supported.
- Align CI and security with the vetted Conditioner 0.4.4 development candidate; compatible registry publication remains a release prerequisite.

## [0.4.3] - 2026-12-31

### Fixed
- Match the task exchange filename to its `Task` constant so native transport discovery uses the shared `task` exchange. Retain the original `Transformer` constant for Ruby callers.
- Declare the transform subscription's existing manual handoff policy through the native actor DSL.
- Correct the documented subscription prefetch to the framework default of two deliveries.
- Qualify CI and security against the same current Conditioner 0.4.1 source; publication remains a release prerequisite.

## [0.4.2] - 2026-12-26

### Fixed
- Prefer the registered destination route when dispatch metadata also carries Tasker's legacy runner routing key, avoiding unroutable task handoffs.
- Reject non-Array `trusted_engines` and `template_markers` settings with `InvalidTransformation` instead of deferring configuration errors to task retry handling.

## [0.4.1] - 2026-12-24

### Fixed
- Report the optional LLM as unavailable when only its namespace has loaded. The same client can transform after startup. Errors raised inside the runtime still propagate.

## [0.4.0] - 2026-12-23

### Added
- Accept keyword engine and registry calls alongside the 0.3.8 positional forms. Keep positional custom engines, `Registry.reset!`, `Definitions.merge_options` and all public runner methods.
- Add `transform(steps:)` to execute a chain and return the final rendering. The existing `transform_chain` keeps the accumulated context and last `args` without dispatching a task.
- Add live settings for engine permissions, retry limits, maximum task depth and maximum fanout. Read named definitions from `extensions.transformer.definitions` and retain `lex-transformer.definitions`.

### Fixed
- Load the transform subscription through the normal LegionIO actor API. Let the host build the transport once and bind `task.transform` to both `task.subtask.transform` and `task.conditioner.succeeded`.
- Publish each task on its destination exchange using its registered runner route. Preserve correlation, identity, lineage, schedule and definition metadata.
- Encode Ruby schema classes as their type names in AMQP headers. Let missing methods and provider call signature errors propagate through the engine and client.
- Retain `Transport::Messages::Message`, runner `args` and standalone text and JSONPath scalar results. Check dispatchable shape at the task boundary.
- Read Legion LLM chat messages and structured output using the current request and response formats. Preserve positional engine failure results and distinguish engine failures from JSON business data.
- Evaluate named conditions through Conditioner's `valid` result. Validate every fanout item against the schema before creating children.
- Give each fanout child distinct task and message identifiers. Leave running, cancelled and terminal rows untouched on redelivery.

### Upgrade notes
- Register custom engines and explicitly grant them in `extensions.transformer.allowed_engines`. ERB requires a Boolean `allow_trusted_engines: true` for administrator-owned templates.
- Malformed JSON objects and arrays, invalid schemas, failed conditions and scalar task arguments stop dispatch. Unavailable or malformed conditions fail closed.
- Confirmed publication failures propagate. Task writes and publication are separate operations. A successful handoff reports `durable: false` and does not guarantee downstream completion.
- Require Settings 1.4.5, Data 1.11.0, Transport 1.4.32 and Conditioner 0.4.0. PR checks use released foundation gems and pin the companion Conditioner revision.

## [0.3.8] - 2026-04-23

### Fixed
- Transport module: replace lazy `extend` pattern with standard eager `require` + `extend`, fixing `NameError: uninitialized constant Transport::Queues` when lex-transformer boots before `Legion::Extensions::Transport` is loaded (fixes #8)

## [0.3.7] - 2026-04-13

### Added
- `:engine` to `send_task` whitelist — transformer now forwards the explicit engine parameter from the relationship row to the downstream dispatch message

## [0.3.6] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.3.5] - 2026-03-28

### Fixed
- Transport module: replace invalid `super` call in `self.build` with explicit `Legion::Extensions::Transport.instance_method(:build).bind(self).call`, fixing `NoMethodError: super: no superclass method 'build'` boot crash

## [0.3.4] - 2026-03-27

### Fixed
- Transport module: added `defined?` guard on `::Legion::Extensions::Transport` to prevent `uninitialized constant` errors during parallel extension boot

## [0.3.2] - 2026-03-23

### Changed
- LLM engine passes `caller:` identity to `Legion::LLM.chat` and `Legion::LLM.structured`; defaults to `{ extension: 'lex-transformer', mode: :transform }` when not provided by upstream caller (e.g. lex-synapse)

## [0.3.1] - 2026-03-22

### Changed
- Add sub-gem runtime dependencies: legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport
- Replace inline Legion::Logging and Legion::JSON stubs in spec_helper with real sub-gem helpers
- Build Helpers::Lex stub from real sub-gem helper modules in spec_helper
- Add Actors::Subscription and Helpers::Task stubs to spec_helper for actor load-time resolution
- Remove redundant inline Helpers::Lex/Task stubs from runner spec files

## [0.3.0] - 2026-03-19

### Added
- LLM engine error handling with categorized retry (timeout/network retry, auth errors raise, provider errors return failure)
- LLM engine model/provider/temperature/system_prompt kwargs via `engine_options`
- LLM engine structured output support (`structured: true` + `schema:`)
- LLM engine JSON response validation with correction prompt on retry
- Settings-based LLM defaults (`lex-transformer.llm.*`)
- Named transform definitions via Settings (`lex-transformer.definitions.*`)
- `Definitions` class for Settings-based definition lookup
- `name:` parameter on `Client#transform` for named definition execution
- `engine_options:` parameter on `Client#transform` and `Client#transform_chain`
- Conditioner integration for named definitions with conditions
- LLM failure hash passthrough (no dispatch on engine failure)
- Integration specs for LLM engine with client, chain, and named definitions

### Changed
- All engine `render` signatures accept `**opts` (backward-compatible, non-LLM engines ignore)

## [0.2.1] - 2026-03-17

### Added
- LLM transform engine (`engines/llm.rb`) — provider-agnostic natural language transformation via `Legion::LLM.chat`
- Registered as `:llm` in engine registry (explicit only, no auto-detection)

## [0.2.0] - 2026-03-17

### Added
- Pluggable engine system with abstract `Engines::Base` and `Engines::Registry`
- 4 template engines: ERB (extracted from runner), Static (JSON passthrough), Liquid, JSONPath (dot-notation extraction)
- `Engines::Registry.detect` auto-selects ERB or static engine based on template content
- `render_transformation` accepts optional `engine:` keyword to force a specific engine
- `Helpers::SchemaValidator` validates transformed output against declared schemas (required keys, type checks)
- `transform` accepts optional `schema:` parameter for post-render validation
- `transform_chain` method for sequential multi-step pipelines with per-step engine selection and schema validation
- Standalone `Client` class for framework-independent usage with `transform` and `transform_chain` methods
- SimpleCov coverage reporting
- Modern packaging: grouped test dependencies, `require_relative` in gemspec, `rubocop-rspec`

### Fixed
- `dispatch_multiplied` payload mutation bug: `new_payload = payload` replaced with `new_payload = payload.dup`
- Spec filename typo: `tranformer_spec.rb` renamed to `transformer_spec.rb`

### Changed
- ERB rendering logic extracted from runner into `Engines::Erb` class
- `build_template_variables` moved to `Engines::Erb` as private `build_variables`
- Runner no longer directly requires `tilt` (delegated to `Engines::Erb`)

## [0.1.4] - 2026-03-13

### Added
- Initial release
