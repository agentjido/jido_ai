defmodule Jido.AI.ToolInvocation do
  @moduledoc false

  alias Jido.AI.{Error, ToolAdapter}
  alias Jido.Action.Catalog.Entry
  alias Jido.Action.Tool, as: ActionTool
  alias Jido.Instruction

  @default_timeout 30_000
  @max_timer_ms 4_294_967_295

  @doc "Resolves tool policy from a path default and any explicit caller ceiling."
  @spec policy(ToolAdapter.tool() | nil, keyword()) :: map()
  def policy(tool, settings) do
    single_attempt? = ToolAdapter.single_attempt?(tool)
    {max_retries, backoff} = if single_attempt?, do: {0, 0}, else: retry_settings(settings)

    %{
      timeout_ms: effective_timeout(tool, settings),
      max_retries: max_retries,
      retry_backoff_ms: backoff,
      single_attempt?: single_attempt?
    }
  end

  @doc "Prepares an instruction from the selected tool and final arguments."
  @spec prepare(ToolAdapter.tool(), map(), map(), keyword()) ::
          {:ok, Instruction.t()} | {:error, term(), [term()]}
  def prepare(tool, params, context, opts) do
    context = clear_tool_entry_id(context)
    exec_opts = Keyword.drop(opts, [:timeout, :telemetry_metadata, :tools, :catalog_tool_timeout_cap_ms])

    with {:ok, context, exec_opts} <- prepare_options(tool, params, context, opts, exec_opts) do
      module = ToolAdapter.action_module(tool)

      {:ok,
       %Instruction{
         action: module,
         params: normalize_params(params, module.schema()),
         context: context,
         opts: exec_opts
       }}
    end
  end

  @doc false
  def normalize_params(params, schema) when is_map(params),
    do: ActionTool.convert_params_using_schema(params, schema)

  defp prepare_options(module, _params, context, opts, exec_opts) when is_atom(module) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    exec_opts = Keyword.put_new(exec_opts, :log_level, Jido.Observe.Config.action_log_level())
    exec_opts = if is_integer(timeout) and timeout > 0, do: Keyword.put(exec_opts, :timeout, timeout), else: exec_opts
    {:ok, context, exec_opts}
  end

  defp prepare_options(%Entry{name: name} = entry, params, context, opts, exec_opts) do
    cap = opts[:catalog_tool_timeout_cap_ms]

    with :ok <- validate_arguments(entry, params),
         :ok <- validate_cap(cap, name),
         {:ok, timeout} <- catalog_timeout(entry, opts[:timeout], cap, context) do
      # Use Turn's alias-level telemetry; Exec's diagnostics can identify the backing module.
      exec_opts =
        if ToolAdapter.single_attempt?(entry),
          do: Keyword.put(exec_opts, :max_retries, 0),
          else: Keyword.put_new(exec_opts, :max_retries, 0)

      exec_opts = Keyword.merge(exec_opts, timeout: timeout, log_level: :emergency, telemetry: :silent)
      {:ok, Map.put(context, :tool_entry_id, ToolAdapter.entry_id(entry)), exec_opts}
    end
  end

  defp validate_arguments(entry, params) when is_map(params) and not is_struct(params) do
    case ReqLLM.Schema.validate(params, ToolAdapter.parameter_schema(entry)) do
      {:ok, _} -> :ok
      {:error, _} -> invalid_tool_arguments(entry.name)
    end
  end

  defp validate_arguments(entry, _params), do: invalid_tool_arguments(entry.name)

  @doc false
  def invalid_tool_arguments(name), do: error(:validation, "Invalid arguments for tool '#{name}'", name)

  defp validate_cap(cap, name) do
    if valid_cap?(cap), do: :ok, else: error(:validation, "Invalid catalog tool timeout cap", name)
  end

  defp catalog_timeout(entry, caller_timeout, cap, context) do
    timeout =
      effective_timeout(entry,
        default_timeout_ms: @default_timeout,
        timeout_ms: caller_timeout,
        catalog_tool_timeout_cap_ms: cap
      )

    # Check the effective timer without replacing Exec's inherited deadline or shortening its retry options.
    case limit_to_deadline(timeout, context) do
      0 -> error(:timeout, "Tool execution deadline exceeded", entry.name)
      effective when effective <= @max_timer_ms -> {:ok, timeout}
      _too_large -> error(:validation, "Unsupported tool timeout", entry.name)
    end
  end

  defp effective_timeout(%Entry{} = entry, settings) do
    caller_timeout = positive_timeout(settings[:timeout_ms])
    cap = positive_timeout(settings[:catalog_tool_timeout_cap_ms])
    timeout = ToolAdapter.execution_timeout(entry) || caller_timeout || Keyword.fetch!(settings, :default_timeout_ms)
    min(timeout, min(caller_timeout || timeout, cap || timeout))
  end

  defp effective_timeout(_module, settings),
    do: Keyword.get_lazy(settings, :timeout_ms, fn -> Keyword.fetch!(settings, :default_timeout_ms) end)

  defp positive_timeout(value) when is_integer(value) and value > 0, do: value
  defp positive_timeout(_value), do: nil

  defp retry_settings(settings), do: {non_negative(settings[:max_retries]), non_negative(settings[:retry_backoff_ms])}

  defp non_negative(value) when is_integer(value) and value >= 0, do: value
  defp non_negative(_value), do: 0

  defp error(type, message, name), do: {:error, Error.error_envelope(type, message, %{tool_name: name}), []}

  @doc false
  def clear_tool_entry_id(context) when is_map(context) do
    context
    |> Map.drop([:tool_entry_id, "tool_entry_id"])
    |> clear_nested_entry_id(:tool_context)
    |> clear_nested_entry_id("tool_context")
  end

  defp clear_nested_entry_id(context, key) do
    case Map.fetch(context, key) do
      {:ok, tool_context} when is_map(tool_context) ->
        Map.put(context, key, Map.drop(tool_context, [:tool_entry_id, "tool_entry_id"]))

      _ ->
        context
    end
  end

  @doc false
  def with_deadline(context, budget) do
    deadline = System.monotonic_time(:millisecond) + budget

    case context do
      %{__jido_deadline_ms__: inherited} when is_integer(inherited) and inherited <= deadline -> context
      _ -> Map.put(context, :__jido_deadline_ms__, deadline)
    end
  end

  defp limit_to_deadline(timeout, %{__jido_deadline_ms__: deadline}) when is_integer(deadline),
    do: min(timeout, max(0, deadline - System.monotonic_time(:millisecond)))

  defp limit_to_deadline(timeout, _context), do: timeout

  @doc false
  def retry_fits_deadline?(backoff, context), do: limit_to_deadline(backoff + 1, context) > backoff

  @doc false
  def valid_timer?(ms), do: is_integer(ms) and ms >= 0 and ms <= @max_timer_ms

  @doc false
  def validate_timer!(ms, name) do
    if valid_timer?(ms), do: ms, else: raise(ArgumentError, "#{name} exceeds the supported timer range")
  end

  @doc false
  def restrict_retries({:error, %{type: _, message: _, details: _, retryable?: _} = error, effects}, true),
    do: {:error, Map.put(error, :retryable?, false), effects}

  def restrict_retries({:error, reason, effects}, true) do
    error =
      reason
      |> Error.normalize(:execution_error, "Tool execution failed")
      |> Map.put(:retryable?, false)

    {:error, error, effects}
  end

  def restrict_retries(result, _single_attempt?), do: result

  @doc false
  def catalog_timeout_cap!(cap) do
    if valid_cap?(cap),
      do: cap,
      else: raise(ArgumentError, "catalog_tool_timeout_cap_ms must be a positive integer or nil")
  end

  defp valid_cap?(cap), do: is_nil(cap) or (is_integer(cap) and cap > 0)
end
