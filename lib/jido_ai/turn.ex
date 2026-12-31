defmodule Jido.AI.Turn do
  @moduledoc """
  Canonical representation of a single LLM turn.

  A turn captures the normalized response shape consumed by strategies and
  directives:

  - Response classification (`:tool_calls` or `:final_answer`)
  - Ordered multimodal content, extracted text, and optional thinking content
  - Normalized tool calls
  - Usage/model metadata
  - Optional executed tool results
  """

  alias Jido.AI.{Effects, Error, Observe, ToolAdapter, ToolInvocation, ToolRegistry, Usage}
  alias Jido.Action.Error.TimeoutError
  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolResult

  require Logger

  @behaviour Jido.Exec.ContextPropagator
  @validation_guard_key {__MODULE__, :validation_guard}
  @validation_cancel_check_ms 50
  @validating 0
  @handed_off 1
  @expired 2

  @type response_type :: :tool_calls | :final_answer
  @type tools_map :: ToolRegistry.t()
  @type execute_opts :: [
          timeout: pos_integer() | nil,
          tools: ToolRegistry.input(),
          telemetry_metadata: map(),
          catalog_tool_timeout_cap_ms: pos_integer() | nil,
          max_retries: non_neg_integer(),
          log_level: Logger.level()
        ]
  @type execute_result :: {:ok, term(), [term()]} | {:error, term(), [term()]}
  @type run_opts :: [
          timeout: pos_integer() | nil,
          tools: ToolRegistry.input(),
          catalog_tool_timeout_cap_ms: pos_integer() | nil
        ]

  @type tool_result_content :: String.t() | [ContentPart.t()]

  @type tool_result :: %{
          id: String.t(),
          name: String.t(),
          content: tool_result_content(),
          raw_result: execute_result()
        }

  @type t :: %__MODULE__{
          type: response_type(),
          text: String.t(),
          content_parts: [ContentPart.t()],
          thinking_content: String.t() | nil,
          reasoning_details: list() | nil,
          tool_calls: list(term()),
          usage: map() | nil,
          model: String.t() | nil,
          finish_reason: atom() | nil,
          message_metadata: map(),
          tool_results: list(tool_result())
        }

  defstruct type: :final_answer,
            text: "",
            content_parts: [],
            thinking_content: nil,
            reasoning_details: nil,
            tool_calls: [],
            usage: nil,
            model: nil,
            finish_reason: nil,
            message_metadata: %{},
            tool_results: []

  @doc """
  Builds a turn from a ReqLLM response.

  Options:

  - `:model` - Override model from the response payload
  """
  @spec from_response(map() | ReqLLM.Response.t() | t(), keyword()) :: t()
  def from_response(response, opts \\ [])

  def from_response(%__MODULE__{} = turn, opts) do
    case Keyword.fetch(opts, :model) do
      {:ok, model} -> %{turn | model: model}
      :error -> turn
    end
  end

  def from_response(%ReqLLM.Response{} = response, opts) do
    classified = ReqLLM.Response.classify(response)
    message = response.message || %{}

    %__MODULE__{
      type: normalize_type(classified.type),
      text: normalize_text(classified.text),
      content_parts: normalize_content_parts(Map.get(message, :content)),
      thinking_content: normalize_optional_string(classified.thinking),
      reasoning_details: normalize_reasoning_details(Map.get(message, :reasoning_details)),
      tool_calls: preserve_argument_errors(classified.tool_calls, ReqLLM.Response.tool_calls(response)),
      usage: normalize_usage(ReqLLM.Response.usage(response)),
      model: Keyword.get(opts, :model, response.model),
      finish_reason: normalize_finish_reason(classified.finish_reason),
      message_metadata: normalize_metadata(Map.get(message, :metadata)),
      tool_results: []
    }
  end

  def from_response(%{} = response, opts) do
    message = get_field(response, :message, %{}) || %{}
    content = get_field(message, :content)
    tool_calls = message |> get_field(:tool_calls, []) |> normalize_tool_calls()
    finish_reason = response |> get_field(:finish_reason) |> normalize_finish_reason()

    %__MODULE__{
      type: classify_type(tool_calls, finish_reason),
      text: extract_from_content(content),
      content_parts: normalize_content_parts(content),
      thinking_content: extract_thinking_content(content),
      reasoning_details: normalize_reasoning_details(get_field(message, :reasoning_details)),
      tool_calls: tool_calls,
      usage: normalize_usage(get_field(response, :usage)),
      model: Keyword.get(opts, :model, get_field(response, :model)),
      finish_reason: finish_reason,
      message_metadata: normalize_metadata(get_field(message, :metadata)),
      tool_results: []
    }
  end

  @doc """
  Builds a turn from a map that is already in classified result shape.
  """
  @spec from_result_map(map() | t()) :: t()
  def from_result_map(%__MODULE__{} = turn), do: turn

  def from_result_map(%{} = map) do
    %__MODULE__{
      type: normalize_type(get_field(map, :type, :final_answer)),
      text: normalize_text(get_field(map, :text, "")),
      content_parts: map |> get_field(:content_parts, []) |> normalize_content_parts(),
      thinking_content: normalize_optional_string(get_field(map, :thinking_content)),
      reasoning_details: normalize_reasoning_details(get_field(map, :reasoning_details)),
      tool_calls: map |> get_field(:tool_calls, []) |> normalize_tool_calls(),
      usage: normalize_usage(get_field(map, :usage)),
      model: normalize_optional_string(get_field(map, :model)),
      finish_reason: normalize_finish_reason(get_field(map, :finish_reason)),
      message_metadata: normalize_metadata(get_field(map, :message_metadata)),
      tool_results: map |> get_field(:tool_results, []) |> normalize_tool_results()
    }
  end

  @doc """
  Returns true when the turn requests tool execution.
  """
  @spec needs_tools?(t()) :: boolean()
  def needs_tools?(%__MODULE__{type: :tool_calls}), do: true
  def needs_tools?(%__MODULE__{tool_calls: [_ | _]}), do: true
  def needs_tools?(%__MODULE__{}), do: false

  @doc """
  Projects the turn into an assistant message compatible with ReqLLM context.
  """
  @spec assistant_message(t()) :: ReqLLM.Message.t()
  def assistant_message(%__MODULE__{} = turn) do
    [metadata: turn.message_metadata]
    |> maybe_put_keyword(:tool_calls, assistant_tool_calls(turn))
    |> then(&Context.assistant(assistant_content(turn), &1))
    |> maybe_add(:reasoning_details, turn.reasoning_details)
  end

  @doc """
  Returns the ordered visible content for assistant-message projection.
  """
  @spec assistant_content(t()) :: String.t() | [ContentPart.t()]
  def assistant_content(%__MODULE__{} = turn) do
    content_parts = visible_content_parts(turn.content_parts)

    if multimodal?(content_parts), do: content_parts, else: turn.text
  end

  @doc """
  Returns generated image content parts in response order.
  """
  @spec images(t()) :: [ContentPart.t()]
  def images(%__MODULE__{content_parts: content_parts}) do
    Enum.filter(content_parts, &match?(%ContentPart{type: type} when type in [:image, :image_url], &1))
  end

  @doc """
  Returns text for text-only turns or ordered content parts for multimodal turns.
  """
  @spec result(t()) :: String.t() | [ContentPart.t()]
  def result(%__MODULE__{} = turn) do
    content_parts = visible_content_parts(turn.content_parts)

    if multimodal?(content_parts), do: content_parts, else: turn.text
  end

  @doc false
  @spec stream_content_part(term()) :: {:ok, ContentPart.t()} | :error
  def stream_content_part(%{
        __struct__: ReqLLM.StreamChunk,
        type: :content_part,
        content_part: %ContentPart{} = content_part
      }),
      do: {:ok, content_part}

  def stream_content_part(_chunk), do: :error

  @doc false
  @spec content_parts_from_chunks(Enumerable.t()) :: [ContentPart.t()]
  def content_parts_from_chunks(chunks) do
    chunks
    |> Enum.reduce([], &prepend_stream_content/2)
    |> Enum.reverse()
  end

  @doc """
  Returns a copy of the turn with normalized tool results attached.
  """
  @spec with_tool_results(t(), [map()]) :: t()
  def with_tool_results(%__MODULE__{} = turn, tool_results) when is_list(tool_results) do
    %{turn | tool_results: normalize_tool_results(tool_results)}
  end

  @doc """
  Builds a tools map from action modules.
  """
  @spec build_tools_map(module() | [module()]) :: %{String.t() => module()}
  def build_tools_map(module) when is_atom(module), do: ToolAdapter.to_action_map(module)
  def build_tools_map(modules) when is_list(modules), do: ToolAdapter.to_action_map(modules)

  @doc """
  Executes a tool by name using a tools map and returns raw action output.
  """
  @spec execute(String.t(), map(), map(), execute_opts()) :: execute_result()
  def execute(tool_name, params, context, opts \\ []) when is_binary(tool_name) do
    with {:ok, tools} <- ToolRegistry.new(Keyword.get(opts, :tools)) do
      execute_named(ToolRegistry.fetch(tools, tool_name), tool_name, params, context, opts)
    else
      {:error, _} -> {:error, Error.error_envelope(:validation, "Invalid tool registry"), []}
    end
  end

  @doc """
  Executes an action module directly without registry lookup.
  """
  @spec execute_module(module(), map(), map(), execute_opts()) :: execute_result()
  def execute_module(module, params, context, opts \\ []) when is_atom(module) do
    execute_tool(module.name(), module, params, context, opts)
  end

  @doc false
  @spec execute_tool(String.t(), ToolAdapter.tool(), map(), map(), execute_opts()) :: execute_result()
  def execute_tool(name, tool, params, context, opts) do
    execute_named({:ok, tool}, name, params, context, opts)
  end

  @doc false
  def guard_validation(supervisor, timeout, execute, active? \\ fn -> true end) do
    phase = :atomics.new(1, [])
    deadline = System.monotonic_time(:millisecond) + timeout
    propagators = Jido.Exec.Propagation.context_propagators()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Process.put(@validation_guard_key, {phase, deadline, active?})
        execute.(context_propagators: propagators ++ [__MODULE__])
      end)

    case await_validation(task, phase, deadline, active?) do
      {:exit, _} = result ->
        if :atomics.get(phase, 1) == @expired, do: nil, else: result

      result ->
        result
    end
  end

  # A blocked validator cannot observe cancellation itself. Check only while
  # validation owns the task. The atomic handoff protects a concurrent dispatch.
  defp await_validation(task, phase, deadline, active?) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      :atomics.get(phase, 1) == @handed_off ->
        Task.yield(task, :infinity)

      remaining <= 0 or not active?.() ->
        finish_validation_guard(task, phase)

      true ->
        Task.yield(task, min(remaining, @validation_cancel_check_ms)) ||
          await_validation(task, phase, deadline, active?)
    end
  end

  defp finish_validation_guard(task, phase) do
    case :atomics.compare_exchange(phase, 1, @validating, @expired) do
      :ok -> Task.shutdown(task, :brutal_kill)
      @handed_off -> Task.yield(task, :infinity)
      @expired -> nil
    end
  end

  @doc false
  @impl true
  def capture do
    # Exec captures context after compiled validation and before it starts a
    # callback task. Once handed off, only Exec may time out and reap that task.
    with {phase, deadline, active?} <- Process.delete(@validation_guard_key) do
      cond do
        System.monotonic_time(:millisecond) >= deadline ->
          :atomics.put(phase, 1, @expired)
          Process.exit(self(), :kill)

        not active?.() or :atomics.compare_exchange(phase, 1, @validating, @handed_off) == @expired ->
          Process.exit(self(), :kill)

        true ->
          :ok
      end
    end

    nil
  end

  @doc false
  @impl true
  def attach(_), do: nil

  @doc false
  @impl true
  def detach(_), do: :ok

  defp execute_named(lookup, tool_name, params, context, opts) do
    context = normalize_context(context)
    telemetry_context = telemetry_context(context, opts)
    start_time = System.monotonic_time()

    start_execute_telemetry(tool_name, params, telemetry_context)

    result =
      case lookup do
        {:ok, tool} ->
          execute_internal(tool, tool_name, params, context, opts)

        :error ->
          {:error, Error.error_envelope(:not_found, "Tool not found: #{tool_name}", %{tool_name: tool_name}), []}
      end

    finalize_execute_telemetry(tool_name, result, start_time, telemetry_context)
    result
  end

  @doc """
  Normalizes parameters from LLM format to schema-compliant format.
  """
  @spec normalize_params(map(), keyword() | struct()) :: map()
  defdelegate normalize_params(params, schema), to: ToolInvocation

  @doc """
  Extracts text content from an LLM response or content value.

  This supports the canonical response/content normalization shapes used
  across actions and strategy flows.
  """
  @spec extract_text(term()) :: String.t()
  def extract_text(content) when is_binary(content), do: content
  def extract_text(nil), do: ""
  def extract_text(%{message: %{content: content}}), do: extract_from_content(content)
  def extract_text(%{choices: [%{message: %{content: content}} | _]}), do: extract_from_content(content)

  def extract_text(%{} = map) do
    cond do
      content = get_in(map, [:message, :content]) ->
        extract_from_content(content)

      content = get_in(map, [:choices, Access.at(0), :message, :content]) ->
        extract_from_content(content)

      content = Map.get(map, :content) ->
        extract_from_content(content)

      true ->
        ""
    end
  end

  def extract_text(content) when is_list(content) do
    if iodata_content?(content) do
      IO.iodata_to_binary(content)
    else
      extract_from_content(content)
    end
  end

  def extract_text(_), do: ""

  @doc """
  Extracts text from a content value (not wrapped in response structure).
  """
  @spec extract_from_content(term()) :: String.t()
  def extract_from_content(nil), do: ""
  def extract_from_content(content) when is_binary(content), do: content

  def extract_from_content(content) when is_list(content) do
    if iodata_content?(content) do
      IO.iodata_to_binary(content)
    else
      content
      |> Enum.filter(&text_content_block?/1)
      |> Enum.map_join("\n", fn
        %{text: text} when is_binary(text) -> text
        _ -> ""
      end)
    end
  end

  def extract_from_content(_), do: ""

  @doc """
  Executes all requested tools for the turn and returns the updated turn.
  """
  @spec run_tools(t(), map(), run_opts()) :: {:ok, t()} | {:error, term()}
  def run_tools(turn, context, opts \\ [])

  def run_tools(%__MODULE__{type: :tool_calls} = turn, context, opts) do
    with {:ok, tool_results} <- run_tool_calls(turn.tool_calls, context, opts) do
      {:ok, with_tool_results(turn, tool_results)}
    end
  end

  def run_tools(%__MODULE__{tool_calls: tool_calls} = turn, context, opts)
      when is_list(tool_calls) and tool_calls != [] do
    with {:ok, tool_results} <- run_tool_calls(tool_calls, context, opts) do
      {:ok, with_tool_results(turn, tool_results)}
    end
  end

  def run_tools(%__MODULE__{} = turn, _context, _opts), do: {:ok, turn}

  @doc """
  Executes normalized tool calls and returns normalized tool results.

  Each non-empty native call ID is passed to the Action as `context[:tool_call_id]`,
  overriding a caller-supplied value for that invocation only. Other context fields
  are preserved. Calls without an ID leave the context unchanged; no ID is generated.
  Direct `execute/4` and `execute_module/4` calls do not infer identity from telemetry metadata.
  """
  @spec run_tool_calls([term()], map(), run_opts()) :: {:ok, [tool_result()]} | {:error, term()}
  def run_tool_calls(tool_calls, context, opts \\ []) when is_list(tool_calls) do
    with {:ok, tools} <- resolve_tools(context, opts) do
      timeout = normalize_timeout(Keyword.get(opts, :timeout))
      exec_opts = opts |> Keyword.take([:catalog_tool_timeout_cap_ms]) |> maybe_add_timeout(timeout)
      {:ok, Enum.map(tool_calls, &run_single_tool(&1, context, tools, exec_opts))}
    end
  end

  @doc """
  Projects tool results into `role: :tool` messages.
  """
  @spec tool_messages(t() | [map()]) :: [ReqLLM.Message.t()]
  def tool_messages(%__MODULE__{tool_results: tool_results}), do: tool_messages(tool_results)

  def tool_messages(tool_results) when is_list(tool_results) do
    tool_results
    |> normalize_tool_results()
    |> Enum.map(fn result ->
      Context.tool_result(result.id, result.name, result.content)
    end)
  end

  @doc """
  Formats a raw tool execution result into tool message content.
  """
  @spec format_tool_result_content(execute_result() | {:ok, term()} | {:error, term()}) :: tool_result_content()
  def format_tool_result_content({:ok, result, _effects}), do: format_tool_result_content({:ok, result})
  def format_tool_result_content({:error, error, _effects}), do: format_tool_result_content({:error, error})

  def format_tool_result_content({:ok, %ToolResult{} = result}) do
    parts = normalize_content_parts(result.content)
    payload = build_tool_result_payload(result.output, json_safe_content_parts(parts), result.metadata)
    encode_tool_result_envelope(%{ok: true, result: payload}, parts)
  end

  def format_tool_result_content({:ok, result}) when is_binary(result),
    do: encode_tool_result_envelope(%{ok: true, result: result})

  def format_tool_result_content({:ok, result}) when is_list(result) do
    if content_parts_list?(result) do
      parts = normalize_content_parts(result)

      payload =
        case json_safe_content_parts(parts) do
          nil -> nil
          safe_parts -> %{content: serialize_content_parts(safe_parts)}
        end

      encode_tool_result_envelope(%{ok: true, result: payload}, parts)
    else
      encode_tool_result_envelope(%{ok: true, result: result})
    end
  end

  def format_tool_result_content({:ok, result}) when is_map(result) do
    case extract_content_parts_result(result) do
      {:ok, output, parts} ->
        # Only include text-safe content parts in the JSON payload.
        # File/binary content parts (e.g., PDFs) cannot be JSON-encoded
        # and are already sent as separate content blocks via `parts`.
        json_payload = build_tool_result_payload(output, json_safe_content_parts(parts))
        encode_tool_result_envelope(%{ok: true, result: json_payload}, parts)

      :error ->
        encode_tool_result_envelope(%{ok: true, result: result})
    end
  end

  def format_tool_result_content({:ok, result}), do: encode_tool_result_envelope(%{ok: true, result: result})

  def format_tool_result_content({:error, error}) do
    encode_tool_result_envelope(%{
      ok: false,
      error: Error.normalize(error, :execution_error, "Tool execution failed")
    })
  end

  def format_tool_result_content(other) do
    encode_tool_result_envelope(%{
      ok: false,
      error: Error.error_envelope(:invalid_result, "Invalid tool result envelope", %{result: inspect(other)})
    })
  end

  @doc """
  Converts a turn to a plain result map for public action/plugin outputs.
  """
  @spec to_result_map(t()) :: map()
  def to_result_map(%__MODULE__{} = turn) do
    %{
      type: turn.type,
      text: turn.text,
      content_parts: turn.content_parts,
      thinking_content: turn.thinking_content,
      tool_calls: turn.tool_calls,
      usage: turn.usage,
      model: turn.model,
      finish_reason: turn.finish_reason
    }
  end

  defp classify_type(tool_calls, :tool_calls) when is_list(tool_calls), do: :tool_calls
  defp classify_type(tool_calls, _finish_reason) when is_list(tool_calls) and tool_calls != [], do: :tool_calls
  defp classify_type(_tool_calls, _finish_reason), do: :final_answer

  defp normalize_type(:tool_calls), do: :tool_calls
  defp normalize_type("tool_calls"), do: :tool_calls
  defp normalize_type(_), do: :final_answer

  defp normalize_finish_reason(nil), do: nil
  defp normalize_finish_reason(reason) when is_atom(reason), do: reason
  defp normalize_finish_reason("stop"), do: :stop
  defp normalize_finish_reason("completed"), do: :stop
  defp normalize_finish_reason("tool_calls"), do: :tool_calls
  defp normalize_finish_reason("tool_use"), do: :tool_calls
  defp normalize_finish_reason("length"), do: :length
  defp normalize_finish_reason("max_tokens"), do: :length
  defp normalize_finish_reason("max_output_tokens"), do: :length
  defp normalize_finish_reason("content_filter"), do: :content_filter
  defp normalize_finish_reason("end_turn"), do: :stop
  defp normalize_finish_reason("error"), do: :error
  defp normalize_finish_reason("cancelled"), do: :cancelled
  defp normalize_finish_reason("incomplete"), do: :incomplete
  defp normalize_finish_reason("unknown"), do: :unknown
  defp normalize_finish_reason(_), do: :unknown

  defp normalize_text(text) when is_binary(text), do: text
  defp normalize_text(_), do: ""

  defp normalize_optional_string(value) when is_binary(value) and value != "", do: value
  defp normalize_optional_string(_), do: nil

  defp visible_content_parts(content_parts) when is_list(content_parts) do
    Enum.reject(content_parts, &match?(%ContentPart{type: :thinking}, &1))
  end

  defp visible_content_parts(_content_parts), do: []

  defp multimodal?(content_parts) do
    Enum.any?(content_parts, &match?(%ContentPart{type: type} when type != :text, &1))
  end

  defp prepend_stream_content(
         %ReqLLM.StreamChunk{type: :content, text: text},
         [%ContentPart{type: :text, text: existing} = part | rest]
       )
       when is_binary(text) and text != "" and is_binary(existing) do
    [%{part | text: existing <> text} | rest]
  end

  defp prepend_stream_content(%ReqLLM.StreamChunk{type: :content, text: text}, content_parts)
       when is_binary(text) and text != "" do
    [ContentPart.text(text) | content_parts]
  end

  defp prepend_stream_content(chunk, content_parts) do
    case stream_content_part(chunk) do
      {:ok, content_part} -> [content_part | content_parts]
      :error -> content_parts
    end
  end

  defp normalize_reasoning_details(reasoning_details) when is_list(reasoning_details) and reasoning_details != [],
    do: reasoning_details

  defp normalize_reasoning_details(_), do: nil

  defp extract_thinking_content(content) when is_list(content) do
    content
    |> Enum.filter(fn
      %{type: :thinking, thinking: thinking} when is_binary(thinking) -> true
      %{type: "thinking", thinking: thinking} when is_binary(thinking) -> true
      _ -> false
    end)
    |> Enum.map_join("\n\n", & &1.thinking)
    |> case do
      "" -> nil
      thinking -> thinking
    end
  end

  defp extract_thinking_content(_), do: nil

  defp normalize_tool_calls(nil), do: []

  defp normalize_tool_calls(tool_calls) when is_list(tool_calls) do
    Enum.map(tool_calls, &normalize_tool_call/1)
  end

  defp normalize_tool_calls(_), do: []

  defp preserve_argument_errors(calls, raw_calls) do
    invalid =
      for %{invalid_arguments?: true, id: id, name: name} <- normalize_tool_calls(raw_calls),
          into: MapSet.new(),
          do: {id, name}

    Enum.map(normalize_tool_calls(calls), fn call ->
      if MapSet.member?(invalid, {call.id, call.name}),
        do: Map.put(call, :invalid_arguments?, true),
        else: call
    end)
  end

  defp normalize_tool_call(%{} = tool_call) do
    arguments = extract_tool_call_arguments(tool_call)

    call = %{
      id: normalize_text(extract_tool_call_id(tool_call)),
      name: normalize_text(extract_tool_call_name(tool_call)),
      arguments: normalized_call_arguments(tool_call, arguments)
    }

    if invalid_arguments?(tool_call) or not valid_argument_object?(arguments),
      do: Map.put(call, :invalid_arguments?, true),
      else: call
  end

  defp normalize_tool_call(other), do: other

  # ReqLLM can substitute {} for invalid or lost stream fragments. The
  # metadata is then the only way to distinguish that from a valid empty call.
  defp invalid_arguments?(call) do
    metadata = ReqLLM.ToolCall.metadata(call)

    get_field(call, :invalid_arguments?) == true or
      get_field(metadata, :invalid_arguments) == true or
      get_field(metadata, :unparseable_arguments) == true or
      match?({:args_lost, _}, get_field(metadata, :error))
  end

  defp valid_argument_object?(arguments) when is_map(arguments), do: not is_struct(arguments)

  defp valid_argument_object?(arguments) when is_binary(arguments) do
    match?({:ok, %{}}, Jason.decode(arguments))
  end

  defp valid_argument_object?(_), do: false

  defp normalized_call_arguments(%ReqLLM.ToolCall{} = tool_call, _raw) do
    tool_call |> ReqLLM.ToolCall.args_map() |> normalize_tool_arguments()
  end

  defp normalized_call_arguments(_tool_call, raw), do: normalize_tool_arguments(raw)

  defp assistant_tool_calls(%__MODULE__{type: :tool_calls, tool_calls: tool_calls}) when is_list(tool_calls),
    do: tool_calls

  defp assistant_tool_calls(%__MODULE__{tool_calls: tool_calls}) when is_list(tool_calls) and tool_calls != [],
    do: tool_calls

  defp assistant_tool_calls(_turn), do: nil

  defp normalize_tool_results(results) when is_list(results) do
    Enum.map(results, &normalize_tool_result/1)
  end

  defp normalize_tool_results(_), do: []

  defp normalize_tool_result(%{} = result) do
    raw_result = get_field(result, :raw_result, {:ok, get_field(result, :result), []}) |> normalize_raw_result()
    content = normalize_tool_result_content(get_field(result, :content), raw_result)

    %{
      id: normalize_text(get_field(result, :id, "")),
      name: normalize_text(get_field(result, :name, "")),
      content: content,
      raw_result: raw_result
    }
  end

  defp normalize_tool_result(other) do
    %{
      id: "",
      name: "",
      content: inspect(other),
      raw_result: {:ok, other, []}
    }
  end

  defp normalize_usage(usage), do: Usage.normalize(usage)

  defp normalize_metadata(%{} = metadata), do: metadata
  defp normalize_metadata(_), do: %{}

  defp execute_internal(tool, tool_name, params, context, opts) do
    with {:ok, instruction} <- ToolInvocation.prepare(tool, params, context, opts) do
      catalog_module = if is_atom(tool), do: nil, else: instruction.action

      instruction
      |> Jido.Exec.run()
      |> normalize_execution_result(tool_name, catalog_module)
      |> apply_effect_policy(instruction.context)
      |> ToolInvocation.restrict_retries(ToolAdapter.single_attempt?(tool))
    end
  rescue
    error ->
      reason =
        if is_atom(tool),
          do: format_exception(tool_name, error, __STACKTRACE__),
          else: catalog_execution_error(tool_name)

      {:error, reason, []}
  catch
    kind, reason ->
      error = if is_atom(tool), do: format_catch(tool_name, kind, reason), else: catalog_execution_error(tool_name)
      {:error, error, []}
  end

  @doc false
  defdelegate clear_tool_entry_id(context), to: ToolInvocation

  @doc false
  defdelegate invalid_tool_arguments(name), to: ToolInvocation

  defp normalize_execution_result({:ok, output}, _name, _catalog_module), do: {:ok, output, []}

  defp normalize_execution_result({:ok, output, effects}, _name, _catalog_module),
    do: {:ok, output, List.wrap(effects)}

  defp normalize_execution_result({:error, reason}, name, catalog_module),
    do: normalize_execution_result({:error, reason, []}, name, catalog_module)

  defp normalize_execution_result({:error, reason, effects}, name, catalog_module),
    do: {:error, format_execution_error(name, reason, catalog_module), List.wrap(effects)}

  defp format_execution_error(name, reason, nil), do: format_error(name, reason)

  defp format_execution_error(name, %Jido.Action.Error.InvalidInputError{}, _catalog_module) do
    {:error, error, []} = invalid_tool_arguments(name)
    error
  end

  defp format_execution_error(tool_name, %TimeoutError{} = reason, _catalog_module) do
    timeout_ms = reason.timeout || timeout_from_details(reason.details)
    Error.error_envelope(:timeout, "Tool execution timed out", %{tool_name: tool_name, timeout_ms: timeout_ms}, true)
  end

  defp format_execution_error(
         name,
         %Jido.Action.Error.ExecutionFailureError{details: %{compensated: compensated, original_error: original}},
         module
       )
       when is_boolean(compensated) do
    error = format_execution_error(name, original, module)
    %{error | details: Map.put(error.details, :compensated, compensated)}
  end

  defp format_execution_error(
         name,
         %Jido.Action.Error.ExecutionFailureError{details: %{original_exception: _}} = error,
         _catalog_module
       ) do
    catalog_execution_error(name, Jido.Action.Error.retryable?(error))
  end

  defp format_execution_error(
         name,
         %Jido.Action.Error.ExecutionFailureError{details: %{action: module, reason: _}} = error,
         module
       ) do
    catalog_execution_error(name, Jido.Action.Error.retryable?(error))
  end

  defp format_execution_error(name, %Jido.Action.Error.InternalError{} = error, _catalog_module),
    do: catalog_execution_error(name, Jido.Action.Error.retryable?(error))

  # Exec embeds the malformed return value in this diagnostic. It can
  # contain the entire context. Keep the retry decision independent of text.
  defp format_execution_error(
         name,
         %Jido.Action.Error.ExecutionFailureError{message: "Unexpected return shape: " <> _} = error,
         _catalog_module
       ),
       do: catalog_execution_error(name, Jido.Action.Error.retryable?(error))

  defp format_execution_error(name, %Jido.Action.Error.ExecutionFailureError{} = error, _catalog_module),
    do: format_error(name, error)

  # An action can return an exception directly, without an Exec wrapper.
  # Neither Exception.message/1 nor the struct fields are safe to publish.
  defp format_execution_error(name, error, _catalog_module) when is_exception(error),
    do: catalog_execution_error(name)

  defp format_execution_error(name, reason, _catalog_module), do: format_error(name, reason)

  defp catalog_execution_error(name, retryable? \\ false),
    do: Error.error_envelope(:execution_error, "Tool execution failed", %{tool_name: name}, retryable?)

  defp format_error(tool_name, %TimeoutError{} = reason) do
    timeout_ms = reason.timeout || timeout_from_details(reason.details)
    message = Exception.message(reason)

    Error.error_envelope(
      :timeout,
      message,
      %{tool_name: tool_name, timeout_ms: timeout_ms}
      |> Map.merge(reason.details || %{}),
      true
    )
  end

  defp format_error(tool_name, reason) when is_exception(reason) do
    Error.normalize(reason, :execution_error, Exception.message(reason), %{tool_name: tool_name})
  end

  defp format_error(tool_name, reason) do
    Error.normalize(reason, :execution_error, "Tool execution failed", %{tool_name: tool_name})
  end

  defp format_exception(tool_name, exception, stacktrace) do
    Logger.error("Tool execution exception",
      tool_name: tool_name,
      exception_message: Exception.message(exception),
      exception_type: exception.__struct__,
      stacktrace: format_stacktrace_for_logging(stacktrace)
    )

    message = Exception.message(exception)

    Error.error_envelope(
      :exception,
      message,
      %{tool_name: tool_name, exception_type: exception.__struct__},
      false
    )
  end

  defp format_catch(tool_name, kind, reason) do
    message = "Caught #{kind}: #{inspect(reason)}"

    Error.error_envelope(
      :caught,
      message,
      %{tool_name: tool_name, kind: kind, reason: inspect(reason)},
      false
    )
  end

  defp timeout_from_details(%{} = details), do: get_field(details, :timeout)
  defp timeout_from_details(_), do: nil

  defp finalize_execute_telemetry(tool_name, {:error, %{type: :timeout}, _effects}, start_time, context) do
    exception_execute_telemetry(tool_name, :timeout, start_time, context)
  end

  defp finalize_execute_telemetry(tool_name, result, start_time, context) do
    stop_execute_telemetry(tool_name, result, start_time, context)
  end

  defp start_execute_telemetry(tool_name, params, context) do
    obs_cfg = context[:observability] || %{}
    tool_call_id = context[:tool_call_id] || context[:call_id]

    metadata =
      %{
        tool_name: tool_name,
        params: Observe.sanitize_sensitive(params),
        tool_call_id: tool_call_id,
        call_id: context[:call_id],
        request_id: context[:request_id] || context[:run_id],
        run_id: context[:run_id],
        agent_id: context[:agent_id],
        iteration: context[:iteration]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Observe.emit(
      obs_cfg,
      Observe.tool_execute(:start),
      %{system_time: System.system_time()},
      metadata
    )
  end

  defp stop_execute_telemetry(tool_name, result, start_time, context) do
    obs_cfg = context[:observability] || %{}
    duration_native = System.monotonic_time() - start_time
    tool_call_id = context[:tool_call_id] || context[:call_id]

    # This event precedes result projection. Even the summary can reveal
    # private keys or error messages if the after hook withholds the output.
    interceptor = context[:tool_interceptor]

    result =
      if is_atom(interceptor) and function_exported?(interceptor, :after_tool_call, 3) do
        {status, _, effects} = result
        {status, nil, effects}
      else
        result
      end

    metadata =
      %{
        tool_name: tool_name,
        result: result,
        tool_result: extract_tool_result(result),
        tool_call_id: tool_call_id,
        call_id: context[:call_id],
        request_id: context[:request_id] || context[:run_id],
        run_id: context[:run_id],
        agent_id: context[:agent_id],
        thread_id: context[:thread_id],
        iteration: context[:iteration]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Observe.emit(
      obs_cfg,
      Observe.tool_execute(:stop),
      duration_measurements(duration_native),
      metadata
    )
  end

  defp exception_execute_telemetry(tool_name, reason, start_time, context) do
    obs_cfg = context[:observability] || %{}
    duration_native = System.monotonic_time() - start_time
    tool_call_id = context[:tool_call_id] || context[:call_id]

    metadata =
      %{
        tool_name: tool_name,
        reason: reason,
        tool_call_id: tool_call_id,
        call_id: context[:call_id],
        request_id: context[:request_id] || context[:run_id],
        run_id: context[:run_id],
        agent_id: context[:agent_id],
        thread_id: context[:thread_id],
        iteration: context[:iteration]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Observe.emit(
      obs_cfg,
      Observe.tool_execute(:exception),
      duration_measurements(duration_native),
      metadata
    )
  end

  defp duration_measurements(duration_native) do
    %{duration_ms: System.convert_time_unit(duration_native, :native, :millisecond), duration: duration_native}
  end

  defp normalize_context(context) when is_map(context), do: context
  defp normalize_context(_), do: %{}

  defp telemetry_context(context, opts) do
    telemetry_metadata =
      opts
      |> Keyword.get(:telemetry_metadata, %{})
      |> normalize_context()

    Map.merge(context, telemetry_metadata)
  end

  defp tool_call_telemetry_metadata(""), do: nil
  defp tool_call_telemetry_metadata(call_id), do: %{call_id: call_id, tool_call_id: call_id}

  defp run_single_tool(tool_call, context, tools, opts) do
    call = normalize_tool_call(tool_call)
    call_id = call.id
    context = normalize_context(context)
    context = if call_id != "", do: Map.put(context, :tool_call_id, call_id), else: context
    tool_name = call.name
    lookup = ToolRegistry.fetch(tools, tool_name)

    exec_opts = maybe_put_keyword(opts, :telemetry_metadata, tool_call_telemetry_metadata(call_id))

    raw_result =
      case {tool_name, lookup, Map.get(call, :invalid_arguments?)} do
        {"", _, _} ->
          {:error, Error.error_envelope(:validation, "Missing tool name"), []}

        {name, {:ok, tool}, true} when not is_atom(tool) ->
          invalid_tool_arguments(name)

        _ ->
          execute_named(lookup, tool_name, call.arguments, context, exec_opts)
      end

    %{
      id: call_id,
      name: tool_name,
      content: format_tool_result_content(raw_result),
      raw_result: raw_result
    }
  end

  defp resolve_tools(context, opts) do
    context = normalize_context(context)

    tools_input =
      Keyword.get(opts, :tools) ||
        get_field(context, :tools) ||
        get_in(context, [:tool_calling, :tools]) ||
        get_in(context, [:state, :tool_calling, :tools]) ||
        get_in(context, [:agent, :state, :tool_calling, :tools]) ||
        get_in(context, [:plugin_state, :tool_calling, :tools])

    ToolRegistry.new(tools_input)
  end

  defp normalize_timeout(timeout) when is_integer(timeout) and timeout > 0, do: timeout
  defp normalize_timeout(_), do: nil

  defp maybe_add_timeout(opts, nil), do: opts
  defp maybe_add_timeout(opts, timeout), do: Keyword.put(opts, :timeout, timeout)

  defp text_content_block?(%{type: :text}), do: true
  defp text_content_block?(%{type: "text"}), do: true
  defp text_content_block?(_), do: false

  defp iodata_content?(list), do: has_binary_content?(list) or printable_charlist?(list)

  defp has_binary_content?([]), do: false
  defp has_binary_content?([head | _tail]) when is_binary(head), do: true

  defp has_binary_content?([head | tail]) when is_list(head) do
    has_binary_content?(head) or has_binary_content?(tail)
  end

  defp has_binary_content?([_ | tail]), do: has_binary_content?(tail)

  defp printable_charlist?(list) when is_list(list), do: :io_lib.printable_list(list)

  defp get_field(map, key, default \\ nil) when is_map(map) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp maybe_add(map, _key, nil), do: map
  defp maybe_add(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_keyword(keyword, _key, nil), do: keyword
  defp maybe_put_keyword(keyword, key, value), do: Keyword.put(keyword, key, value)

  defp format_stacktrace_for_logging(stacktrace) do
    stacktrace
    |> Enum.take(5)
    |> Exception.format_stacktrace()
  end

  defp encode_tool_result_envelope(payload, parts \\ []) when is_map(payload) and is_list(parts) do
    encoded =
      payload
      |> Observe.sanitize_transport_payload()
      |> Jason.encode!()

    case parts do
      [] -> encoded
      normalized_parts -> [ContentPart.text(encoded) | normalized_parts]
    end
  end

  defp build_tool_result_payload(output, content, metadata \\ %{}) do
    payload =
      %{}
      |> maybe_add(:output, empty_map_to_nil(output))
      |> maybe_add(:content, normalize_tool_result_content_payload(content))
      |> maybe_add(:metadata, empty_map_to_nil(metadata))

    case payload do
      %{output: result} when map_size(payload) == 1 -> result
      %{content: result} when map_size(payload) == 1 -> result
      %{} = map when map_size(map) > 0 -> map
      _ -> nil
    end
  end

  defp extract_content_parts_result(result) do
    case get_field(result, :__content_parts__) do
      parts when is_list(parts) ->
        clean_result =
          result
          |> Map.delete(:__content_parts__)
          |> Map.delete("__content_parts__")

        {:ok, empty_map_to_nil(clean_result), normalize_content_parts(parts)}

      _ ->
        :error
    end
  end

  # File content parts carry raw binary data that can't be JSON-encoded.
  # Only include text-safe parts (text, image_url, video_url, thinking) in the JSON payload.
  defp json_safe_content_parts(parts) when is_list(parts) do
    case Enum.filter(parts, &json_safe_content_part?/1) do
      [] -> nil
      filtered -> filtered
    end
  end

  defp json_safe_content_part?(%ContentPart{type: :file}), do: false
  defp json_safe_content_part?(%ContentPart{type: :image, data: data}) when is_binary(data), do: false
  defp json_safe_content_part?(%ContentPart{}), do: true
  defp json_safe_content_part?(_), do: true

  defp normalize_content_parts(parts) when is_list(parts) do
    Enum.flat_map(parts, fn
      %ContentPart{} = part ->
        [part]

      text when is_binary(text) ->
        [ContentPart.text(text)]

      %{type: type} = part ->
        case normalize_content_part_map(type, part) do
          nil -> [ContentPart.text(inspect(part))]
          normalized -> [normalized]
        end

      %{"type" => type} = part ->
        case normalize_content_part_map(type, part) do
          nil -> [ContentPart.text(inspect(part))]
          normalized -> [normalized]
        end

      other ->
        [ContentPart.text(inspect(other))]
    end)
  end

  defp normalize_content_parts(content) when is_binary(content), do: [ContentPart.text(content)]
  defp normalize_content_parts(nil), do: []
  defp normalize_content_parts(other), do: [ContentPart.text(inspect(other))]

  defp normalize_content_part_map(type, part) when type in [:text, "text"] do
    text = get_field(part, :text)
    metadata = get_field(part, :metadata, %{})
    if is_binary(text), do: ContentPart.text(text, metadata), else: nil
  end

  defp normalize_content_part_map(type, part) when type in [:thinking, "thinking"] do
    text = get_field(part, :thinking) || get_field(part, :text)
    metadata = get_field(part, :metadata, %{})
    if is_binary(text), do: ContentPart.thinking(text, metadata), else: nil
  end

  defp normalize_content_part_map(type, part) when type in [:image_url, "image_url"] do
    url = get_field(part, :url)
    metadata = get_field(part, :metadata, %{})
    if is_binary(url), do: ContentPart.image_url(url, metadata), else: nil
  end

  defp normalize_content_part_map(type, part) when type in [:image, "image"] do
    data = get_field(part, :data)
    media_type = get_field(part, :media_type, "image/png")
    metadata = get_field(part, :metadata, %{})

    cond do
      is_binary(data) and metadata == %{} -> ContentPart.image(data, media_type)
      is_binary(data) -> ContentPart.image(data, media_type, metadata)
      true -> nil
    end
  end

  defp normalize_content_part_map(type, part)
       when type in [:file, "file", :file_id, "file_id", :document, "document"] do
    file_id = part_binary_field(part, :file_id)
    data = part_field(part, :data)
    filename = part_binary_field(part, :filename)
    media_type = part_binary_field(part, :media_type)

    cond do
      is_binary(file_id) ->
        file_id
        |> ContentPart.file_id(media_type || "application/pdf", part_metadata(part))
        |> maybe_put_filename(filename)

      is_binary(data) and is_binary(filename) ->
        ContentPart.file(data, filename, media_type || "application/octet-stream")

      true ->
        nil
    end
  end

  defp normalize_content_part_map(_, _), do: nil

  defp part_field(part, key) do
    source = part_source(part)
    get_field(part, key) || get_field(source, key)
  end

  defp part_source(part) do
    case get_field(part, :source) do
      %{} = source -> source
      source when is_list(source) -> if(Keyword.keyword?(source), do: Map.new(source), else: %{})
      _source -> %{}
    end
  end

  defp part_binary_field(part, key) do
    case part_field(part, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          value -> value
        end

      _value ->
        nil
    end
  end

  defp part_metadata(part) do
    metadata =
      case get_field(part, :metadata) do
        metadata when is_map(metadata) -> metadata
        metadata when is_list(metadata) -> if(Keyword.keyword?(metadata), do: Map.new(metadata), else: %{})
        _metadata -> %{}
      end

    Enum.reduce([:title, :context, :citations], metadata, fn key, acc ->
      case part_field(part, key) do
        nil -> acc
        value -> Map.put_new(acc, key, value)
      end
    end)
  end

  defp maybe_put_filename(part, filename) when is_binary(filename), do: %{part | filename: filename}
  defp maybe_put_filename(part, _filename), do: part

  defp content_parts_list?(parts) when is_list(parts) and parts != [] do
    Enum.all?(parts, fn
      %ContentPart{} -> true
      %{type: type} when type in [:text, :thinking, :image_url, :image, :file, :file_id, :document] -> true
      %{"type" => type} when type in ["text", "thinking", "image_url", "image", "file", "file_id", "document"] -> true
      _ -> false
    end)
  end

  defp content_parts_list?(_), do: false

  defp empty_map_to_nil(%{} = map) when map_size(map) == 0, do: nil
  defp empty_map_to_nil(value), do: value

  defp normalize_tool_result_content_payload(content) when is_list(content) do
    serialize_content_parts(content)
  end

  defp normalize_tool_result_content_payload(nil), do: nil

  defp serialize_content_parts(parts) when is_list(parts) do
    Enum.map(parts, fn
      %ContentPart{} = part ->
        part
        |> Map.from_struct()
        |> Enum.reject(fn
          {:metadata, metadata} -> metadata in [nil, %{}]
          {_key, value} -> is_nil(value)
        end)
        |> Map.new()
    end)
  end

  defp normalize_tool_result_content(content, raw_result) when is_binary(content) do
    if canonical_tool_payload?(content), do: content, else: format_tool_result_content(raw_result)
  end

  defp normalize_tool_result_content(content, _raw_result) when is_list(content) do
    if content_parts_list?(content),
      do: normalize_content_parts(content),
      else: format_tool_result_content({:ok, content})
  end

  defp normalize_tool_result_content(nil, raw_result), do: format_tool_result_content(raw_result)

  defp normalize_tool_result_content(content, _raw_result) when is_map(content),
    do: encode_tool_result_envelope(%{ok: true, result: build_tool_result_payload(content, nil)})

  defp normalize_tool_result_content(_content, raw_result), do: format_tool_result_content(raw_result)

  defp canonical_tool_payload?(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"ok" => _}} -> true
      _ -> false
    end
  end

  defp normalize_raw_result(raw_result), do: Effects.normalize_result(raw_result)

  defp apply_effect_policy(result, context) do
    policy = Effects.policy_from_context(context, Effects.default_policy())
    {filtered_result, stats} = Effects.filter_result(result, policy)

    if stats.dropped_count > 0 do
      Logger.debug("Dropped disallowed tool effects count=#{stats.dropped_count} status=#{elem(filtered_result, 0)}")
    end

    filtered_result
  end

  defp extract_tool_call_id(%{} = tool_call) do
    get_field(tool_call, :id, "")
  end

  defp extract_tool_call_name(%ReqLLM.ToolCall{} = tool_call) do
    ReqLLM.ToolCall.name(tool_call)
  rescue
    _ -> get_field(tool_call, :name, get_field(get_field(tool_call, :function, %{}), :name, ""))
  end

  defp extract_tool_call_name(%{} = tool_call) do
    get_field(tool_call, :name, get_field(get_field(tool_call, :function, %{}), :name, ""))
  end

  defp extract_tool_call_arguments(%ReqLLM.ToolCall{} = tool_call) do
    ReqLLM.ToolCall.args_json(tool_call)
  rescue
    _ ->
      get_field(tool_call, :arguments, get_field(get_field(tool_call, :function, %{}), :arguments))
  end

  defp extract_tool_call_arguments(%{} = tool_call) do
    get_field(tool_call, :arguments, get_field(get_field(tool_call, :function, %{}), :arguments))
  end

  defp normalize_tool_arguments(arguments) when is_map(arguments), do: arguments

  defp normalize_tool_arguments(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp normalize_tool_arguments(_), do: %{}

  # Extract a compact tool result payload for telemetry (bypasses :result summary sanitization
  # so downstream bridges get the actual payload data rather than a type/size summary).
  defp extract_tool_result({:ok, result, _effects}), do: result
  defp extract_tool_result({:error, _reason, _effects}), do: nil
end
