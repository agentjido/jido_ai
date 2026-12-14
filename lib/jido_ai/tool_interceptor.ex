defmodule Jido.AI.ToolInterceptor do
  @moduledoc """
  Optional AI-agent callbacks for canonical tool-call interception.

  Tool-capable agent strategies invoke these hooks around one logical tool
  execution. Modules that do not export a hook use identity behavior.

  `before_tool_call/2` runs after the runtime resolves the action module and
  before argument validation, execution, and retries. It can change only the
  `:arguments` map. The tool call `:id`, `:name`, and `:action_module` are
  immutable.

  `after_tool_call/3` runs once after retries produce a final canonical result.
  It can change the result payload and effects. The runtime applies the active
  effect policy to the returned effects.

  Return `{:reject, reason}` from either hook to send a tool error to the
  model and continue the turn. Rejection does not trigger execution retries.
  Use a `Jido.AI.Error.error_envelope/4` with a message and details that are
  safe for the model. Do not include the rejected output in the reason.

  Hooks run in the strategy execution path. They must return quickly and must
  not depend on being called from the action process. A callback error, invalid
  return, exception, throw, or exit stops the current tool round with a
  structured interceptor error.

  These hooks apply to agent-managed tool execution. Direct calls through
  `Jido.AI.Turn`, `Jido.Exec`, or the standalone tool-calling actions do not
  invoke agent callbacks.
  """

  alias Jido.AI.{Effects, Error, Observe}

  @type tool_call :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:arguments) => map(),
          required(:action_module) => module()
        }

  @type tool_result :: {:ok, term(), [term()]} | {:error, term(), [term()]}

  @doc """
  Transforms a resolved tool call before argument validation and execution.

  The callback can change only `tool_call.arguments`. Return `{:reject, reason}`
  to skip this call, including its after hook. Other calls can still run.
  Return `{:error, reason}` or `{:interrupt, value}` to stop the round.
  """
  @callback before_tool_call(tool_call(), map()) ::
              {:ok, tool_call()} | {:reject, term()} | {:error, term()} | {:interrupt, term()}

  @doc """
  Transforms the final canonical result after tool retries finish.

  Return the transformed result inside `{:ok, result}`. Return `{:reject, reason}`
  to withhold the result and keep its permitted effects. The runtime does
  not repeat the action. Return `{:error, reason}` to stop the round.
  """
  @callback after_tool_call(tool_call(), tool_result(), map()) ::
              {:ok, tool_result()} | {:reject, term()} | {:error, term()}

  @optional_callbacks before_tool_call: 2, after_tool_call: 3

  @doc false
  @spec before_tool_call(module() | nil, map(), map()) ::
          {:ok, tool_call()} | {:reject, Error.error_envelope()} | {:error, term()} | {:interrupt, term()}
  def before_tool_call(agent_module, tool_call, context) when is_map(tool_call) and is_map(context) do
    with {:ok, original} <- normalize_tool_call(tool_call),
         {:ok, callback_result} <- invoke_before_callback(agent_module, original, context) do
      case callback_result do
        {:reject, reason} -> {:reject, rejection(reason, original, :before_tool_call, :skipped, context)}
        other -> normalize_before_result(other, original, agent_module)
      end
    end
  end

  def before_tool_call(_agent_module, tool_call, _context) do
    {:error, {:invalid_tool_call, tool_call}}
  end

  @doc false
  @spec after_tool_call(module() | nil, tool_call(), term(), map()) ::
          {:ok, tool_result()} | {:reject, tool_result()} | {:error, term()}
  def after_tool_call(agent_module, tool_call, result, context) when is_map(tool_call) and is_map(context) do
    with {:ok, normalized_call} <- normalize_tool_call(tool_call),
         normalized_result <- Effects.normalize_result(result),
         {:ok, callback_result} <-
           invoke_after_callback(agent_module, normalized_call, normalized_result, context) do
      case callback_result do
        {:reject, reason} ->
          {status, _, effects} = normalized_result
          error = rejection(reason, normalized_call, :after_tool_call, status, context)
          {:reject, filter_result({:error, error, effects}, context)}

        other ->
          normalize_after_result(other, agent_module, context)
      end
    end
  end

  def after_tool_call(agent_module, tool_call, _result, _context) do
    {:error, {:invalid_tool_call, agent_module, tool_call}}
  end

  defp exports_callback?(module, name, arity) when is_atom(module) and not is_nil(module) do
    Code.ensure_loaded?(module) and function_exported?(module, name, arity)
  end

  defp exports_callback?(_module, _name, _arity), do: false

  defp invoke_before_callback(agent_module, tool_call, context) do
    case exports_callback?(agent_module, :before_tool_call, 2) do
      true -> invoke_callback(agent_module, :before_tool_call, [tool_call, context])
      false -> {:ok, {:ok, tool_call}}
    end
  end

  defp invoke_after_callback(agent_module, tool_call, result, context) do
    case exports_callback?(agent_module, :after_tool_call, 3) do
      true -> invoke_callback(agent_module, :after_tool_call, [tool_call, result, context])
      false -> {:ok, {:ok, result}}
    end
  end

  defp invoke_callback(agent_module, callback, args) do
    {:ok, apply(agent_module, callback, args)}
  rescue
    error -> {:error, callback_exception(callback, agent_module, error)}
  catch
    kind, reason -> {:error, callback_catch(callback, agent_module, kind, reason)}
  end

  defp normalize_before_result({:ok, %{} = tool_call}, original, agent_module) do
    with {:ok, normalized} <- normalize_tool_call(tool_call),
         :ok <- preserve_identity(original, normalized, agent_module) do
      {:ok, normalized}
    end
  end

  defp normalize_before_result({:error, reason}, _original, agent_module) do
    {:error, {:tool_interceptor, :before_tool_call, agent_module, reason}}
  end

  defp normalize_before_result({:interrupt, value}, _original, _agent_module), do: {:interrupt, value}

  defp normalize_before_result(other, _original, agent_module) do
    {:error, {:invalid_tool_interceptor_result, :before_tool_call, agent_module, other}}
  end

  defp normalize_after_result({:ok, result}, agent_module, context) do
    case canonical_tool_result(result) do
      {:ok, normalized_result} ->
        {:ok, filter_result(normalized_result, context)}

      :error ->
        {:error, {:invalid_tool_interceptor_result, :after_tool_call, agent_module, {:ok, result}}}
    end
  end

  defp normalize_after_result({:error, reason}, agent_module, _context) do
    {:error, {:tool_interceptor, :after_tool_call, agent_module, reason}}
  end

  defp normalize_after_result(other, agent_module, _context) do
    {:error, {:invalid_tool_interceptor_result, :after_tool_call, agent_module, other}}
  end

  defp filter_result(result, context) do
    policy = Effects.policy_from_context(context, Effects.default_policy())
    {filtered, _stats} = Effects.filter_result(result, policy)
    filtered
  end

  defp rejection(reason, call, stage, status, context) do
    details = %{interceptor_stage: stage, execution_status: status}
    error = rejection_error(reason, details)

    metadata =
      context
      |> Map.take([:request_id, :run_id, :agent_id, :iteration, :strategy, :llm_call_id])
      |> Map.merge(details)
      |> Map.merge(%{
        tool_call_id: call.id,
        tool_name: call.name,
        operation: :tool_interceptor,
        error_type: error.type,
        termination_reason: :rejected
      })

    Observe.emit(context[:observability], Observe.tool(:rejected), %{}, metadata)
    error
  end

  # Error.normalize/4 can inspect arbitrary terms. Only an explicit error
  # envelope should carry application data into the model's context.
  defp rejection_error(%{} = reason, details) when not is_struct(reason) do
    type = Map.get(reason, :type, reason["type"])
    message = Map.get(reason, :message, reason["message"])
    fields = Map.get(reason, :details, Map.get(reason, "details", %{}))

    if (is_atom(type) or is_binary(type)) and type not in [nil, true, false] and
         is_binary(message) and is_map(fields) and not is_struct(fields) do
      # Atom and string keys encode to the same JSON field. Reserve both
      # spellings for the runtime so readers see exactly one outcome.
      fields = Map.drop(fields, ["interceptor_stage", "execution_status"])
      envelope = Map.take(reason, [:retryable?, :retryable, "retryable?", "retryable"])
      envelope = Map.merge(envelope, %{type: type, message: message, details: fields})
      Error.normalize(envelope, :tool_rejected, "Tool call rejected", details)
    else
      Error.error_envelope(:tool_rejected, "Tool call rejected", details)
    end
  end

  defp rejection_error(reason, details) when is_atom(reason),
    do: Error.normalize(reason, :tool_rejected, "Tool call rejected", details)

  defp rejection_error({type, _private}, details) when is_atom(type),
    do: Error.error_envelope(type, "Tool call rejected", details)

  defp rejection_error(_reason, details), do: Error.error_envelope(:tool_rejected, "Tool call rejected", details)

  defp canonical_tool_result({status, _payload, effects} = result)
       when status in [:ok, :error] and is_list(effects),
       do: {:ok, result}

  defp canonical_tool_result(_result), do: :error

  defp normalize_tool_call(%{} = tool_call) do
    id = Map.get(tool_call, :id, Map.get(tool_call, "id", Map.get(tool_call, :call_id, Map.get(tool_call, "call_id"))))

    name =
      Map.get(
        tool_call,
        :name,
        Map.get(tool_call, "name", Map.get(tool_call, :tool_name, Map.get(tool_call, "tool_name")))
      )

    arguments = Map.get(tool_call, :arguments, Map.get(tool_call, "arguments", %{})) || %{}
    action_module = Map.get(tool_call, :action_module, Map.get(tool_call, "action_module"))

    cond do
      not is_binary(id) -> {:error, {:invalid_tool_call_id, id}}
      not is_binary(name) -> {:error, {:invalid_tool_call_name, name}}
      not is_map(arguments) -> {:error, {:invalid_tool_call_arguments, arguments}}
      not is_atom(action_module) or is_nil(action_module) -> {:error, {:invalid_tool_call_action_module, action_module}}
      true -> {:ok, %{id: id, name: name, arguments: arguments, action_module: action_module}}
    end
  end

  defp preserve_identity(original, transformed, agent_module) do
    cond do
      transformed.id != original.id ->
        {:error, {:tool_interceptor_changed_id, agent_module, original.id, transformed.id}}

      transformed.name != original.name ->
        {:error, {:tool_interceptor_changed_name, agent_module, original.name, transformed.name}}

      transformed.action_module != original.action_module ->
        {:error,
         {:tool_interceptor_changed_action_module, agent_module, original.action_module, transformed.action_module}}

      true ->
        :ok
    end
  end

  defp callback_exception(callback, agent_module, error) do
    {:tool_interceptor_exception, callback, agent_module, %{type: error.__struct__, message: Exception.message(error)}}
  end

  defp callback_catch(callback, agent_module, kind, reason) do
    {:tool_interceptor_catch, callback, agent_module, %{kind: kind, reason: inspect(reason)}}
  end
end
