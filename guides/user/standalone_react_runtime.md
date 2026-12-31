# Standalone ReAct Runtime

You want to run `Jido.AI.Reasoning.ReAct` directly — streaming events, checkpointing mid-run, and resuming later — without wrapping everything in a `Jido.AI.Agent`.

After this guide, you can use `run/3`, `stream/3`, `start/3`, `continue/3`, `collect/3`, and `cancel/3` to build checkpoint-aware ReAct workflows outside of the agent macro.

## Prerequisites

- A configured LLM provider (API key set, model resolvable via `Jido.AI.resolve_model/1`)
- At least one `Jido.Action` module to use as a tool
- A token secret configured for checkpoint persistence (see [Configuration](#configuration-via-config))

## When To Use / Not Use

| Approach | Use It For | Avoid It For |
|---|---|---|
| `Jido.AI.Agent` | Long-lived agent processes, per-request correlation, `ask/await` lifecycle | One-off scripts, stateless HTTP handlers |
| `Jido.AI.Reasoning.ReAct` (this guide) | Streaming pipelines, checkpoint/resume across processes or nodes, custom orchestration | Simple single-turn completions with no tools |
| `CallWithTools` | Deterministic one-shot or auto-execute tool loops without reasoning trace | Multi-iteration reasoning with checkpoint persistence |

Use the standalone runtime when you need direct control over the event stream, want to persist checkpoint tokens to external storage, or are building your own orchestration layer on top of ReAct.

## Build The Tool

```elixir
defmodule MyApp.Actions.AddNumbers do
  use Jido.Action,
    name: "add_numbers",
    schema: Zoi.object(%{a: Zoi.integer(), b: Zoi.integer()})

  @impl true
  def run(%{a: a, b: b}, _context), do: {:ok, %{sum: a + b}}
end
```

## Configuration Via Config

All runtime functions accept a config as a map, keyword list, or `Jido.AI.Reasoning.ReAct.Config` struct. `build_config/1` normalizes any of these into a `Config` struct.

```elixir
config = Jido.AI.Reasoning.ReAct.build_config(%{
  model: :fast,
  system_prompt: "Solve accurately. Use tools for arithmetic.",
  tools: [MyApp.Actions.AddNumbers],
  max_iterations: 10,
  streaming: true,

  # LLM options
  max_tokens: 4_096,
  temperature: 0.2,
  tool_choice: :auto,
  llm_opts: [thinking: %{type: :enabled, budget_tokens: 2048}, reasoning_effort: :high],
  req_http_options: [receive_timeout: 60_000],
  request_transformer: MyApp.DynamicRequestTransformer,

  # Tool execution
  tool_timeout_ms: 15_000,
  tool_max_retries: 1,
  tool_retry_backoff_ms: 200,
  tool_concurrency: 4,
  effect_policy: %{
    mode: :allow_list,
    allow: [Jido.Agent.StateOp.SetState, Jido.Agent.Directive.Emit]
  },

  # Observability
  emit_signals?: true,
  emit_telemetry?: true,
  redact_tool_args?: true,

  # Trace capture
  capture_deltas?: true,
  capture_thinking?: true,
  capture_messages?: true,

  # Checkpoint tokens
  token_secret: "my-32-byte-minimum-secret-here!!", # required for cross-process resume
  token_ttl_ms: 600_000, # 10 minutes; nil = no expiry
  token_compress?: false
})
```

`effect_policy` (and nested `constraints`, when provided) accepts atom keys, string keys, or keyword lists. Runtime policy normalization handles all three shapes.

You can also set the token secret globally:

```elixir
# config/runtime.exs
config :jido_ai, :react_token_secret, System.fetch_env!("REACT_TOKEN_SECRET")
```

## Stream Timeouts

`stream_timeout_ms` limits idle time in the native ReAct event stream.
The default value, `0`, selects the tool timeout plus 60 seconds.
Model progress and tool heartbeats reset the idle timer.

If the timer expires, Runner emits one `:request_failed` event with
`error: :stream_timeout`, `error_type: :stream_timeout`, and `timeout_ms`.
The event keeps the request ID, run ID, active model call ID, and next
sequence number. Runner stops the coordinator and closes the provider
transport. In the delegated Agent path, this event also fails the original
request and permits the worker to accept a new request.

A timeout stops active work before Runner can obtain a consistent final
checkpoint. This failure does not include a new terminal checkpoint token.
Previously issued tokens remain subject to the normal continuation policy.

These three timeout settings have separate purposes:

| Setting | Purpose | Result on expiry |
|---|---|---|
| `stream_timeout_ms` | Limit idle time in the native runtime stream | Fail the request and stop runtime work |
| ReqLLM `receive_timeout` | Limit HTTP response wait time | Return a provider transport error |
| `stream_event_timeout_ms` | Limit the caller's wait for a request event | End the caller's enumerable; runtime work can continue |

Set the HTTP timeout and native timeout to match the required response wait.
Increasing the caller's event timeout does not change the native timeout.
An explicit cancellation emits `:request_cancelled`. A consumer halt, such
as `Enum.take/2`, requests cancellation without emitting a timeout failure.

### Live Timeout Acceptance Test

The opt-in test at `test/jido_ai/live/react_stream_timeout_live_test.exs`
uses real OpenAI HTTP requests. A local relay forwards each request and
holds the provider's original SSE bytes. It can hold all response bytes or
hold the stream after one text delta. It does not create model responses.

Set `OPENAI_API_KEY` in your shell. From the repository on the PR branch, run:

```sh
JIDO_LIVE_MODEL=openai:gpt-4.1-mini JIDO_LIVE_IDLE_MS=5000 \
  mix test test/jido_ai/live/react_stream_timeout_live_test.exs \
  --include live --include flaky --seed 0
```

This run uses nine provider requests. Each request has no tools, one model
iteration, and a maximum of 64 output tokens. The HTTP timeout is 60 seconds;
the fault cases use a 5-second native idle timeout.

The seven test cases must all pass:

| Case | Required evidence |
|---|---|
| Normal response | Real text, one `request_completed` event, and a non-empty answer |
| Runner, before first response | Provider HTTP 200 and held SSE bytes, then exactly one timeout failure |
| Runner, after first text delta | One real text delta, held SSE bytes, then exactly one timeout failure |
| Agent, before first response | Original parent request fails, sink clears, worker becomes idle, and the same worker completes the next live request |
| Agent, after first text delta | Same parent and worker checks, with a real text delta before timeout |
| Explicit cancellation | One `request_cancelled` event with the specified reason |
| Consumer halt | No timeout failure; the coordinator and relay close |

Timeout events must keep the request ID, run ID, model call ID, and strictly
increasing sequence numbers. The relay must observe client closure and
request upstream cancellation within two seconds after collection. The
standalone cases must leave no coordinator task. The Agent cases must keep
the failed request stable after the next request succeeds.

Each passed case writes one record to `tmp/issue-381-live.jsonl`. Records
include provider request IDs, event kinds and sequence numbers, and cleanup
results. They exclude API keys and model text. Use `JIDO_LIVE_REPORT` to select
another report file. A successful full run produces seven records and seven
passed tests. The report file is cleared at the start of each run.

If authentication fails or no provider bytes reach the gate before native
timeout, the test fails. This result does not prove the timeout path. If the
provider is slow, increase `JIDO_LIVE_IDLE_MS` to `10000` and repeat the run.
The accepted range is 1 to 30 seconds. A caller event timeout does not change
this setting.

For a comparison with the previous code, run the standalone
`before_response` case with the same relay on the unpatched 2.4 source. It
must fail the terminal-event assertion. This confirms that the test detects
the original defect. Select this case with:

```sh
mix test test/jido_ai/live/react_stream_timeout_live_test.exs \
  --include live --include flaky --only live_case:runner_before_response --seed 0
```

Client cleanup evidence does not establish when the remote provider stops
its own computation.

## Catalog Tool Execution And Continuation

The runtime `tools:` option accepts a list or name-keyed map of compiled Action
modules and `Jido.Action.Catalog.Entry` values. [Tool Calling With Actions](tool_calling_with_actions.md#expose-catalog-entries-as-individual-tools)
shows how to construct entries that share one implementation.

Select grants before starting a run. A per-turn `transform_request/4` can
select a subset of the catalog, including an empty map. It cannot add entries
or change which entry a tool name selects. The same rule applies when a request
sets `allowed_tools:` or overrides the agent's `tools:`. If a transformer adds
tools to a restricted request, move those tools into the request registry and
select them by name in the transformer. Unrestricted runs that use only native
Actions still permit transformers to supply native modules.

Checkpoints store names and a fingerprint for selections that include catalog
entries. Native-only selections retain the module map used in v2.5. Resume
with the same trusted configuration. Removing or replacing a selected catalog
entry or changing its execution policy prevents the pending call from running.
Catalog tokens issued before per-entry policy fingerprinting must be renewed
from a new run; native-only token fingerprints are unchanged. Use signed continuation tokens
for storage outside the application. Only load state maps from trusted sources.
Check current authorization again on every invocation, including after resume.

`Entry.timeout` overrides the `tool_timeout_ms` default for the selected entry
when positive. A host `catalog_tool_timeout_cap_ms` and a shorter inherited
execution deadline still apply. Parallel calls have separate execution budgets
and use the same `Jido.Exec` callback timeout as native Actions. ReAct also
bounds blocked validation with a worker budget that starts when a call takes
an execution slot. ReAct owns retries and waits `tool_retry_backoff_ms`
between attempts; each attempt runs with zero inner Exec retries. The
automatic runtime idle timeout accounts for catalog budgets; explicit idle
timeouts and public heartbeats keep their settings. ReAct rejects timer values
outside the range supported by the runtime.

For an external call that should not be automatically retried, set
`metadata: %{single_attempt: true}` on its entry. This leaves native siblings
and unmarked entries on the configured retry policy. ReAct rejects continuation
of an unresolved round containing such a call with
`:single_attempt_reconciliation_required`, including from the `:after_llm`
checkpoint. Completed rounds can resume normally, and tokens can still be
inspected without resuming execution.

Cancellation stops queued calls, blocked input validation and further ReAct
retries. Active callbacks can continue until `Jido.Exec` returns or times
out. A timeout does not tell you whether the provider committed the
operation. These policies do not
prevent a model from requesting a new call or a host from replaying an
enclosing job. Reconcile ambiguous outcomes and deduplicate side effects in
the host.

## Parallel Tool Ordering

ReAct may execute tool calls concurrently (`tool_concurrency > 1`), but runtime output remains deterministic:

- `:tool_completed` events are emitted in the original LLM tool-call order
- tool result messages appended to thread context preserve that same order

This means completion timing differences between tools do not reorder the observable runtime contract.

## Tool Context State Snapshots

Each Action receives its native invocation ID in `context[:tool_call_id]`, matching
the `:tool_started` and `:tool_completed` events. It overrides conflicting caller
context, stays stable across retries, and is local to the invocation. See
[Tool Invocation Identity](tool_calling_with_actions.md#tool-invocation-identity).

Tool actions can read state snapshots from context keys:

- `:state` (canonical, core Jido-compatible)

When ReAct is used through `Jido.AI.Agent`, this key is injected automatically. In standalone runtime usage,
you can pass it through `stream/3` or `start/3` opts (`context: %{state: ...}`).

If this key is present, ReAct refreshes it between tool rounds using allowed `StateOp` effects in tool-call order.

## Dynamic Request Shaping

`request_transformer` is the seam for classifier and retrieval flows where each LLM turn needs a different tool set or output schema.

```elixir
defmodule MyApp.DynamicRequestTransformer do
  def transform_request(request, _state, _config, runtime_context) do
    seen_codes = get_in(runtime_context, [:state, :seen_codes]) || []

    case seen_codes do
      [] ->
        {:ok, %{tools: request.tools}}

      codes ->
        {:ok,
         %{
           tools: %{},
           llm_opts: [
             provider_options: [
               response_schema: %{
                 type: "object",
                 properties: %{code: %{enum: codes}}
               }
             ]
           ]
         }}
    end
  end
end
```

Typical pattern:

- First turn exposes retrieval tools.
- Retrieval tools write constrained IDs into `context[:state]` with `Jido.Agent.StateOp.SetState`.
- Later turns disable tools and inject a schema derived from that runtime state.

This keeps the LLM-visible tool list, the executable tool registry, and the structured-output contract aligned inside one run.

The overrides map also accepts `model:` to swap which provider handles the next turn. The runtime re-validates any `llm_opts.provider_options` overrides against the override model's provider schema, so a transformer can route between providers and add provider-specific options on the matching turns without breaking validation on the other ones:

```elixir
def transform_request(_request, _state, _config, _runtime_context) do
  case current_review_model() do
    %{provider: :xai} = model ->
      {:ok,
       %{
         model: model,
         llm_opts: [provider_options: [xai_api: :responses]]
       }}

    model ->
      {:ok, %{model: model}}
  end
end
```

The runner adds `previous_response_id` only when the selected provider schema
supports it and the preceding response came from the same model. This check runs
after `transform_request/4` selects the model. A model or provider change uses the
full message history without an automatic continuation ID. Checkpoints retain
the response model; older checkpoints without that field also use full history.

### Customizing Generated Tool Definitions

A configured request transformer can optionally implement
`transform_tool_definitions/4`. The runner calls it after `transform_request/4`
and tool regeneration, before ReqLLM builds either a streaming or non-streaming
provider request. It receives the generated `ReqLLM.Tool` list, runtime state,
original config, and runtime context.

```elixir
def transform_tool_definitions(tools, _state, _config, context) do
  {:ok, Enum.map(tools, fn tool ->
    %{tool | description: Map.get(context[:tool_descriptions] || %{}, tool.name, tool.description)}
  end)}
end
```

Keep each tool's name and return one definition per input tool. The action
execution registry stays unchanged. Select or remove actions through
`transform_request/4` instead. Return `{:error, reason}` to stop the turn before
sending a provider request.

## Deterministic ReAct Tests

Use `Jido.AI.TestCase` when you need to test ReAct behavior without stubbing `ReqLLM` internals. The helper scripts model decisions while your app still runs its real ReAct runtime, tools, event projection, and assertions.

```elixir
defmodule MyApp.AgentTest do
  use Jido.AI.TestCase, async: true

  test "agent reads a file and answers" do
    expect_react do
      user "summarize README"
      call "read", %{path: "README.md"}
      answer "README says Hello."
    end

    result =
      Jido.AI.Reasoning.ReAct.run("summarize README", %{
        tools: [MyApp.Actions.ReadFile]
      })

    assert_final_answer(result, "README says Hello.")
    assert_tool_called(result, "read", %{path: "README.md"})
    assert_no_runtime_failure(result)
  end
end
```

For code that starts agents outside the current test process tree, pass the returned script explicitly:

```elixir
script =
  expect_react do
    user "summarize README"
    answer "README says Hello."
  end

MyAgent.ask_sync(pid, "summarize README", react_opts(script))
```

For direct standalone `ReAct.run/3` configs, put `react_llm_opts(script)` under `:llm_opts`.

## Run To Completion

`run/3` streams internally and returns the aggregated result map. Simplest path when you do not need the event stream.

```elixir
alias Jido.AI.Reasoning.ReAct

config = %{
  model: :fast,
  system_prompt: "Solve accurately. Use tools for arithmetic.",
  tools: [MyApp.Actions.AddNumbers],
  token_secret: "my-32-byte-minimum-secret-here!!"
}

result = ReAct.run("What is 19 + 23?", config, name: "person_42")

# result =>
# %{
#   result: "19 + 23 = 42",
#   termination_reason: :final_answer,
#   usage: %{input_tokens: 120, output_tokens: 45},
#   final_token: "rt2.eyJhbGci...",
#   trace: [%Jido.AI.Runtime.Event{...}, ...]
# }
```

Use the optional `:name` run option when the provider supports participant
labels. ReAct stores the name on the user message and includes it in the generic
message map sent to ReqLLM. The same option is available for a new query passed
to `stream_from_state/3`, and for `steer/3` or `inject/3` input.

## Streaming

`stream/3` returns a lazy `Enumerable` of `Jido.AI.Runtime.Event` structs. Process events as they arrive, then reduce the stream with `collect_stream/1` if you need the terminal result.

```elixir
alias Jido.AI.Reasoning.ReAct

events = ReAct.stream("What is 19 + 23?", config)

# Process events lazily
events
|> Stream.each(fn event ->
  IO.puts("[#{event.kind}] iteration=#{event.iteration} #{inspect(event.data)}")
end)
|> Stream.run()

# Or collect into a result map
result = ReAct.stream("What is 19 + 23?", config) |> ReAct.collect_stream()
```

## Start + Collect With Checkpoint Tokens

`start/3` returns run metadata and a stream handle. Consume the stream to drive execution, then extract the checkpoint token from the result.

```elixir
alias Jido.AI.Reasoning.ReAct

{:ok, handle} = ReAct.start("What is 19 + 23?", config)

# handle =>
# %{
#   run_id: "run_abc123",
#   request_id: "req_def456",
#   events: #Stream<...>,
#   checkpoint_token: nil
# }

# Drive the stream to completion and collect
result = ReAct.collect_stream(handle.events)

# result.final_token contains the checkpoint token (if the runtime emitted one)
```

## Checkpoint + Resume Flow

Persist a checkpoint token to your database or cache, then resume the run later — even in a different process or on a different node.

```elixir
alias Jido.AI.Reasoning.ReAct

# 1. Start and collect to get a checkpoint token
{:ok, handle} = ReAct.start("What is 19 + 23?", config)
result = ReAct.collect_stream(handle.events)
token = result.final_token

# 2. Persist the token (your storage layer)
MyApp.Repo.insert!(%MyApp.Checkpoint{token: token, run_id: handle.run_id})

# 3. Later: resume from the token
#    Config MUST match the original (same model, tools, system_prompt, request_transformer) —
#    the token includes a config fingerprint that is verified on decode.
{:ok, resumed} = ReAct.continue(token, config)
resumed_result = ReAct.collect_stream(resumed.events)

# Or use collect/3 which handles continue + collect in one call
{:ok, collected} = ReAct.collect(token, config, run_until_terminal?: true)
```

### Inspect Without Resuming

Pass `run_until_terminal?: false` to `collect/3` to decode the token and read state without running the LLM again:

```elixir
{:ok, snapshot} = ReAct.collect(token, config, run_until_terminal?: false)
# snapshot.result, snapshot.termination_reason, snapshot.token_payload
```

## Cancel A Run

`cancel/3` marks a checkpoint token as cancelled and returns a new replacement token. The cancelled token cannot be resumed.

```elixir
alias Jido.AI.Reasoning.ReAct

{:ok, cancelled_token} = ReAct.cancel(token, config)
# Default reason: :cancelled

{:ok, cancelled_token} = ReAct.cancel(token, config, :user_aborted)
```

Attempting to `continue/3` a cancelled token will restore a state with `status: :cancelled` — the runner will not produce new LLM calls.

## Event Stream Item Shapes

Every event is a `Jido.AI.Runtime.Event` struct:

```elixir
%Jido.AI.Runtime.Event{
  id: "evt_abc123",
  seq: 1,
  at_ms: 1740268800000,
  run_id: "run_abc123",
  request_id: "req_def456",
  iteration: 1,
  kind: :llm_completed,        # see kinds below
  llm_call_id: "call_xyz",     # present for LLM events
  tool_call_id: nil,           # present for tool events
  tool_name: nil,              # present for tool events
  data: %{...}                 # kind-specific payload
}
```

### Event Kinds

| Kind | Emitted When | Notable `data` Fields |
|---|---|---|
| `:request_started` | Run begins | — |
| `:llm_started` | LLM call dispatched | — |
| `:llm_delta` | Streaming token received | delta content |
| `:llm_completed` | LLM call finished | result, usage |
| `:tool_started` | Tool execution begins | tool args |
| `:tool_completed` | Tool execution finished | tool result |
| `:checkpoint` | Checkpoint token issued | `%{token: "rt2..."}` |
| `:request_completed` | Run finished successfully | `%{result: ..., termination_reason: ..., usage: ...}` |
| `:request_failed` | Run failed | `%{error: ...}` |
| `:request_cancelled` | Run was cancelled | — |

The final `:checkpoint` event has `data.reason == :terminal`. It now arrives
before `:request_completed`, `:request_failed`, or `:request_cancelled`. Consumers
that stop at the terminal event can retain the final checkpoint token.

`collect_stream/1` reduces the full event list into:

```elixir
%{
  result: "...",
  termination_reason: :final_answer | :failed | :cancelled,
  usage: %{input_tokens: ..., output_tokens: ...},
  final_token: "rt2...",
  trace: [%Event{}, ...]
}
```

## Defaults You Should Know

- `model` default: `:fast`
- `max_iterations` default: `10`
- `streaming` default: `true`
- `max_tokens` default: `4_096`
- `temperature` default: `0.2`
- `tool_choice` default: `:auto`
- `llm_opts` default: `[]`
- `req_http_options` default: `[]`
- `tool_timeout_ms` default: `15_000` (used when no entry timeout is declared)
- `catalog_tool_timeout_cap_ms` default: `nil` (optional per-attempt ceiling for catalog tools)
- `tool_max_retries` default: `1`
- `tool_retry_backoff_ms` default: `200`
- `tool_concurrency` default: `4`
- `token_ttl_ms` default: `nil` (no expiry)
- `token_compress?` default: `false`
- Checkpoint token format is `rt2.` (`v2` payload); legacy `rt1`/`thread` payloads are rejected
- Observability flags (`emit_signals?`, `emit_telemetry?`, `redact_tool_args?`) default: `true`
- Trace flags (`capture_deltas?`, `capture_thinking?`, `capture_messages?`) default: `true`

## Failure Mode: Config Fingerprint Mismatch On Resume

Symptom:
- `continue/3` or `collect/3` returns `{:error, :token_config_mismatch}`

Fix:
- The config you pass to `continue/3` must match the config used when the token was issued. The token encodes a SHA-256 fingerprint of model, system prompt, max iterations, streaming flag, tool execution settings, and tool names.
- Verify you are passing the same `model`, `system_prompt`, `tools`, `request_transformer`, `max_iterations`, `streaming`, and `tool_exec` settings.

## Failure Mode: Token Expired

Symptom:
- `continue/3` returns `{:error, :token_expired}`

Fix:
- Increase `token_ttl_ms` or set to `nil` for no expiry.
- Resume sooner after the checkpoint is issued.

## Failure Mode: Ephemeral Token Secret Warning

Symptom:
- Logger warning: "using ephemeral token secret... checkpoint tokens expire on VM restart"

Fix:
- Set a persistent secret in your config:

```elixir
# config/runtime.exs
config :jido_ai, :react_token_secret, System.fetch_env!("REACT_TOKEN_SECRET")
```

- Or pass `token_secret` explicitly in the config map.

## Failure Mode: Insecure Token Secret Rejected

Symptom:
- `ArgumentError`: "insecure ReAct token secret rejected"

Fix:
- You are using the legacy default secret. Replace it with a real secret (at least 32 bytes recommended).

## Next

- [First Agent](first_react_agent.md)
- [Tool Calling With Actions](tool_calling_with_actions.md)
- [Request Lifecycle And Concurrency](request_lifecycle_and_concurrency.md)
- [Strategy Selection Playbook](strategy_selection_playbook.md)

## Native Structured Final Output

Use `output: [schema: schema, mode: :native]` to submit the final object through a
strict final-answer tool while the ReAct loop can still call its normal action tools:

```elixir
config = Jido.AI.Reasoning.ReAct.build_config(%{
  model: :capable,
  tools: [MyApp.Actions.AddNumbers],
  output: [schema: Zoi.object(%{sum: Zoi.integer()}), mode: :native]
})
```

Native mode adds the reserved `jido_ai_final_answer` tool and requires a tool call
on each turn. The model can choose an action tool or submit its final answer. The
final-answer call is consumed by the runtime and validated with the output schema,
without executing a Jido action. Its response is recorded in the conversation so
tool-call history remains complete.

Some providers can return the final-answer call and action calls in one response.
The default `end_strategy: :graceful` executes the action calls first and then
accepts the final answer. It does not make another model request. Use
`end_strategy: :early` to accept the final answer immediately and record the
other action calls as skipped. A response with more than one final-answer call
still fails validation.

Strict enforcement depends on the provider and model. Local schema validation
always runs. If a model returns prose or an invalid object, the existing
`on_validation_error` and `retries` options control repair or failure. Repair calls
receive the full retained conversation, including tool results and the complete
assistant answer; they do not use a truncated preview as model input. Event and
error previews remain bounded and redacted.

The default `mode: :prompt` keeps prompt-based output instructions. Use it with
models that do not support required tool calls. A request transformer can still
apply policy to repair messages and model options.
