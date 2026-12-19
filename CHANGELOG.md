# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.0.0-rc.0] - 2026-02-22

### Added

- `Jido.AI.Plugins.Chat` as the conversational anchor plugin with built-in tool-calling paths.
- New strategy capability plugins:
  - `Jido.AI.Plugins.Reasoning.ChainOfThought`
  - `Jido.AI.Plugins.Reasoning.TreeOfThoughts`
  - `Jido.AI.Plugins.Reasoning.GraphOfThoughts`
  - `Jido.AI.Plugins.Reasoning.TRM`
  - `Jido.AI.Plugins.Reasoning.Adaptive`
- `Jido.AI.Actions.Reasoning.RunStrategy` for isolated strategy execution (`:cot | :tot | :got | :trm | :adaptive`).
- Internal dedicated strategy runner agents for plugin-driven strategy execution.
- Shared strategy module-action fallback execution in `Jido.AI.Reasoning.Helpers`.
- Migration guide for plugin/signal changes: `guides/user/migration_plugins_and_signals_v3.md`.

### Changed

- Published the first 2.0.0 release-candidate line for Hex (`2.0.0-rc.0`)
- Aligned ecosystem dependency ranges to stable releases: `jido ~> 2.0`, `jido_action ~> 2.0`
- Updated dev/test smoke dependency to `jido_browser ~> 1.0`
- Strategy runtimes now execute plugin-routed `Jido.Action` module instructions instead of no-oping unknown module actions.
- Plugin-routed action context is standardized to include `state`, `agent`, and `plugin_state`.
- LLM/tool-calling actions now consistently read mounted defaults from context/plugin state.
- `Jido.AI.Actions.ToolCalling.CallWithTools` and `ListTools` now resolve tools from broader fallback context sources.
- Public docs updated to the new plugin taxonomy and strategy-run capability model.

### Removed

- Public plugin modules:
  - `Jido.AI.Plugins.LLM`
  - `Jido.AI.Plugins.ToolCalling`
  - `Jido.AI.Plugins.Reasoning`
- Legacy public plugin signal contracts tied to those modules (`llm.*`, `tool.*`, and `reasoning.analyze|infer|explain` plugin routes).

### Migration Notes

- This is a hard-replace breaking release for the plugin surface (no compatibility adapters).
- Replace removed plugins/signals using:
  - `guides/user/migration_plugins_and_signals_v3.md`

## [2.0.0] - Previous

### Added

- Complete rewrite with clean architecture
- Splode-based error handling via `Jido.AI.Error`
- Zoi schema validation support
- Integration with ReqLLM for LLM provider abstraction
- Integration with jido_action for composable AI actions

### Changed

- **Breaking**: Complete API redesign for v2
- Module namespace changed from `JidoAi` to `Jido.AI`

<!-- changelog -->

## [v2.5.0](https://github.com/agentjido/jido_ai/compare/v2.4.0...v2.5.0) (2026-12-19)




### Features:

* interceptors: support recoverable rejection of individual tool calls (#407) by mikehostetler

* react: add a System One request transformer for per-turn tool and model routing (#378) by David Schainker

### Bug Fixes:

* deps: allow Zoi 0.20 with newer ReqLLM releases on V2 (#409) by mikehostetler

* react: handle tool task timeouts (#403) by mikehostetler

* deps: resolve idna security advisory (#400) by mikehostetler

* react: handle mixed final tool calls (#393) by mikehostetler

* context: preserve participant names (#392) by mikehostetler

* expose native tool invocation IDs in action context (#389) by Julien

* deps: update jsv to patched release (#391) by mikehostetler

* react: scope response continuation to supported models (#386) by mikehostetler

* deps: update decimal to patched 3.1.2 (#383) by mikehostetler

* react: terminate parent requests on stream timeout (#382) by mikehostetler

* agent: raise a clear CompileError for a non-literal tools option (#379) by David Schainker

## [v2.4.0](https://github.com/agentjido/jido_ai/compare/v2.3.0...v2.4.0) (2026-10-09)




### Features:

* output: support native schema mode in ReAct by mikehostetler

* react: transform final tool definitions before generation (#366) by Manuel Zubieta

* skills: support binary resource attachments by mikehostetler

* skills: add runtime resource providers by Julien

* skills: add bounded resource loading by mikehostetler

* callbacks: add agent tool call callbacks by Julien

### Bug Fixes:

* zoi: restore tool defaults and AI request state (#376) by mikehostetler

* ci: isolate request telemetry and stabilize stream checks by mikehostetler

* preserve ReAct request stream event order (#370) by mikehostetler

* deps: update mint for security advisory by mikehostetler

* react: route tool started signals to noop (#364) by mikehostetler

* skills: harden SKILL.md conformance by mikehostetler

### Refactoring:

* skills: add trusted lazy catalog by mikehostetler

## [v2.3.0](https://github.com/agentjido/jido_ai/compare/v2.2.0...v2.3.0) (2026-08-05)




### Features:

* test: add deterministic ReAct helpers by mikehostetler

* skill: add lazy skill loading by mikehostetler

* react: emit keepalive events during tool execution by Dohan Kim

### Bug Fixes:

* reasoning/react: run structured-output repair through request_transformer (#343) by Eduardo

* tools: preserve non-strict open schemas (#341) by Evadne Wu

* streaming: retain generated image content (#340) by mikehostetler

* output: wire configured repair callbacks (#339) by mikehostetler

* reasoning: honor action observability options (#338) by mikehostetler

* output: normalize Zoi array items (#337) by mikehostetler

* request: keep stream sink pids out of durable checkpoints (#332) by mikehostetler

* tool-exec: thread the directive timeout_ms through to Turn execution (#331) by Lanny Bose

* context: preserve string-keyed assistant content (#329) by mikehostetler

* deps: update Mint for CVE-2026-59249 by mikehostetler

* align Agent Skills lifecycle with specification (#325) by mikehostetler

* output: accept string-keyed JSON Schema in imported_schema?/1 (#319) by Eduardo

* deps: update mint and hpax by mikehostetler

* report llm token usage in telemetry by mikehostetler

* react: emit canonical runtime events by Danila Poyarkov

* telemetry: restore full token usage and tool result payloads in AI telemetry events (#309) by dl-alexandre

* context: preserve file reference media types (#306) by mikehostetler

* react: start worker for multimodal queries by mikehostetler

* observe: bound telemetry and transport payloads by mikehostetler

## [v2.2.0](https://github.com/agentjido/jido_ai/compare/v2.1.0...v2.2.0) (2026-05-22)




### Features:

* agent: support uploaded file references (#298) by mikehostetler

* skill: add discovery, activation, diagnostics, and resources (#286) by dl-alexandre

* support multimodal ReAct queries (#278) by Danila Poyarkov

* reuse OpenAI Responses WebSocket sessions by Danila Poyarkov

* add request event streaming (#262) by mikehostetler

* react: emit tool_call streaming deltas from ReAct runner (#247) by ryan-mckeeman-cfgi

* Support rich model specs in aliases (maps, tuples, structs) (#248) by c22

### Bug Fixes:

* reasoning: merge nested usage metadata safely (#297) by mikehostetler

* react: expose completed tool results (#296) by mikehostetler

* react: honor runtime model overrides in turn handling by mikehostetler

* validation: anchor `<...system...>` and `{...role:system...}` to single lines (#290) by Adrian Rangel

* ignore ReAct stream cancel exits by mikehostetler

* forward agent signal routes by mikehostetler

* tool_call_id is missing from certain tool call events in telemtery (#276) by Julien

* preserve LLM delta ordering metadata by Danila Poyarkov

* sanitize unsafe tool response details by mikehostetler

* lazy-load plugin-routed action modules (#268) by pcharbon70

* add direct tool registration API (#267) by mikehostetler

* forward default plugin overrides from AI agents (#263) by mikehostetler

* add preflight callback for ReAct tool rounds by mikehostetler

* exclude binary content parts from JSON-encoded tool result payload (#250) by ryan-mckeeman-cfgi

* incomplete response handling (#239) by Pradeep Kumar

### Refactoring:

* error: centralize runtime error contract by mikehostetler

* fix ex_slop findings and remove DualKeyAccess (#279) by Danila Poyarkov

## [v2.1.0](https://github.com/agentjido/jido_ai/compare/v2.0.0...v2.1.0) (2026-03-29)




### Features:

* request: enrich completed request metadata (#233) by mikehostetler

* request: enrich completed request metadata by mikehostetler

* react: add queued mid-run steering controls (#225) by mikehostetler

* react: add mid-run steering controls by mikehostetler

* split out reasoning lifecycle parity (#231) by mikehostetler

* split out reasoning lifecycle parity by mikehostetler

* split out AI tool error contract (#230) by mikehostetler

* split out AI observability core (#229) by mikehostetler

* split out AI observability core by mikehostetler

* context: carry refs through context entries and projection (#213) by Julian Scheid

* context: carry refs through context entries and projection by Julian Scheid

* react: allow callers to attach extra refs to thread entries by mikehostetler

* react: allow callers to attach extra refs to thread entries (#211) by Julian Scheid

* react: allow callers to attach extra refs to thread entries by Julian Scheid

### Bug Fixes:

* preserve formatter imports during jido_ai.install (#237) by mikehostetler

* stop importing jido_ai formatter config by mikehostetler

* avoid dialyzer warnings in model input by mikehostetler

* adaptive: preserve compatibility strings for failures (#234) by mikehostetler

* request: normalize compatibility last_answer by mikehostetler

* strategy: preserve raw error terms in snapshot result (#223) by Julian Scheid

* strategy: preserve raw error terms in snapshot result by Julian Scheid

* cli: preserve compatibility strings for raw failures by Julian Scheid

* react: harden steering queue lifecycle by mikehostetler

* react: align queue error types by mikehostetler

* react: preserve input injected compatibility events by mikehostetler

* remove dead lifecycle telemetry fallback by mikehostetler

* unblock split PR CI by mikehostetler

* tool_adapter: ensure modules are loaded before validating (#226) by Philip Munksgaard

* pass details as keyword to `execution_error` (#214) by Julian Scheid

* pass details as keyword to execution_error by Julian Scheid

* examples: preserve action error details maps by Julian Scheid

* context: preserve refs during replay and restore by Julian Scheid

* preserve multimodal tool result content parts (#209) by mikehostetler

* agent: accept full ReqLLM model inputs by mikehostetler

* preserve multimodal tool result content parts by mikehostetler

* react: preserve extra thread refs by mikehostetler

* context: normalize restored multimodal tool content by mikehostetler

* react: preserve extra thread refs by Julian Scheid

* agent: accept full ReqLLM model inputs (#206) by mikehostetler

* format mix.exs for CI by mikehostetler

### Refactoring:

* react: tighten queued control boundaries (#235) by mikehostetler

* remove ModelInput helper (#238) by mikehostetler

* remove ModelInput helper by mikehostetler

* react: clarify queued steering semantics by mikehostetler

* cli: codify non-interactive mix task contract (#205) by mikehostetler

## [2.0.0](https://github.com/agentjido/jido_ai/compare/v2.0.0-rc.0...2.0.0) (2026-03-15)
### Breaking Changes:

* remove Jido.AI.Thread compatibility shim by dbhowmick

* remove public Jido.AI.set_context API by dbhowmick

* react: project context lifecycle onto core thread by dbhowmick



### Features:

* react: add request-scoped tool controls (#200) by mikehostetler

* react: add request-scoped tool controls by mikehostetler

* add Igniter installer for automated setup (#169) by Nickcom4

* add Igniter installer for automated package setup by Nickcom4

* ai: add prompt builder and context lifecycle helpers (#188) by austin macciola

* react: add set_thread for conversation session resumption (#184) by dbhowmick

* react: add set_thread for conversation session resumption by dbhowmick

* add effect policy gating and runtime tool-effect application (#172) by mikehostetler

* reasoning: add effect policy and runtime tool-effect application by mikehostetler

### Bug Fixes:

* react: resolve lint issues by mikehostetler

* unify ReAct stream liveness and reasoning continuity (#196) by mikehostetler

* unify react stream liveness and reasoning continuity by mikehostetler

* use req_llm keepalive callbacks by mikehostetler

* test: align rebased stream timeout option names by mikehostetler

* react: remove unreachable assistant context clause by mikehostetler

* examples: restore weather tool compatibility by mikehostetler

* add LICENSE file (#194) by mikehostetler

* preserve OpenAI Responses continuation across tool loops (#192) by mikehostetler

* preserve openai responses tool continuation by mikehostetler

* preserve responses continuation in tool loops by mikehostetler

* align react runner with quality checks by mikehostetler

* raise and forward react max_tokens defaults by mikehostetler

* install jido as dependency via installs field by Nickcom4

* installer: satisfy doctor docs coverage by Nickcom4

* react: defer thread replacement until terminal run state by dbhowmick

* react: resolve dialyzer failures in context ops by dbhowmick

* forward streaming option from agent macro to strategy config (#186) by Edgar Gomes

* forward streaming option from agent macro to strategy config by Edgar Gomes

* break compile-connected ReAct cycle from xref issue #181 (#182) by mikehostetler

* react: break compile-connected ReAct dependency cycle by mikehostetler

* add runtime state snapshots to tool execution contexts (#180) by mikehostetler

* reasoning: inject runtime state snapshots into tool contexts by mikehostetler

* react: normalize standalone tool state snapshot aliases by mikehostetler

* react: remove unreachable snapshot fallback for dialyzer by mikehostetler

* harden Thread inspect for truncated telemetry payloads (#178) by mikehostetler

* effects: harden policy parsing and ToT policy wiring by mikehostetler

* dialyzer: remove unreachable tuple branches by mikehostetler

* reasoning: enforce deterministic tool effect ordering by mikehostetler

* dialyzer: remove unreachable fallback in ToT ordering helper by mikehostetler

* agent: preserve literal option evaluation after rebase by mikehostetler

* effects: enforce constraint normalization and ToT fallback ordering by mikehostetler

* reasoning: normalize canonical llm_result envelopes by mikehostetler

* react: forward llm opts and http options end-to-end (#171) by mikehostetler

* react: forward llm opts and http options end-to-end by mikehostetler

* react: harden llm option normalization and provider option translation by mikehostetler

* react: resolve dialyzer unreachable clauses in option mapping by mikehostetler

### Refactoring:

* examples: move examples to top-level folder (#190) by mikehostetler

* examples: move examples into standalone project by mikehostetler

* examples: keep examples in top-level folder by mikehostetler

* ai: adopt Context API and deprecate Thread shim by dbhowmick

* react: remove set_thread compatibility surface by dbhowmick

* reasoning: remove internal agent_state snapshot alias by mikehostetler