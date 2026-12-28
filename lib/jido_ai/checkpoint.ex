defmodule Jido.AI.Checkpoint do
  @moduledoc """
  Removes process-local values from `Jido.AI.Agent` checkpoints.

  Request stream sinks and ReAct worker processes cannot survive a restore.
  Active streamed requests are stored as failed with
  `error: :stream_interrupted`, and the ReAct strategy is restored as idle.
  """

  alias Jido.AI.Request
  alias Jido.AI.ToolRegistry

  @strategy_key :__strategy__

  @strategy_handle_resets %{
    react_worker_pid: nil,
    react_worker_status: :missing,
    pending_worker_start: nil,
    pending_input_server: nil
  }

  @interrupted_run_resets %{
    status: :idle,
    iteration: 0,
    run_context: nil,
    pending_tool_calls: [],
    tool_results: [],
    final_answer: nil,
    result: nil,
    current_llm_call_id: nil,
    termination_reason: nil,
    run_tool_context: %{},
    run_req_http_options: [],
    run_llm_opts: [],
    active_request_id: nil,
    pending_input_server: nil,
    last_pending_input_control: nil,
    cancel_reason: nil,
    usage: %{},
    started_at: nil,
    streaming_text: "",
    streaming_thinking: "",
    thinking_trace: [],
    checkpoint_token: nil,
    react_worker_pid: nil,
    react_worker_status: :missing,
    pending_worker_start: nil
  }

  @doc false
  @spec sanitize_state(map()) :: map()
  def sanitize_state(state) when is_map(state) do
    state
    |> Request.sanitize_requests()
    |> update_strategy(&sanitize_strategy/1)
    |> strip_context_tool_slots()
  end

  def sanitize_state(state), do: state

  @doc false
  @spec rehydrate_state(map()) :: map()
  def rehydrate_state(state), do: sanitize_state(state)

  @doc false
  def without_catalog_tools(state) when is_map(state) do
    state
    |> update_strategy(&strip_catalog_tool_config/1)
    |> strip_context_tool_slots()
  end

  defp strip_context_tool_slots(state) do
    state
    |> update_existing_map(:chat, &strip_tool_slot/1)
    |> update_existing_map(:tool_calling, &strip_tool_slot/1)
    |> update_existing_map(:plugin_state, fn plugin_state ->
      plugin_state
      |> update_existing_map(:chat, &strip_tool_slot/1)
      |> update_existing_map(:tool_calling, &strip_tool_slot/1)
    end)
    |> strip_tool_slot()
  end

  defp update_existing_map(state, key, update) do
    case Map.fetch(state, key) do
      {:ok, value} when is_map(value) -> Map.put(state, key, update.(value))
      _ -> state
    end
  end

  defp strip_tool_slot(%{tools: %Jido.Action.Catalog.Entry{}} = state) do
    state |> Map.put(:tools, %{}) |> Map.drop([:available_tools])
  end

  defp strip_tool_slot(%{tools: tools} = state) when is_list(tools) do
    {entries, native} = Enum.split_with(tools, &match?(%Jido.Action.Catalog.Entry{}, &1))
    project_tool_slot(state, native, Enum.map(entries, & &1.name))
  end

  defp strip_tool_slot(%{tools: tools} = state) when is_map(tools) and not is_struct(tools) do
    {entries, native} = Map.split_with(tools, fn {_name, tool} -> match?(%Jido.Action.Catalog.Entry{}, tool) end)
    project_tool_slot(state, native, Map.keys(entries))
  end

  defp strip_tool_slot(state), do: state

  defp project_tool_slot(state, _native, []), do: state

  defp project_tool_slot(state, native, removed_names) do
    state = Map.put(state, :tools, native)

    case Map.fetch(state, :available_tools) do
      {:ok, names} when is_list(names) -> Map.put(state, :available_tools, names -- removed_names)
      _ -> state
    end
  end

  defp update_strategy(state, fun) do
    case Map.get(state, @strategy_key) do
      strategy when is_map(strategy) -> Map.put(state, @strategy_key, fun.(strategy))
      _other -> state
    end
  end

  defp sanitize_strategy(strategy) do
    strategy
    |> reset_interrupted_run()
    |> reset_react_handles()
    |> rebuild_tool_config()
  end

  defp reset_interrupted_run(strategy) do
    if react_run_active?(strategy), do: Map.merge(strategy, @interrupted_run_resets), else: strategy
  end

  defp react_run_active?(strategy) do
    react_strategy_state?(strategy) and
      (is_binary(Map.get(strategy, :active_request_id)) or
         Map.get(strategy, :status) in [:awaiting_llm, :awaiting_tool] or
         Map.get(strategy, :react_worker_status) in [:starting, :running])
  end

  defp reset_react_handles(strategy) do
    if react_strategy_state?(strategy), do: Map.merge(strategy, @strategy_handle_resets), else: strategy
  end

  defp react_strategy_state?(strategy) do
    Map.has_key?(strategy, :react_worker_pid) or Map.has_key?(strategy, :react_worker_status)
  end

  defp strip_catalog_tool_config(%{config: config} = strategy) when is_map(config) do
    if config |> ToolRegistry.from_config() |> ToolRegistry.catalog_tools?(),
      do: rebuild_tool_config(strategy),
      else: strategy
  end

  defp strip_catalog_tool_config(strategy), do: strategy

  defp rebuild_tool_config(%{config: %{tools: tools} = config} = strategy) when is_list(tools) do
    native = config |> ToolRegistry.from_config() |> Map.filter(fn {_name, tool} -> is_atom(tool) end)
    config = Map.merge(config, ToolRegistry.project(native, ToolRegistry.ordered_names(config)))
    %{strategy | config: config}
  end

  defp rebuild_tool_config(strategy), do: strategy
end
