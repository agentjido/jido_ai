defmodule Jido.AI.Actions.ToolCalling.ExecuteTool do
  @moduledoc """
  A Jido.Action for direct tool execution without LLM involvement.

  This action executes a registered Action by name with the given parameters.
  It uses `Jido.AI.Turn` tool execution to keep result formatting consistent.

  ## Parameters

  * `tool_name` (required) - The name of the tool to execute
  * `params` (optional) - Parameters to pass to the tool (default: `%{}`)
  * `timeout` (optional) - Execution timeout in milliseconds (default: `30000`)

  ## Examples

      # Execute calculator tool
      {:ok, result} = Jido.Exec.run(Jido.AI.Actions.ToolCalling.ExecuteTool, %{
        tool_name: "calculator",
        params: %{"operation" => "add", "a" => 5, "b" => 3}
      })

      # Execute with timeout
      {:ok, result} = Jido.Exec.run(Jido.AI.Actions.ToolCalling.ExecuteTool, %{
        tool_name: "search",
        params: %{"query" => "Elixir programming"},
        timeout: 5000
      })
  """

  use Jido.Action,
    name: "tool_calling_execute_tool",
    description: "Execute a tool by name with parameters",
    category: "ai",
    tags: ["tool-calling", "execution", "tools"],
    vsn: "1.0.0",
    schema:
      Zoi.object(%{
        tool_name: Zoi.string(description: "The name of the tool to execute"),
        params:
          Zoi.map(description: "Parameters to pass to the tool")
          |> Zoi.default(%{})
          |> Zoi.optional(),
        timeout:
          Zoi.integer(description: "Execution timeout in milliseconds")
          |> Zoi.default(30_000)
          |> Zoi.optional()
      })

  alias Jido.AI.{ToolAdapter, ToolRegistry, Turn}

  @doc """
  Executes the tool by name.
  """
  @impl Jido.Action
  def run(params, context) do
    context = normalize_context(context)
    tool_name = params[:tool_name]
    tool_params = params[:params] || %{}
    timeout = params[:timeout]
    timeout = if is_integer(timeout) and timeout > 0, do: timeout, else: 30_000

    with :ok <- validate_tool_name(tool_name),
         :ok <- validate_tool_params(tool_params),
         {:ok, result} <- execute_tool(tool_name, tool_params, timeout, context) do
      {:ok,
       %{
         tool_name: tool_name,
         result: result,
         status: :success
       }}
    end
  end

  # Private Functions

  defp validate_tool_name(nil), do: {:error, :tool_name_required}
  defp validate_tool_name(""), do: {:error, :tool_name_required}
  defp validate_tool_name(name) when is_binary(name), do: :ok
  defp validate_tool_name(_), do: {:error, :invalid_tool_name}

  defp validate_tool_params(params) when is_map(params), do: :ok
  defp validate_tool_params(_), do: {:error, :invalid_params_format}

  defp execute_tool(tool_name, params, timeout, context) do
    with {:ok, tools} <- ToolRegistry.new(resolve_tools_input(context)) do
      call_id = "direct_tool_exec"
      context = Map.put(context, :tool_call_id, call_id)
      opts = [timeout: timeout, telemetry_metadata: %{call_id: call_id, tool_call_id: call_id}]

      case ToolRegistry.fetch(tools, tool_name) do
        {:ok, tool} ->
          result =
            if is_struct(params) and ToolAdapter.entry_id(tool) do
              Turn.invalid_tool_arguments(tool_name)
            else
              Turn.execute_tool(tool_name, tool, params, context, opts)
            end

          format_execution_result(result, ToolAdapter.single_attempt?(tool))

        :error ->
          tool_name
          |> Turn.execute(params, context, opts)
          |> format_execution_result(false)
      end
    end
  end

  defp format_execution_result({:ok, result, _effects}, _single_attempt?), do: {:ok, format_result(result)}

  defp format_execution_result({:error, reason, _effects}, true) do
    # Exec's ExecutionFailureError uses details.retry on both supported
    # pins. The AI envelope's retryable? flag alone does not stop Exec.
    {:error, Jido.Action.Error.execution_error(reason.message, %{retry: false, tool_error: reason})}
  end

  defp format_execution_result({:error, _, _} = result, false), do: {:error, Turn.format_tool_result_content(result)}

  defp resolve_tools_input(context) do
    first_present([
      context[:tools],
      get_in(context, [:tool_calling, :tools]),
      get_in(context, [:chat, :tools]),
      get_in(context, [:state, :tool_calling, :tools]),
      get_in(context, [:state, :chat, :tools]),
      get_in(context, [:agent, :state, :tool_calling, :tools]),
      get_in(context, [:agent, :state, :chat, :tools]),
      get_in(context, [:plugin_state, :tool_calling, :tools]),
      get_in(context, [:plugin_state, :chat, :tools]),
      %{}
    ])
  end

  defp first_present(values), do: Enum.find(values, &(not is_nil(&1)))
  defp normalize_context(context) when is_map(context), do: context
  defp normalize_context(_), do: %{}

  defp format_result(result) when is_binary(result), do: %{text: result}
  defp format_result(result) when is_map(result), do: result
  defp format_result(result) when is_list(result), do: %{items: result}
  defp format_result(result), do: %{value: result}
end
