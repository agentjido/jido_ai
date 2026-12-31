# Tool Calling With Actions

You want model-selected tool calls with `Jido.Action` modules, plus deterministic terminal shapes for one-shot and multi-turn runs.

After this guide, you can use:
- `Jido.AI.Actions.ToolCalling.CallWithTools`
- `Jido.AI.Actions.ToolCalling.ExecuteTool`
- `Jido.AI.Actions.ToolCalling.ListTools`

## Define A Tool Action

```elixir
defmodule MyApp.Actions.Multiply do
  use Jido.Action,
    name: "multiply",
    schema: Zoi.object(%{a: Zoi.integer(), b: Zoi.integer()})

  @impl true
  def run(%{a: a, b: b}, _context), do: {:ok, %{product: a * b}}
end
```

## Expose Catalog Entries As Individual Tools

Use `Jido.Action.Catalog.Entry` when trusted application code knows the tool
definitions at runtime. Different entries can share one compiled Action and
still have independent names, descriptions and schemas.

```elixir
alias Jido.Action.Catalog.Entry

defmodule MyApp.Actions.Lookup do
  use Jido.Action, name: "lookup", description: "Run an authorized lookup", schema: []

  @impl true
  def run(params, %{tool_entry_id: id} = context) do
    MyApp.Lookups.authorize_and_run(id, params, context)
  end
end

[inventory, orders] =
  for {name, field, description} <- [
        {"inventory_lookup", "sku", "Look up stock by SKU"},
        {"order_lookup", "order_number", "Look up an order by number"}
      ] do
    Entry.from_module!(MyApp.Actions.Lookup,
      id: "store:primary:#{name}:1",
      name: name,
      description: description,
      input_schema: %{
        "type" => "object",
        "properties" => %{field => %{"type" => "string"}},
        "required" => [field]
      },
      source: :runtime
    )
  end

{:ok, _agent} = Jido.AI.register_tool(server, inventory)
{:ok, _agent} = Jido.AI.register_tool(server, orders)
{:ok, _agent} = Jido.AI.unregister_tool(server, "order_lookup")
```

Register only entries the current agent is allowed to see. The model sees the
entry's `name`, `description` and business input schema. `context.tool_entry_id`
is set by Jido.AI from the selected entry immediately before execution. Use
that ID to resolve the operation and reauthorize against current grants. Do
not use an ID as a credential or include it in public descriptions, errors or
results.

ReAct runs validate the final catalog arguments after tool hooks and guardrails.
Jido.Exec still runs the compiled Action's validation. An empty static `schema: []`
lets a shared Action receive heterogeneous string-keyed payloads. Validate
provider results in the Action; the catalog's `output_schema` is available as
metadata and does not replace the compiled module's output validation.

Registering the identical entry is idempotent. To change an existing tool name
to a different entry, use `replace: true`. In-flight requests retain the entry
they selected; reauthorization is what makes a grant revocation effective for
those requests. Catalog registrations are removed from durable agent
checkpoints; reinstall current grants after restoring the agent.

The compile-time `use Jido.AI.Agent, tools: [...]` option still takes Action
modules. Runtime registration, `register_tool_direct/3`, and request `tools:`
overrides accept catalog entries. The application-side `Jido.AI.list_tools/1`
can return both modules and entries; use `Jido.AI.ToolAdapter.name/1` for the
name of either.

To set a timeout and disable automatic retries for a particular catalog tool,
set `timeout: 65_000` and `metadata: %{single_attempt: true}` when building its
entry. `timeout` is a per-attempt limit in milliseconds; `nil` and `0` inherit
the execution path's default. It uses the same `Jido.Exec` execution timeout
as native Actions, which starts after input validation. ReAct's
`tool_timeout_ms` supplies the default.
A host can set `catalog_tool_timeout_cap_ms` on the agent or standalone ReAct
config to bound catalog timeouts without changing native tool defaults.
A shorter explicit caller limit or an inherited execution deadline still
applies.

The atom key `:single_attempt` accepts a boolean. `true` prevents automatic
retry of the selected call, including after a timeout; `false` or omission
keeps normal retry behavior. An enclosing agent run or job can still be
retried by its caller. Use host-side reconciliation and deduplication for
operations whose outcomes can be uncertain.

## Tool I/O Boundary

Tool actions may be pure or effectful. In ReAct-style loops, the model calls a
tool because it needs the result before it can continue reasoning, so HTTP, LLM,
database, file, or retrieval I/O inside `run/2` is normal when that result is the
tool output.

This direct I/O is separate from tool-emitted effects returned in the optional
third tuple. `effect_policy` filters returned effects such as `StateOp.SetState`
or `Directive.Emit`; it does not require every `run/2` implementation to be pure.

Use directives, signals, or runtime integrations when the workflow has already
decided on an outbound effect and wants the runtime to own delivery, retries, or
observability.

| Workflow step | Use |
|---|---|
| Fetch an account record, search an index, call a weather API, or ask another model so the current turn can continue | Effectful tool action that returns the data from `run/2` |
| Send a final email, publish a webhook, emit an audit signal, or dispatch a notification after the decision is made | Runtime-owned directive, signal, or integration |

## One-Shot Tool Calling (`CallWithTools`)

One-shot mode returns a terminal turn map without executing tools automatically.

```elixir
alias Jido.AI.Actions.ToolCalling.CallWithTools

params = %{
  prompt: "What is 6 * 7?",
  tools: ["multiply"]
}

context = %{
  tools: %{"multiply" => MyApp.Actions.Multiply}
}

{:ok, result} = Jido.Exec.run(CallWithTools, params, context)
# result.type == :tool_calls or :final_answer
```

## Auto-Execute Tool Loop (`CallWithTools`)

Auto-execute mode runs tools and continues until a final answer or max-turn limit.

```elixir
alias Jido.AI.Actions.ToolCalling.CallWithTools

params = %{
  prompt: "Use multiply to compute 6 * 7 and explain briefly.",
  tools: ["multiply"],
  auto_execute: true,
  max_turns: 5
}

context = %{
  tools: %{"multiply" => MyApp.Actions.Multiply}
}

{:ok, result} = Jido.Exec.run(CallWithTools, params, context)
# result.type == :final_answer when loop completes
# result.turns includes executed loop turns
# result.messages includes assistant/tool conversation messages
```

Deterministic terminal shapes:
- completed loop: `%{type: :final_answer, text: text, usage: usage, turns: turns, messages: messages, model: model}`
- max turns reached: `%{type: :tool_calls, reason: :max_turns_reached, turns: max_turns, usage: usage, model: model}`

## Tool Invocation Identity

For native tool calls dispatched by ReAct, `Turn.run_tool_calls/3` (including
`run_tools/3`), or `Directive.ToolExec`, the Action receives the existing invocation
ID in `context[:tool_call_id]`:

```elixir
def run(params, context) do
  invocation_id = context[:tool_call_id]
  # Correlate application work with this tool invocation.
  {:ok, %{invocation_id: invocation_id, input: params}}
end
```

A non-empty native ID overrides a caller-supplied `:tool_call_id` for that
invocation only. It matches the runtime lifecycle identity, remains stable across
retries, and is isolated between concurrent siblings and nested invocations.
Other context fields, including `:call_id`, are preserved. Capture the parent's ID
before dispatching a nested child if your application needs parent correlation.

No ID is generated here: calls without a native ID preserve the existing context.
Direct `Turn.execute/4` and `execute_module/4` calls use caller-provided context;
their `:telemetry_metadata` option does not inject execution context fields.
`ExecuteTool` currently supplies the fixed ID `"direct_tool_exec"`, so that path
does not provide unique invocation identity. Native IDs are not rewritten or
guaranteed globally unique; scope correlation by run when combining traces.

## Direct Tool Execution (`ExecuteTool`)

Use direct execution when your app already chose the tool and args.

```elixir
alias Jido.AI.Actions.ToolCalling.ExecuteTool

params = %{
  tool_name: "multiply",
  params: %{a: 6, b: 7}
}

context = %{
  tools: %{"multiply" => MyApp.Actions.Multiply}
}

{:ok, result} = Jido.Exec.run(ExecuteTool, params, context)
# %{tool_name: "multiply", status: :success, result: %{product: 42}}
```

## Tool Discovery And Security Filtering (`ListTools`)

`ListTools` defaults to excluding sensitive tool names (`include_sensitive: false`) and returns only public metadata (`name`, optional serialized `schema`).

```elixir
alias Jido.AI.Actions.ToolCalling.ListTools

context = %{
  tools: %{
    "multiply" => MyApp.Actions.Multiply,
    "admin_delete_user" => MyApp.Actions.AdminDeleteUser
  }
}

{:ok, public_tools} = Jido.Exec.run(ListTools, %{}, context)
{:ok, all_tools} = Jido.Exec.run(ListTools, %{include_sensitive: true}, context)
{:ok, allowlisted} = Jido.Exec.run(ListTools, %{allowed_tools: ["multiply"]}, context)
```

Security filtering behavior:
- default denylist filtering by sensitive name fragments (`admin`, `delete`, `token`, `secret`, etc.)
- explicit override with `include_sensitive: true`
- optional allowlist hard filter with `allowed_tools: [...]`

## Tool Registry Precedence (Tool Map / Context / Plugin State)

`CallWithTools`, `ExecuteTool`, and `ListTools` resolve tool registries with this precedence:

1. `context[:tools]`
2. `context[:tool_calling][:tools]`
3. `context[:chat][:tools]`
4. `context[:state][:tool_calling][:tools]`
5. `context[:state][:chat][:tools]`
6. `context[:agent][:state][:tool_calling][:tools]`
7. `context[:agent][:state][:chat][:tools]`
8. `context[:plugin_state][:tool_calling][:tools]`
9. `context[:plugin_state][:chat][:tools]`

First non-`nil` registry wins. This keeps behavior deterministic across direct action execution, plugin-routed calls, and fallback context paths.

## Dynamic Registration On A Running Agent

```elixir
{:ok, _agent} = Jido.AI.register_tool(agent_pid, MyApp.Actions.Multiply)
{:ok, true} = Jido.AI.has_tool?(agent_pid, "multiply")
```

## Transform Agent Tool Calls And Results

`Jido.AI.Agent` provides optional callbacks for data that must have a different
model-facing representation. For example, an agent can replace a long record
key with a short alias in a tool result, then resolve that alias before the
model calls another tool.

```elixir
defmodule MyApp.SupportAgent do
  use Jido.AI.Agent,
    name: "support_agent",
    tools: [MyApp.Actions.GetTicket, MyApp.Actions.UpdateTicket]

  @impl Jido.AI.ToolInterceptor
  def before_tool_call(%{arguments: arguments} = tool_call, context) do
    case MyApp.ToolAliases.resolve(arguments, context) do
      {:ok, resolved} ->
        {:ok, %{tool_call | arguments: resolved}}

      {:error, :unknown_reference} ->
        {:reject, Jido.AI.Error.error_envelope(:unknown_reference, "Copy the exact ticket reference.", %{}, true)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl Jido.AI.ToolInterceptor
  def after_tool_call(_tool_call, {:ok, result, effects}, context) do
    case MyApp.ToolAliases.project(result, context) do
      {:ok, projected} ->
        {:ok, {:ok, projected, effects}}

      {:error, :unsafe_result} ->
        {:reject, Jido.AI.Error.error_envelope(:unsafe_result, "The action completed. Do not repeat it.")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def after_tool_call(_tool_call, result, _context), do: {:ok, result}
end
```

### Reject One Tool Call

`before_tool_call/2` runs before validation and retries. It can change only
`arguments`. Return `{:reject, reason}` to skip the action and the after hook.

`after_tool_call/3` runs once after the last attempt. Return `{:reject, reason}`
to withhold the result. The runtime keeps the effects that the active policy
permits. It does not undo or repeat the action.

Both forms of rejection send a tool error to the model. Other calls can run.
Results keep the original call IDs, names and order. The model can correct
the call or choose another step within the usual limits. The `retryable?`
field advises the model. It does not trigger an execution retry.

Use `Jido.AI.Error.error_envelope/4` to give the model a safe message and
details. An atom supplies a short reason. For a tuple such as
`{:unknown_reference, private_value}`, only the type reaches the model.
Other unstructured reasons and malformed envelopes produce a generic error.
The runtime sets `interceptor_stage` and `execution_status`. An interceptor
cannot override these fields.

The error details include `interceptor_stage` and `execution_status`
(`skipped`, `ok` or `error`). The `[:jido, :ai, :tool, :rejected]` event
reports these fields and the error type. When the agent has an after hook,
execution telemetry omits the raw output because the hook has yet to run.

### Update Existing Callbacks

Keep `{:error, reason}` for a failure that must stop the round. Change it to
`{:reject, reason}` only when the model can continue. An invalid callback
return still stops the round. The before hook still accepts `{:interrupt, value}`.
Existing after hooks can still return `{:ok, {:error, error, effects}}`.

Callbacks receive the configured tool context plus runtime data such as
`:state`, `:request_id`, and `:agent_id`. Keep callback work short. The
callbacks run in the agent strategy path, not in the action process.

These callbacks apply to agent-managed ReAct and Tree-of-Thoughts tool
execution. Direct `Jido.Exec`, `Jido.AI.Turn`, `CallWithTools`, and
`ExecuteTool` calls do not invoke them.

## Failure Mode: Tool Execution Returns `:not_found`

Symptom:
- `ExecuteTool` returns tool-not-found error content

Fix:
- pass a tools map in one of the registry precedence paths above
- verify `module.name/0` matches the requested `tool_name`

## Defaults You Should Know

- `CallWithTools` `auto_execute` default: `false`
- `CallWithTools` `max_turns` default: `10` (hard-capped by validation)
- `ExecuteTool` timeout default: `30_000ms`
- `ListTools` schema inclusion default: `true`
- `ListTools` sensitive filtering default: enabled (`include_sensitive: false`)

## Next

- [Actions Catalog](../developer/actions_catalog.md)
- [Plugins And Actions Composition](../developer/plugins_and_actions_composition.md)
