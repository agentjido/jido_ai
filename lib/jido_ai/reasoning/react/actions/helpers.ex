defmodule Jido.AI.Reasoning.ReAct.Actions.Helpers do
  @moduledoc false

  alias Jido.AI.Reasoning.ReAct.Config
  alias Jido.AI.Reasoning.ReAct.ToolSelection

  @doc """
  Builds runtime ReAct configuration from action params and execution context.
  """
  @spec build_config(map(), map()) :: Config.t()
  def build_config(params, context) do
    {tools, restrict_tools?} = resolve_tools!(params, context)

    opts = %{
      model: params[:model] || context[:model] || :fast,
      system_prompt: params[:system_prompt],
      tools: tools,
      restrict_tools?: restrict_tools?,
      request_transformer:
        params[:request_transformer] || context[:request_transformer] ||
          get_in(context, [:plugin_state, :tool_calling, :request_transformer]),
      max_iterations: params[:max_iterations],
      max_tokens: params[:max_tokens],
      temperature: params[:temperature],
      llm_opts: params[:llm_opts],
      llm_timeout_ms: params[:llm_timeout_ms] || params[:timeout_ms],
      req_http_options: params[:req_http_options],
      stream_timeout_ms: Map.get(params, :stream_timeout_ms, Map.get(params, :stream_receive_timeout_ms)),
      tool_heartbeat_ms: params[:tool_heartbeat_ms],
      tool_timeout_ms: params[:tool_timeout_ms],
      catalog_tool_timeout_cap_ms: context[:catalog_tool_timeout_cap_ms],
      tool_max_retries: params[:tool_max_retries],
      tool_retry_backoff_ms: params[:tool_retry_backoff_ms],
      tool_concurrency: params[:tool_concurrency],
      emit_signals?: params[:emit_signals?],
      emit_telemetry?: params[:emit_telemetry?],
      redact_tool_args?: params[:redact_tool_args?],
      capture_deltas?: params[:capture_deltas?],
      capture_thinking?: params[:capture_thinking?],
      capture_messages?: params[:capture_messages?],
      token_secret: params[:token_secret] || context[:react_token_secret],
      token_ttl_ms: params[:token_ttl_ms],
      token_compress?: params[:token_compress?]
    }

    Config.new(opts)
  end

  @doc """
  Builds runner options (ids, task supervisor, runtime context) for ReAct actions.
  """
  @spec build_runner_opts(map(), map()) :: keyword()
  def build_runner_opts(params, context) do
    opts =
      []
      |> maybe_put(:request_id, params[:request_id])
      |> maybe_put(:run_id, params[:run_id])
      |> maybe_put(:task_supervisor, resolve_task_supervisor(params, context))

    runtime_context = Map.merge(context, params[:runtime_context] || %{})

    Keyword.put(opts, :context, runtime_context)
  end

  @doc """
  Resolves a task supervisor from params or nested context sources.
  """
  @spec resolve_task_supervisor(map(), map()) :: pid() | atom() | nil
  def resolve_task_supervisor(params, context) do
    params[:task_supervisor] || context_task_supervisor(context)
  end

  defp context_task_supervisor(%Jido.AgentServer.State{agent: %{state: state}}),
    do: context_task_supervisor(state)

  defp context_task_supervisor(%Jido.Agent{state: state}), do: context_task_supervisor(state)

  defp context_task_supervisor(context) when is_map(context) do
    context[:task_supervisor] ||
      get_in(context, [:__task_supervisor_skill__, :supervisor]) ||
      get_in(context, [:state, :__task_supervisor_skill__, :supervisor]) ||
      get_in(context, [:agent, :state, :__task_supervisor_skill__, :supervisor])
  end

  defp context_task_supervisor(_), do: nil

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp resolve_tools!(params, context) do
    base_tools =
      context[:tools] || get_in(context, [:plugin_state, :tool_calling, :tools]) || %{}

    override_tools = params[:tools]

    allowed_tools =
      Enum.find(
        [
          params[:allowed_tools],
          context[:allowed_tools],
          get_in(context, [:plugin_state, :tool_calling, :allowed_tools])
        ],
        &(not is_nil(&1))
      )

    case ToolSelection.resolve(normalize_base_tools!(base_tools), override_tools, allowed_tools) do
      {:ok, tools} ->
        {tools, not is_nil(allowed_tools) or not is_nil(override_tools)}

      {:error, :invalid_tools} ->
        raise ArgumentError, "invalid ReAct tools: expected a tool map, module, or list of action modules"

      {:error, :invalid_allowed_tools} ->
        raise ArgumentError, "invalid ReAct allowed_tools: expected a list of tool names"

      {:error, {:unknown_allowed_tools, unknown}} ->
        raise ArgumentError, "unknown ReAct allowed_tools: #{Enum.join(unknown, ", ")}"

      {:error, reason} ->
        raise ArgumentError, "invalid ReAct tool registry: #{inspect(reason)}"
    end
  end

  defp normalize_base_tools!(base_tools) do
    case ToolSelection.normalize_input(base_tools) do
      {:ok, tools} ->
        tools

      {:error, _reason} ->
        raise ArgumentError, "invalid ReAct tools: expected a tool map, module, or list of action modules"
    end
  end
end
