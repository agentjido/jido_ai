defmodule Jido.AI.Directive.ToolExec do
  @moduledoc """
  Directive to execute a Jido.Action as a tool.

  The runtime will execute this asynchronously and send the result back
  as a `ai.tool.result` signal.

  A non-empty directive ID is passed to the Action as `context[:tool_call_id]`,
  overriding any caller-supplied value for this invocation. It remains stable
  across retries, and other context fields are preserved. An empty ID leaves
  the context unchanged; no ID is generated.

  ## Execution Modes

  1. **Direct module execution** (preferred): When `action_module` is provided,
     the module is executed directly via `Turn.execute_module/4`, bypassing
     name-based lookup. This is used by strategies that maintain their own tool lists.

  2. **Name lookup**: When `action_module` is nil, runtime resolves the tool name
     against the current strategy/plugin tool map and executes via `Jido.AI.Turn`.
     Catalog entries must use name lookup. Their declared timeout is bounded by
     any positive directive timeout and the host's catalog timeout cap.

  A positive native directive timeout covers validation and all Exec retries
  for one directive attempt. Each directive retry gets a new budget, subject
  to the inherited deadline.

  ## Argument Normalization

  LLM tool calls return arguments with string keys (from JSON). The execution
  normalizes arguments using the tool's schema before execution:
  - Converts string keys to atom keys
  - Parses string numbers to integers/floats based on schema type

  This ensures consistent argument semantics whether tools are called via
  DirectiveExec or any other path.
  """

  @schema Zoi.struct(
            __MODULE__,
            %{
              id: Zoi.string(description: "Tool call ID from LLM (ReqLLM.ToolCall.id)"),
              tool_name:
                Zoi.string(
                  description: "Name of the tool (resolved from runtime tool map if action_module not provided)"
                ),
              action_module:
                Zoi.atom(description: "Module to execute directly (bypasses name lookup)")
                |> Zoi.optional(),
              arguments:
                Zoi.map(description: "Arguments from LLM (string keys, normalized before exec)")
                |> Zoi.default(%{}),
              context:
                Zoi.map(description: "Execution context passed to Jido.Exec.run/3")
                |> Zoi.default(%{}),
              timeout_ms: Zoi.integer(description: "Per-attempt timeout in milliseconds") |> Zoi.optional(),
              max_retries:
                Zoi.integer(description: "Maximum retry attempts after initial failure")
                |> Zoi.default(0),
              retry_backoff_ms:
                Zoi.integer(description: "Fixed retry backoff in milliseconds")
                |> Zoi.default(0),
              request_id: Zoi.string(description: "Request correlation ID") |> Zoi.optional(),
              iteration: Zoi.integer(description: "Current ReAct iteration") |> Zoi.optional(),
              metadata: Zoi.map(description: "Arbitrary metadata for tracking") |> Zoi.default(%{})
            },
            coerce: true
          )

  @type t :: unquote(Zoi.type_spec(@schema))
  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @doc false
  def schema, do: @schema

  @doc "Create a new ToolExec directive."
  def new!(attrs) when is_map(attrs) do
    case Zoi.parse(@schema, attrs) do
      {:ok, directive} -> directive
      {:error, errors} -> raise "Invalid ToolExec: #{inspect(errors)}"
    end
  end
end

defimpl Jido.AgentServer.DirectiveExec, for: Jido.AI.Directive.ToolExec do
  @moduledoc """
  Spawns an async task to execute a Jido.Action and sends the result back
  to the agent as a `ai.tool.result` signal.

  Supports two execution modes:
  1. Direct module execution when `action_module` is provided (bypasses Registry)
  2. Registry lookup by `tool_name` when `action_module` is nil

  Uses `Jido.AI.Turn` for execution, which provides consistent error
  handling, parameter normalization, and telemetry.

  ## Error Handling (Issue #2 Fix)

  The entire task body is wrapped in try/rescue/catch to ensure that a
  `tool_result` signal is always sent back to the agent, even if:
  - Tool execution raises an exception
  - Signal construction fails
  - Any other unexpected error occurs

  This prevents the Machine from deadlocking in `awaiting_tool` state.
  """

  alias Jido.AI.Error
  alias Jido.AI.Observe
  alias Jido.AI.Signal
  alias Jido.AI.{ToolInvocation, ToolRegistry}
  alias Jido.AI.Turn
  alias Jido.Action.Catalog.Entry
  alias Jido.Tracing.Context, as: TraceContext

  def exec(directive, _input_signal, state) do
    %{
      id: call_id,
      tool_name: tool_name,
      arguments: arguments,
      context: context
    } = directive

    context = if call_id != "", do: Map.put(context, :tool_call_id, call_id), else: context

    action_module = Map.get(directive, :action_module)
    timeout_ms = Map.get(directive, :timeout_ms)
    max_retries = max(Map.get(directive, :max_retries, 0), 0)
    retry_backoff_ms = max(Map.get(directive, :retry_backoff_ms, 0), 0)
    metadata = Map.get(directive, :metadata, %{})
    obs_cfg = metadata[:observability] || context[:observability] || %{}
    request_id = Map.get(directive, :request_id) || metadata[:request_id] || context[:request_id]
    iteration = Map.get(directive, :iteration) || metadata[:iteration] || context[:iteration]
    run_id = metadata[:run_id] || context[:run_id] || request_id
    agent_id = metadata[:agent_id] || context[:agent_id]
    strategy = metadata[:strategy] || context[:strategy]

    agent_pid = self()
    task_supervisor = Jido.AI.Directive.Helpers.get_task_supervisor(state)

    # Get tools from state (agent's registered actions from skill or strategy)
    {tools, cap} = get_tools_from_state(state)
    {tool, dispatch} = select_dispatch(action_module, tool_name, tools)

    policy =
      ToolInvocation.policy(tool,
        default_timeout_ms: 30_000,
        timeout_ms: timeout_ms,
        catalog_tool_timeout_cap_ms: cap,
        max_retries: max_retries,
        retry_backoff_ms: retry_backoff_ms
      )

    # Capture parent trace context before spawning
    parent_trace_ctx = TraceContext.get()

    case Task.Supervisor.start_child(task_supervisor, fn ->
           # Restore trace context in child task
           if parent_trace_ctx, do: Process.put({:jido, :trace_context}, parent_trace_ctx)

           event_meta = %{
             agent_id: agent_id,
             request_id: request_id,
             run_id: run_id,
             iteration: iteration,
             llm_call_id: nil,
             tool_call_id: call_id,
             tool_name: tool_name,
             model: nil,
             origin: :worker_runtime,
             operation: :tool_execute,
             strategy: strategy,
             termination_reason: nil,
             error_type: nil
           }

           start_ms = System.monotonic_time(:millisecond)
           span_ctx = Observe.start_span(obs_cfg, Observe.tool(:span), event_meta)
           signal_metadata = signal_metadata(event_meta)

           emit_tool_started(agent_pid, call_id, tool_name, arguments, signal_metadata)

           maybe_emit(
             obs_cfg,
             Observe.tool(:start),
             %{duration_ms: 0, queue_ms: 0, retry_count: 0},
             event_meta
           )

           execute = fn exec_opts ->
             {attempt_context, opts} = attempt_options(tool, context, policy.timeout_ms, exec_opts)
             execute_action(dispatch, arguments, attempt_context, event_meta, policy.timeout_ms, opts)
           end

           {result, retry_count} =
             execute_with_retries(task_supervisor, execute, policy, context, event_meta, obs_cfg)

           duration_ms = System.monotonic_time(:millisecond) - start_ms

           case result do
             {:ok, _res, _effects} ->
               Observe.finish_span(span_ctx, %{duration_ms: duration_ms, retry_count: retry_count})

               maybe_emit(
                 obs_cfg,
                 Observe.tool(:complete),
                 %{duration_ms: duration_ms, retry_count: retry_count},
                 event_meta
               )

             {:error, %{type: :timeout} = error, _effects} ->
               Observe.finish_span_error(span_ctx, :error, error, [])

               timeout_meta = Map.merge(event_meta, %{error_type: :timeout})

               maybe_emit(
                 obs_cfg,
                 Observe.tool(:timeout),
                 %{duration_ms: duration_ms, retry_count: retry_count},
                 timeout_meta
               )

               maybe_emit(
                 obs_cfg,
                 Observe.tool(:error),
                 %{duration_ms: duration_ms, retry_count: retry_count},
                 Map.put(timeout_meta, :termination_reason, :error)
               )

             {:error, %{type: type}, _effects} ->
               Observe.finish_span_error(span_ctx, :error, %{type: type}, [])

               maybe_emit(
                 obs_cfg,
                 Observe.tool(:error),
                 %{duration_ms: duration_ms, retry_count: retry_count},
                 Map.merge(event_meta, %{error_type: type, termination_reason: :error})
               )

             {:error, _other, _effects} ->
               Observe.finish_span_error(span_ctx, :error, %{type: :executor}, [])

               maybe_emit(
                 obs_cfg,
                 Observe.tool(:error),
                 %{duration_ms: duration_ms, retry_count: retry_count},
                 Map.merge(event_meta, %{error_type: :executor, termination_reason: :error})
               )
           end

           # Signal construction in a separate try to ensure we always attempt delivery
           send_tool_result(agent_pid, call_id, tool_name, result, signal_metadata)
         end) do
      {:ok, _pid} ->
        {:async, nil, state}

      {:error, reason} ->
        signal_metadata =
          %{
            request_id: request_id,
            run_id: run_id,
            iteration: iteration,
            origin: :worker_runtime,
            operation: :tool_execute,
            strategy: strategy
          }
          |> Enum.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.new()

        send_tool_result(
          agent_pid,
          call_id,
          tool_name,
          {:error,
           Error.error_envelope(
             :supervisor,
             "Failed to start tool execution task",
             %{tool_name: tool_name, reason: inspect(reason)},
             true
           ), []},
          signal_metadata
        )

        {:ok, state}
    end
  end

  defp execute_with_retries(supervisor, execute, policy, retry_context, event_meta, obs_cfg) do
    tool_name = event_meta.tool_name

    cond do
      is_integer(policy.timeout_ms) and policy.timeout_ms > 0 and not ToolInvocation.valid_timer?(policy.timeout_ms) ->
        {{:error, Error.error_envelope(:validation, "Unsupported tool timeout", %{tool_name: tool_name}), []}, 0}

      policy.max_retries > 0 and not ToolInvocation.valid_timer?(policy.retry_backoff_ms) ->
        {{:error, Error.error_envelope(:validation, "Unsupported retry backoff", %{tool_name: tool_name}), []}, 0}

      true ->
        0..policy.max_retries
        |> Enum.reduce_while(nil, fn attempt, _acc ->
          if attempt > 0 do
            maybe_emit(obs_cfg, Observe.tool(:retry), %{duration_ms: 0, retry_count: attempt}, event_meta)
            if policy.retry_backoff_ms > 0, do: Process.sleep(policy.retry_backoff_ms)
          end

          result =
            execute_attempt(execute, policy.timeout_ms, supervisor)
            |> normalize_result(tool_name)
            |> ToolInvocation.restrict_retries(policy.single_attempt?)

          if attempt < policy.max_retries and Error.retryable?(result) and
               ToolInvocation.retry_fits_deadline?(policy.retry_backoff_ms, retry_context) do
            {:cont, {result, attempt}}
          else
            {:halt, {result, attempt}}
          end
        end)
    end
  end

  # Exec owns callback cleanup. Bound its internal retries with one deadline
  # instead of killing the process that owns a running callback.
  defp attempt_options(module, context, timeout, opts)
       when is_atom(module) and is_integer(timeout) and timeout > 0 do
    context = ToolInvocation.with_deadline(context, timeout)
    retry? = fn reason -> ToolInvocation.retry_fits_deadline?(0, context) and Jido.Action.Error.retryable?(reason) end
    {context, Keyword.put(opts, :retryable?, retry?)}
  end

  defp attempt_options(_tool, context, _timeout, opts), do: {context, opts}

  defp execute_attempt(execute, timeout, supervisor) when is_integer(timeout) and timeout > 0 do
    case Turn.guard_validation(supervisor, timeout, execute) do
      {:ok, result} ->
        result

      _timeout_or_exit ->
        {:error, Error.error_envelope(:timeout, "Tool execution timed out", %{timeout_ms: timeout}, true), []}
    end
  end

  defp execute_attempt(execute, _timeout, _supervisor), do: execute.([])

  defp select_dispatch(nil, tool_name, tools) do
    with {:ok, registry} <- ToolRegistry.new(tools),
         {:ok, tool} <- ToolRegistry.fetch(registry, tool_name) do
      {tool, &Turn.execute_tool(tool_name, tool, &1, &2, &3)}
    else
      :error -> {nil, &Turn.execute(tool_name, &1, &2, &3)}
      {:error, _} -> {nil, &Turn.execute(tool_name, &1, &2, Keyword.put(&3, :tools, tools))}
    end
  end

  defp select_dispatch(action_module, tool_name, tools) do
    if catalog_binding?(tools, tool_name) do
      {nil,
       fn _arguments, _context, _opts ->
         {:error, Error.error_envelope(:validation, "Catalog tools must be executed by name", %{tool_name: tool_name}),
          []}
       end}
    else
      {action_module, &Turn.execute_module(action_module, &1, &2, &3)}
    end
  end

  defp catalog_binding?(%Entry{name: name}, name), do: true
  defp catalog_binding?(%Entry{}, _name), do: false
  defp catalog_binding?(tools, name) when is_map(tools), do: match?(%Entry{}, Map.get(tools, name))
  defp catalog_binding?(tools, name) when is_list(tools), do: Enum.any?(tools, &match?(%Entry{name: ^name}, &1))
  defp catalog_binding?(_tools, _name), do: false

  defp execute_action(dispatch, arguments, context, event_meta, timeout_ms, exec_opts) do
    tool_name = event_meta.tool_name
    timeout_opts = if is_integer(timeout_ms) and timeout_ms > 0, do: [timeout: timeout_ms], else: []

    try do
      telemetry_metadata = turn_telemetry_metadata(event_meta, context)
      opts = [telemetry_metadata: telemetry_metadata] ++ timeout_opts ++ exec_opts

      dispatch.(arguments, context, opts)
    rescue
      e ->
        {:error,
         Error.error_envelope(
           :exception,
           Exception.message(e),
           %{tool_name: tool_name, exception_type: inspect(e.__struct__)},
           false
         ), []}
    catch
      kind, reason ->
        {:error,
         Error.error_envelope(
           :exception,
           "Caught #{kind}: #{inspect(reason)}",
           %{tool_name: tool_name, kind: kind},
           false
         ), []}
    end
  end

  defp turn_telemetry_metadata(event_meta, context) when is_map(event_meta) do
    call_id = Map.get(event_meta, :tool_call_id)
    Map.merge(event_meta, %{call_id: call_id, tool_interceptor: context[:agent_module]})
  end

  defp normalize_result({:ok, result, effects}, _tool_name), do: {:ok, result, List.wrap(effects)}

  defp normalize_result({:error, reason, effects}, tool_name) do
    {:error, Error.normalize(reason, :execution_error, "Tool execution failed", %{tool_name: tool_name}),
     List.wrap(effects)}
  end

  defp maybe_emit(obs_cfg, event, measurements, metadata) do
    Observe.emit(obs_cfg, event, measurements, metadata)
  end

  defp emit_tool_started(agent_pid, call_id, tool_name, arguments, metadata) do
    signal =
      Signal.ToolStarted.new!(%{
        call_id: call_id,
        tool_name: tool_name,
        arguments: arguments,
        metadata: metadata
      })

    Jido.AgentServer.cast(agent_pid, signal)
  rescue
    _ -> :ok
  end

  # Sends tool result signal, with fallback for signal construction failures
  defp send_tool_result(agent_pid, call_id, tool_name, result, metadata) do
    signal =
      Signal.ToolResult.new!(%{
        call_id: call_id,
        tool_name: tool_name,
        result: normalize_result(result, tool_name),
        metadata: metadata
      })

    Jido.AgentServer.cast(agent_pid, signal)
  rescue
    e ->
      # If signal construction fails, try with a minimal error signal
      fallback_signal =
        Signal.ToolResult.new!(%{
          call_id: call_id,
          tool_name: tool_name || "unknown",
          result:
            {:error,
             Error.error_envelope(
               :internal_error,
               "Signal construction failed: #{Exception.message(e)}",
               %{tool_name: tool_name || "unknown"},
               false
             ), []},
          metadata: metadata
        })

      Jido.AgentServer.cast(agent_pid, fallback_signal)
  end

  defp signal_metadata(event_meta) do
    event_meta
    |> Map.take([:request_id, :run_id, :iteration, :origin, :operation, :strategy])
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp get_tools_from_state(%Jido.AgentServer.State{agent: agent}) do
    get_tools_from_state(agent.state)
  end

  defp get_tools_from_state(state) when is_map(state) do
    config = get_in(state, [:__strategy__, :config]) || %{}
    fallback = state[:tools] || get_in(state, [:tool_calling, :tools]) || %{}

    tools =
      case config[:actions_by_name] do
        tools when is_map(tools) and map_size(tools) > 0 -> tools
        tools when is_map(tools) -> native_fallback(fallback)
        _ -> fallback
      end

    {tools, config[:catalog_tool_timeout_cap_ms]}
  end

  # Keep the legacy native fallback without restoring absent catalog grants.
  defp native_fallback(%Entry{}), do: %{}
  defp native_fallback(tools) when is_map(tools), do: Map.reject(tools, fn {_, tool} -> match?(%Entry{}, tool) end)
  defp native_fallback(tools) when is_list(tools), do: Enum.reject(tools, &match?(%Entry{}, &1))
  defp native_fallback(tool), do: tool
end
