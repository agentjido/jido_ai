defmodule Jido.AI.Reasoning.ReAct.Runner do
  @moduledoc """
  Task-based ReAct runner.

  Produces a lazy event stream via `Stream.resource/3` and does not persist runtime
  state outside of caller-owned checkpoint tokens.
  """

  alias Jido.AI.Output
  alias Jido.AI.PendingInputServer
  alias Jido.AI.Query
  alias Jido.AI.Actions.Skill.LoadSkill
  alias Jido.AI.Reasoning.ReAct.{Config, PendingToolCall, State, Token, ToolSelection}
  alias Jido.AI.{ToolAdapter, ToolInvocation, ToolRegistry}
  alias Jido.AI.Runtime.Event
  alias Jido.AI.Test.ReActScript
  alias Jido.AI.Effects
  alias Jido.AI.Context, as: AIContext
  alias Jido.AI.Error
  alias Jido.AI.ToolInterceptor
  alias Jido.AI.Turn
  alias Jido.AI.Usage
  alias Jido.Agent.State, as: AgentState

  require Logger

  @cleanup_wait_ms 25
  @stream_control_wait_ms 10
  @openai_websocket_session_key {__MODULE__, :openai_websocket_session}

  # Injected as a user message when the agent repeats the exact same tool
  # calls with identical arguments on consecutive iterations.
  @cycle_warning "You already called the same tool(s) with identical parameters in the previous iteration and got the same results. Do NOT repeat the same calls. Either use the results you already have to form a final answer, or try a different approach."

  @type stream_opt ::
          {:request_id, String.t()}
          | {:run_id, String.t()}
          | {:name, String.t()}
          | {:query, String.t() | [ReqLLM.Message.ContentPart.t()]}
          | {:state, State.t()}
          | {:task_supervisor, pid() | atom()}
          | {:context, map()}

  @doc """
  Starts a new ReAct coordinator task and returns a lazy event stream.
  """
  @spec stream(String.t(), Config.t(), [stream_opt()]) :: Enumerable.t()
  def stream(query, %Config{} = config, opts \\ []) when is_binary(query) or is_list(query) do
    initial_state =
      case Keyword.get(opts, :state) do
        %State{} = state -> state
        _ -> State.new(query, config.system_prompt, initial_state_opts(opts))
      end

    build_stream(initial_state, config, Keyword.put(opts, :query, query), emit_start?: true)
  end

  @doc """
  Continues a ReAct run from an existing runtime state.
  """
  @spec stream_from_state(State.t(), Config.t(), [stream_opt()]) :: Enumerable.t()
  def stream_from_state(%State{} = state, %Config{} = config, opts \\ []) do
    build_stream(state, config, opts, emit_start?: false)
  end

  defp build_stream(%State{} = initial_state, %Config{} = config, opts, stream_opts) do
    owner = self()
    ref = make_ref()
    receive_timeout_ms = Config.stream_timeout(config)

    case start_task(fn -> coordinator(owner, ref, initial_state, config, opts, stream_opts) end, opts) do
      {:ok, pid} ->
        monitor_ref = Process.monitor(pid)

        Stream.resource(
          fn ->
            %{
              done?: false,
              down?: false,
              cancel_sent?: false,
              pid: pid,
              monitor_ref: monitor_ref,
              receive_timeout_ms: receive_timeout_ms,
              stream_cancel: nil,
              stream_cancelled?: false,
              event_cursor: Map.take(initial_state, [:seq, :run_id, :request_id, :iteration, :llm_call_id]),
              ref: ref
            }
          end,
          &next_event(owner, &1),
          &cleanup(owner, &1)
        )

      {:error, reason} ->
        Stream.map([reason], fn error ->
          raise "Failed to start ReAct runner task: #{inspect(error)}"
        end)
    end
  end

  defp coordinator(owner, ref, state, config, opts, stream_opts) do
    context = build_runtime_context(Keyword.get(opts, :context, %{}), state, config)

    state =
      case stream_opts[:emit_start?] do
        true ->
          {state, _} =
            emit_event(state, owner, ref, :request_started, %{
              query: latest_query(state),
              config_fingerprint: Config.fingerprint(config)
            })

          state

        _ ->
          state
      end

    try do
      with {:ok, resolved} <- State.resolve_tool_selection(state, config),
           :ok <- State.ensure_replay_safe(resolved, config) do
        resolved = maybe_append_resume_query(resolved, opts, stream_opts)
        run_loop(resolved, owner, ref, config, context)
      else
        {:error, reason} -> fail_run(state, owner, ref, config, reason, :checkpoint)
      end
      |> finalize(owner, ref)
    catch
      {:cancelled, %State{} = current_state, reason} ->
        seal_pending_input_server(config)

        cancelled_state =
          current_state
          |> State.put_status(:cancelled)
          |> State.put_result("Request cancelled (reason: #{inspect(reason)})")

        emit_terminal_event(cancelled_state, owner, ref, config, :request_cancelled, %{reason: reason})
        send(owner, {:react_runner, ref, :done})

      kind, reason ->
        seal_pending_input_server(config)

        failed_state =
          ref
          |> runtime_state_key()
          |> Process.get(state)
          |> State.put_status(:failed)
          |> State.put_error(%{kind: kind, reason: inspect(reason)})

        emit_terminal_event(failed_state, owner, ref, config, :request_failed, %{
          error: %{kind: kind, reason: inspect(reason)},
          error_type: :runtime
        })

        send(owner, {:react_runner, ref, :done})
    after
      Process.delete(runtime_state_key(ref))
      close_openai_websocket_session()
    end
  end

  defp maybe_append_resume_query(state, opts, emit_start?: false) do
    case opts[:query] do
      q when is_binary(q) and q != "" -> append_query(state, q, opts)
      q when is_list(q) -> append_query(state, q, opts)
      _ -> state
    end
  end

  defp maybe_append_resume_query(state, _opts, _stream_opts), do: state

  defp run_loop(%State{} = state, owner, ref, %Config{} = config, context) do
    check_cancel!(state, ref)

    cond do
      state.status in [:completed, :failed, :cancelled] ->
        # A continuation of an already terminal state still returns a checkpoint.
        {state, _token} = emit_checkpoint(state, owner, ref, config, :terminal)
        state

      state.status == :awaiting_tools and state.pending_tool_calls != [] ->
        case run_pending_tool_round(state, owner, ref, config, context) do
          {:ok, state, context} ->
            run_loop(state, owner, ref, config, context)

          {:error, state, reason, error_type} ->
            fail_run(state, owner, ref, config, reason, error_type)
        end

      is_map(state.pending_native_output) ->
        completed = complete_pending_native_output(state, owner, ref)

        case maybe_continue_after_final_answer(completed, owner, ref, config, context) do
          {:continue, state} -> run_loop(state, owner, ref, config, context)
          {:complete, state} -> state
          {:error, state, reason, error_type} -> fail_run(state, owner, ref, config, reason, error_type)
        end

      state.iteration > config.max_iterations ->
        seal_pending_input_server(config)

        completed =
          state
          |> State.put_status(:completed)
          |> State.put_result("Maximum iterations reached without a final answer.")

        case complete_run(completed, owner, ref, config, :max_iterations, context) do
          {:ok, completed} -> completed
          {:error, failed_state, reason, error_type} -> fail_run(failed_state, owner, ref, config, reason, error_type)
        end

      true ->
        case drain_pending_input(state, owner, ref, config) do
          {:ok, state} ->
            case run_llm_step(state, owner, ref, config, context) do
              {:final_answer, state} ->
                case maybe_continue_after_final_answer(state, owner, ref, config, context) do
                  {:continue, state} ->
                    run_loop(state, owner, ref, config, context)

                  {:complete, state} ->
                    state

                  {:error, state, reason, error_type} ->
                    fail_run(state, owner, ref, config, reason, error_type)
                end

              {:tool_calls, state, tool_calls} ->
                prev_signature = state.prev_tool_signature
                current_signature = tool_call_signature(tool_calls)

                case run_tool_round(state, owner, ref, config, context, tool_calls) do
                  {:ok, state, context} ->
                    state = %{state | prev_tool_signature: current_signature}

                    state =
                      if prev_signature == current_signature and prev_signature != nil do
                        corrected_context = AIContext.append_user(state.context, @cycle_warning)
                        %{state | context: corrected_context}
                      else
                        state
                      end

                    run_loop(state, owner, ref, config, context)

                  {:error, state, reason, error_type} ->
                    fail_run(state, owner, ref, config, reason, error_type)
                end

              {:error, state, reason, error_type} ->
                fail_run(state, owner, ref, config, reason, error_type)
            end

          {:error, state, reason} ->
            fail_run(state, owner, ref, config, {:pending_input_server, reason}, :runtime)
        end
    end
  end

  defp run_llm_step(%State{} = state, owner, ref, %Config{} = config, runtime_context) do
    check_cancel!(state, ref)

    call_id = "call_#{state.run_id}_#{state.iteration}_#{Jido.Util.generate_id()}"

    state =
      state
      |> State.clear_streaming()
      |> State.put_llm_call_id(call_id)

    with {:ok, request} <- build_turn_request(state, config, runtime_context) do
      state = %{state | active_tools: request.tools}

      {state, _} =
        emit_event(
          state,
          owner,
          ref,
          :llm_started,
          %{
            call_id: call_id,
            model: Jido.AI.model_label(request.model),
            message_count: length(request.messages)
          },
          llm_call_id: call_id
        )

      result = request_turn(state, owner, ref, config, request.messages, request.llm_opts, request.model)
      check_cancel!(current_stream_state(runtime_state_key(ref), state), ref)

      case result do
        {:ok, state, turn, response_id} ->
          state =
            state
            |> State.merge_usage(turn.usage)
            |> State.put_llm_response_id(response_id, Jido.AI.model_fingerprint_segment(request.model))

          case validate_terminal_response(turn) do
            :ok ->
              {state, _} =
                emit_event(
                  state,
                  owner,
                  ref,
                  :llm_completed,
                  %{
                    call_id: call_id,
                    model: turn.model,
                    turn_type: turn.type,
                    text: turn.text,
                    content_parts: turn.content_parts,
                    thinking_content: turn.thinking_content,
                    reasoning_details: Map.get(turn, :reasoning_details),
                    tool_calls: turn.tool_calls,
                    usage: turn.usage,
                    finish_reason: turn.finish_reason
                  },
                  llm_call_id: call_id
                )

              state =
                AIContext.append_assistant(
                  state.context,
                  Turn.assistant_content(turn),
                  case turn.type do
                    :tool_calls -> turn.tool_calls
                    _ -> nil
                  end,
                  assistant_context_opts(turn)
                )
                |> then(&%{state | context: &1})

              finish_llm_turn(state, owner, ref, config, turn)

            {:error, reason} ->
              {:error, state, reason, :llm_response}
          end

        {:error, state, reason, error_type} ->
          {:error, state, reason, error_type}
      end
    else
      {:error, reason} ->
        {:error, state, reason, :request_transform}
    end
  end

  defp finish_llm_turn(state, owner, ref, config, turn) do
    case Output.native_tool_call(config.output, turn.tool_calls) do
      {:ok, call} ->
        completed = accept_native_output(state, owner, ref, call)

        {completed, _token} = emit_checkpoint(completed, owner, ref, config, :after_llm)
        {:final_answer, completed}

      {:mixed, final_call, action_calls} ->
        case config.output.end_strategy do
          :early ->
            state =
              acknowledge_output_calls(
                state,
                owner,
                ref,
                action_calls,
                {:error, "Skipped because the final answer ended this run."},
                native_output: false,
                skipped: true
              )

            completed = accept_native_output(state, owner, ref, final_call)
            {completed, _token} = emit_checkpoint(completed, owner, ref, config, :after_llm)
            {:final_answer, completed}

          :graceful ->
            state = protect_tool_round(state, config, action_calls)
            {state, _token} = emit_checkpoint(state, owner, ref, config, :after_llm)

            state =
              state
              |> State.put_pending_native_output(native_output_call_map(final_call))
              |> State.put_status(:awaiting_tools)

            {:tool_calls, state, action_calls}
        end

      :none ->
        state = protect_tool_round(state, config, turn.tool_calls)
        {state, _token} = emit_checkpoint(state, owner, ref, config, :after_llm)

        if Turn.needs_tools?(turn) do
          {:tool_calls, State.put_status(state, :awaiting_tools), turn.tool_calls}
        else
          completed = state |> State.put_status(:completed) |> State.put_result(Turn.result(turn))
          {:final_answer, completed}
        end

      {:error, reason} ->
        state =
          acknowledge_output_calls(
            state,
            owner,
            ref,
            turn.tool_calls,
            {:error, "Only one final output can be submitted. No actions in this batch were executed."}
          )

        {:error, state, reason, :output_validation}
    end
  end

  defp protect_tool_round(state, config, calls) do
    %{state | unresolved_single_attempt_round?: State.protected_calls?(state, config, calls)}
  end

  defp acknowledge_output_calls(state, owner, ref, calls, result, opts \\ []) do
    native_output? = Keyword.get(opts, :native_output, true)
    skipped? = Keyword.get(opts, :skipped, false)

    Enum.reduce(calls, state, fn call, state ->
      # The parent agent projects tool responses from runtime events. Retain the
      # same reply in standalone and parent history, including rejected batches.
      {state, _event} =
        emit_event(
          state,
          owner,
          ref,
          :tool_completed,
          %{
            tool_call_id: call.id,
            tool_name: call.name,
            result: result,
            attempts: 0,
            duration_ms: 0,
            native_output: native_output?,
            skipped: skipped?
          },
          tool_call_id: call.id,
          tool_name: call.name
        )

      context = AIContext.append_tool_result(state.context, call.id, call.name, Turn.format_tool_result_content(result))
      %{state | context: context}
    end)
  end

  defp accept_native_output(state, owner, ref, call) do
    state
    |> acknowledge_output_calls(owner, ref, [call], {:ok, "Final answer received for schema validation."})
    |> State.put_status(:completed)
    |> State.put_result(call.arguments)
  end

  defp complete_pending_native_output(%State{pending_native_output: call} = state, owner, ref) do
    state
    |> State.clear_pending_native_output()
    |> accept_native_output(owner, ref, call)
  end

  defp native_output_call_map(call) do
    %{id: call.id, name: call.name, arguments: call.arguments}
  end

  defp build_turn_request(%State{} = state, %Config{} = config, runtime_context) do
    base_request = %{
      messages: AIContext.to_messages(state.context),
      llm_opts: Config.llm_opts(config),
      tools: config.tools,
      model: config.model
    }

    with {:ok, request} <- maybe_transform_request(base_request, state, config, runtime_context),
         request <- maybe_apply_output_instructions(request, config.output),
         {:ok, messages} <- normalize_request_messages(request),
         {:ok, tools} <- normalize_request_tools(request, config),
         effective_model <- Map.get(request, :model, config.model),
         llm_opts <- maybe_put_previous_response_id(request.llm_opts, state, effective_model),
         llm_opts <- sync_tools_in_llm_opts(config, llm_opts, tools),
         {:ok, llm_opts} <- maybe_transform_tool_definitions(llm_opts, state, config, runtime_context),
         {:ok, llm_opts} <- Output.prepare_llm_opts(config.output, llm_opts, tools),
         llm_opts <- maybe_put_openai_websocket_session(effective_model, llm_opts) do
      {:ok,
       %{
         messages: messages,
         llm_opts: llm_opts,
         tools: tools,
         model: effective_model
       }}
    end
  end

  defp maybe_transform_request(request, _state, %Config{request_transformer: nil}, _runtime_context), do: {:ok, request}

  defp maybe_transform_request(request, %State{} = state, %Config{} = config, runtime_context) do
    module = config.request_transformer

    case module.transform_request(request, state, config, runtime_context) do
      {:ok, %{} = overrides} ->
        {:ok, apply_request_overrides(request, overrides, config)}

      {:error, reason} ->
        {:error, {:request_transformer, reason}}

      other ->
        {:error, {:invalid_request_transformer_result, other}}
    end
  rescue
    e ->
      {:error, {:request_transformer_exception, %{error: Exception.message(e), type: e.__struct__}}}
  end

  defp apply_request_overrides(request, overrides, %Config{} = config) when is_map(request) and is_map(overrides) do
    # Resolve `:model` first so any per-turn provider swap is in place before
    # we re-validate llm_opts overrides — `provider_options` keys differ per
    # provider, so xAI-only keys (e.g. `xai_api`) must validate against xAI's
    # schema, not the compile-time provider's schema.
    request = maybe_put_request_model(request, Map.get(overrides, :model, Map.get(overrides, "model")))

    request
    |> maybe_put_request_field(:messages, Map.get(overrides, :messages, Map.get(overrides, "messages")))
    |> maybe_put_request_field(:tools, Map.get(overrides, :tools, Map.get(overrides, "tools")))
    |> maybe_merge_request_llm_opts(config, Map.get(overrides, :llm_opts, Map.get(overrides, "llm_opts")))
  end

  defp maybe_put_request_field(request, _field, nil), do: request
  defp maybe_put_request_field(request, field, value), do: Map.put(request, field, value)

  defp maybe_put_request_model(request, nil), do: request

  defp maybe_put_request_model(request, model_override) do
    Map.put(request, :model, Jido.AI.resolve_model(model_override))
  end

  defp maybe_merge_request_llm_opts(request, _config, nil), do: request

  defp maybe_merge_request_llm_opts(request, %Config{} = config, llm_opts_override) do
    # If a per-turn `:model` override was applied earlier in apply_request_overrides,
    # validate the llm_opts overrides against THAT provider's schema. Otherwise
    # fall back to the compile-time `config.model` schema (existing behavior).
    effective_model = Map.get(request, :model, config.model)

    Map.update!(request, :llm_opts, fn base_opts ->
      Config.merge_llm_opts(config, base_opts, llm_opts_override, effective_model)
    end)
  end

  defp maybe_apply_output_instructions(%{messages: messages} = request, %Output{} = output) when is_list(messages) do
    %{request | messages: Output.apply_instructions(messages, output)}
  end

  defp maybe_apply_output_instructions(request, _output), do: request

  defp normalize_request_messages(%{messages: messages}) when is_list(messages), do: {:ok, messages}
  defp normalize_request_messages(_request), do: {:error, :invalid_request_messages}

  defp normalize_request_tools(%{tools: tools}, %Config{tools: tools}), do: {:ok, tools}

  defp normalize_request_tools(%{tools: tools}, config) do
    with {:ok, selected} <- ToolSelection.normalize_input(tools) do
      if ToolSelection.permitted?(selected, config) do
        {:ok, selected}
      else
        {:error, {:invalid_request_tools, :not_a_subset}}
      end
    else
      {:error, reason} -> {:error, {:invalid_request_tools, reason}}
    end
  end

  defp normalize_request_tools(_request, _available), do: {:error, :invalid_request_tools}

  defp sync_tools_in_llm_opts(%Config{} = config, llm_opts, tools) when is_list(llm_opts) and is_map(tools) do
    reqllm_tools = Config.reqllm_tools(%{config | tools: tools})

    llm_opts
    |> Keyword.delete(:tools)
    |> Keyword.put(:tools, reqllm_tools)
  end

  defp maybe_transform_tool_definitions(llm_opts, state, config, runtime_context) do
    module = config.request_transformer

    if function_exported?(module, :transform_tool_definitions, 4) do
      tools = Keyword.fetch!(llm_opts, :tools)

      case module.transform_tool_definitions(tools, state, config, runtime_context) do
        {:ok, transformed} when is_list(transformed) ->
          if valid_tool_definitions?(transformed, tools) do
            {:ok, Keyword.put(llm_opts, :tools, transformed)}
          else
            {:error, {:invalid_tool_definitions_transformer_result, {:ok, transformed}}}
          end

        {:error, reason} ->
          {:error, {:tool_definitions_transformer, reason}}

        other ->
          {:error, {:invalid_tool_definitions_transformer_result, other}}
      end
    else
      {:ok, llm_opts}
    end
  rescue
    e ->
      {:error, {:tool_definitions_transformer_exception, %{error: Exception.message(e), type: e.__struct__}}}
  end

  defp valid_tool_definitions?(transformed, tools) do
    Enum.all?(transformed, &match?(%ReqLLM.Tool{}, &1)) and
      Enum.sort(Enum.map(transformed, & &1.name)) == Enum.sort(Enum.map(tools, & &1.name))
  end

  defp request_turn(%State{} = state, owner, ref, %Config{} = config, messages, llm_opts, model) do
    case config.streaming do
      false ->
        request_turn_generate(state, config, messages, llm_opts, model)

      _ ->
        request_turn_stream(state, owner, ref, config, messages, llm_opts, model)
    end
  end

  defp request_turn_stream(%State{} = state, owner, ref, %Config{} = config, messages, llm_opts, model) do
    case request_scripted_turn(state, config, messages, llm_opts, model) do
      :not_scripted ->
        case ReqLLM.Generation.stream_text(model, messages, llm_opts) do
          {:ok, stream_response} ->
            announce_stream_control(owner, ref, stream_response)

            case consume_stream(state, owner, ref, config, stream_response, model) do
              {:ok, updated_state, turn, response_id} -> {:ok, updated_state, turn, response_id}
              {:error, updated_state, reason} -> {:error, updated_state, reason, :llm_stream}
            end

          {:error, reason} ->
            {:error, state, reason, :llm_request}
        end

      result ->
        result
    end
  end

  defp request_turn_generate(%State{} = state, %Config{} = config, messages, llm_opts, model) do
    case request_scripted_turn(state, config, messages, llm_opts, model) do
      :not_scripted ->
        case ReqLLM.Generation.generate_text(model, messages, llm_opts) do
          {:ok, response} ->
            consume_generate(state, config, response, model)

          {:error, reason} ->
            {:error, state, reason, :llm_request}
        end

      result ->
        result
    end
  end

  defp request_scripted_turn(%State{} = state, %Config{} = config, messages, llm_opts, model) do
    case ReActScript.next_response(llm_opts, messages) do
      {:ok, response} -> consume_generate(state, config, response, model)
      {:error, reason} -> {:error, state, reason, :llm_request}
      :not_scripted -> :not_scripted
    end
  end

  defp consume_stream(%State{} = state, owner, ref, %Config{} = config, stream_response, model) do
    check_cancel!(state, ref)

    trace_cfg = config.trace
    state_key = stream_state_key(ref)
    usage_key = stream_usage_key(ref)
    heartbeat_interval_ms = progress_interval_ms(config)

    Process.put(state_key, state)
    Process.put(usage_key, %{})
    Process.put(stream_signal_key(ref), monotonic_ms())

    case ReqLLM.StreamResponse.process_stream(
           stream_response,
           stream_process_opts(owner, ref, trace_cfg, state_key, usage_key, heartbeat_interval_ms, model)
         ) do
      {:ok, response} ->
        current_state = current_stream_state(state_key, state)
        chunk_usage = current_stream_usage(usage_key)
        metadata_usage = stream_response_usage(stream_response)

        turn =
          response
          |> Turn.from_response(model: Jido.AI.model_label(model))
          |> maybe_put_stream_usage(metadata_usage)
          |> maybe_put_stream_usage(chunk_usage)
          |> apply_stream_accumulator(current_state)

        {:ok, current_state, turn, extract_response_id(response)}

      {:error, reason} ->
        {:error, current_stream_state(state_key, state), reason}
    end
  rescue
    e ->
      {:error, current_stream_state(stream_state_key(ref), state), %{error: Exception.message(e), type: e.__struct__}}
  after
    Process.delete(stream_state_key(ref))
    Process.delete(stream_usage_key(ref))
    Process.delete(stream_signal_key(ref))
  end

  defp consume_generate(%State{} = state, %Config{} = _config, response, model) do
    turn = Turn.from_response(response, model: Jido.AI.model_label(model))
    {:ok, state, turn, extract_response_id(response)}
  rescue
    e ->
      {:error, state, %{error: Exception.message(e), type: e.__struct__}, :llm_response}
  end

  defp extract_response_id(%ReqLLM.Response{message: %ReqLLM.Message{metadata: metadata}})
       when is_map(metadata) do
    metadata[:response_id]
  end

  defp extract_response_id(%{message: %{metadata: metadata}}) when is_map(metadata) do
    metadata[:response_id]
  end

  defp extract_response_id(_), do: nil

  defp maybe_put_previous_response_id(llm_opts, %State{} = state, model) do
    supports_continuation? = Map.has_key?(Jido.AI.provider_opt_keys(model), "previous_response_id")
    same_model? = state.llm_response_model == Jido.AI.model_fingerprint_segment(model)

    if is_binary(state.llm_response_id) and supports_continuation? and same_model? do
      provider_options = llm_opts |> Keyword.get(:provider_options, []) |> normalize_provider_options()

      Keyword.put(
        llm_opts,
        :provider_options,
        Keyword.put(provider_options, :previous_response_id, state.llm_response_id)
      )
    else
      llm_opts
    end
  end

  defp normalize_provider_options(options) when is_list(options), do: Enum.reject(options, fn {k, _v} -> is_nil(k) end)

  defp normalize_provider_options(options) when is_map(options) do
    options
    |> Enum.reject(fn {k, _v} -> is_nil(k) end)
    |> Enum.flat_map(fn
      {k, v} when is_atom(k) -> [{k, v}]
      {"previous_response_id", v} -> [previous_response_id: v]
      _ -> []
    end)
  end

  defp normalize_provider_options(_options), do: []

  defp maybe_put_openai_websocket_session(model, llm_opts) when is_list(llm_opts) do
    provider_options = llm_opts |> Keyword.get(:provider_options, []) |> normalize_provider_options()

    if reuse_openai_websocket?(model, provider_options) and is_nil(provider_options[:openai_websocket_session]) do
      case openai_websocket_session(model, llm_opts) do
        session when is_pid(session) ->
          Keyword.put(llm_opts, :provider_options, Keyword.put(provider_options, :openai_websocket_session, session))

        _ ->
          llm_opts
      end
    else
      llm_opts
    end
  end

  defp reuse_openai_websocket?(model, provider_options) do
    openai_responses_websocket_model?(model) and truthy?(provider_options[:openai_reuse_websocket]) and
      provider_options[:openai_stream_transport] in [:websocket, "websocket"]
  end

  defp openai_responses_websocket_model?(model) when is_map(model) do
    Map.get(model, :provider) in [:openai, :openai_codex]
  end

  defp openai_responses_websocket_model?({provider, _model_id, _provider_opts})
       when provider in [:openai, :openai_codex],
       do: true

  defp openai_responses_websocket_model?({provider, _provider_opts}) when provider in [:openai, :openai_codex],
    do: true

  defp openai_responses_websocket_model?(model) when is_binary(model) do
    String.starts_with?(model, ["openai:", "openai_codex:"])
  end

  defp openai_responses_websocket_model?(_model), do: false

  defp truthy?(value), do: value in [true, "true", 1, "1"]

  defp openai_websocket_session(model, llm_opts) do
    case Process.get(@openai_websocket_session_key) do
      session when is_pid(session) ->
        session

      _ ->
        start_openai_websocket_session(model, llm_opts)
    end
  end

  defp start_openai_websocket_session(model, llm_opts) do
    module = openai_websocket_session_module(model)

    with {:ok, resolved_model} <- ReqLLM.model(model),
         true <- Code.ensure_loaded?(module),
         true <- function_exported?(module, :start_responses_session, 2) do
      case apply(module, :start_responses_session, [resolved_model, llm_opts]) do
        {:ok, session} ->
          Process.put(@openai_websocket_session_key, session)
          session

        _ ->
          nil
      end
    end
  end

  defp openai_websocket_session_module(%{provider: :openai_codex}), do: ReqLLM.Providers.OpenAICodex
  defp openai_websocket_session_module({:openai_codex, _model_id, _provider_opts}), do: ReqLLM.Providers.OpenAICodex
  defp openai_websocket_session_module({:openai_codex, _provider_opts}), do: ReqLLM.Providers.OpenAICodex
  defp openai_websocket_session_module("openai_codex:" <> _model), do: ReqLLM.Providers.OpenAICodex
  defp openai_websocket_session_module(_model), do: ReqLLM.Providers.OpenAI

  defp close_openai_websocket_session do
    case Process.delete(@openai_websocket_session_key) do
      session when is_pid(session) ->
        close_websocket_session(session)

      _ ->
        :ok
    end
  end

  defp close_websocket_session(session) do
    if Process.alive?(session), do: ReqLLM.Streaming.WebSocketSession.close(session)
  catch
    _, _ -> :ok
  end

  defp run_tool_round(%State{} = state, owner, ref, %Config{} = config, context, tool_calls)
       when is_list(tool_calls) do
    effective_tools = state.active_tools || config.tools
    tool_config = %{config | tools: effective_tools}
    agent_module = Map.get(context, :agent_module)

    interceptor_context =
      Map.merge(context, %{iteration: state.iteration, strategy: :react, llm_call_id: state.llm_call_id})

    with {:ok, prepared} <- prepare_tool_calls(tool_calls, agent_module, interceptor_context, effective_tools) do
      pending = Enum.reject(prepared, &(&1.status == :rejected))

      case preflight_tool_calls(pending, context) do
        :ok ->
          state = State.put_pending_tools(state, pending)

          {state, _} =
            Enum.reduce(pending, {state, nil}, fn pending_call, {acc, _} ->
              emit_event(
                acc,
                owner,
                ref,
                :tool_started,
                %{
                  tool_call_id: pending_call.id,
                  tool_name: pending_call.name,
                  arguments: maybe_redact_args(pending_call.arguments, config)
                },
                tool_call_id: pending_call.id,
                tool_name: pending_call.name
              )
            end)

          heartbeat = start_tool_heartbeat(state, owner, ref, config)

          {results, heartbeat_last_seq} =
            try do
              results = execute_tool_batch(pending, tool_config, context, owner, ref)

              # Synchronously stop the heartbeat and learn the highest seq it
              # allocated, so the runner can resume above that range.
              {results, stop_tool_heartbeat(heartbeat)}
            after
              # Crash-safety net: guarantee the heartbeat process is gone even if
              # the tool block raised before the synchronous stop ran.
              kill_tool_heartbeat(heartbeat)
            end

          # Adopt the heartbeat's final seq so the next emitted event is strictly
          # greater than every keepalive (preserves unique + monotonic seqs).
          state = State.adopt_seq(state, heartbeat_last_seq)

          case results do
            {:cancelled, reason} -> throw({:cancelled, state, reason})
            _ -> :ok
          end

          transformed_results =
            prepared
            |> ordered_tool_results(results)
            |> Enum.reduce_while({:ok, state, state.context, []}, fn
              {pending_call, result, attempts, duration_ms}, {:ok, acc, context_acc, result_acc} ->
                case maybe_after_tool_call(agent_module, pending_call, result, interceptor_context) do
                  {outcome, transformed_result} when outcome in [:ok, :reject] ->
                    tool = Map.get(effective_tools, pending_call.name)

                    transformed_result =
                      ToolInvocation.restrict_retries(transformed_result, ToolAdapter.single_attempt?(tool))

                    refs = durable_tool_result_refs(pending_call.name, transformed_result, tool_config.tools)
                    content = Turn.format_tool_result_content(transformed_result)

                    {acc, _} =
                      emit_event(
                        acc,
                        owner,
                        ref,
                        :tool_completed,
                        %{
                          tool_call_id: pending_call.id,
                          tool_name: pending_call.name,
                          result: transformed_result,
                          rejected?: outcome == :reject,
                          attempts: attempts,
                          duration_ms: duration_ms,
                          refs: refs
                        },
                        tool_call_id: pending_call.id,
                        tool_name: pending_call.name
                      )

                    context_acc =
                      AIContext.append_tool_result(context_acc, pending_call.id, pending_call.name, content,
                        refs: normalize_optional_refs(refs)
                      )

                    {:cont,
                     {:ok, acc, context_acc, [{pending_call, transformed_result, attempts, duration_ms} | result_acc]}}

                  {:error, reason} ->
                    {:halt, {:error, acc, reason}}
                end
            end)

          case transformed_results do
            {:ok, state, updated_context, completed_results} ->
              state =
                state
                |> State.put_status(:running)
                |> State.clear_pending_tools()
                |> State.inc_iteration()
                |> Map.put(:context, updated_context)
                |> Map.put(:unresolved_single_attempt_round?, false)

              {state, _token} = emit_checkpoint(state, owner, ref, config, :after_tools)
              {:ok, state, evolve_context_state_snapshot(context, Enum.reverse(completed_results))}

            {:error, state, reason} ->
              {:error, State.put_status(state, :failed), reason, :tool_interceptor}
          end

        {:error, reason} ->
          {:error, State.put_status(state, :failed), reason, :tool_guardrail}
      end
    else
      {:interrupt, interrupt} ->
        {:error, State.put_status(state, :failed), {:interrupt, interrupt}, :tool_interceptor}

      {:error, reason} ->
        {:error, State.put_status(state, :failed), reason, :tool_interceptor}
    end
  end

  defp prepare_tool_calls(tool_calls, agent_module, context, tools) do
    Enum.reduce_while(tool_calls, {:ok, []}, fn tool_call, {:ok, acc} ->
      pending_call = %{PendingToolCall.from_tool_call(tool_call) | action_module: nil}

      case prepare_tool_call(pending_call, tool_call, agent_module, context, tools) do
        {:ok, call} -> {:cont, {:ok, [call | acc]}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:ok, calls} -> {:ok, Enum.reverse(calls)}
      other -> other
    end
  end

  defp prepare_tool_call(pending, tool_call, agent_module, context, tools) do
    case ToolRegistry.fetch(tools, pending.name) do
      {:ok, tool} ->
        if ToolAdapter.entry_id(tool) != nil and tool_call_field(tool_call, :invalid_arguments?, false) == true do
          {:ok, %{pending | status: :rejected, result: Turn.invalid_tool_arguments(pending.name)}}
        else
          resolved = tool_call_from_pending(%{pending | action_module: ToolAdapter.action_module(tool)})

          case ToolInterceptor.before_tool_call(agent_module, resolved, context) do
            {:ok, transformed} -> {:ok, PendingToolCall.from_tool_call(transformed)}
            {:reject, error} -> {:ok, %{pending | status: :rejected, result: {:error, error, []}}}
            other -> other
          end
        end

      :error ->
        {:ok, pending}
    end
  end

  # The task stream is ordered. Reinsert skipped calls by position, without
  # dispatching a task or inventing an execution attempt for them.
  defp ordered_tool_results(prepared, results) when length(prepared) == length(results), do: results

  defp ordered_tool_results(prepared, results) do
    {ordered, []} =
      Enum.map_reduce(prepared, results, fn
        %{status: :rejected} = call, rest -> {{call, call.result, 0, 0}, rest}
        _call, [result | rest] -> {result, rest}
      end)

    ordered
  end

  defp maybe_after_tool_call(_agent_module, %{status: :rejected}, result, _context), do: {:reject, result}

  defp maybe_after_tool_call(agent_module, %{action_module: action_module} = pending_call, result, context)
       when is_atom(action_module) and not is_nil(action_module) do
    ToolInterceptor.after_tool_call(agent_module, tool_call_from_pending(pending_call), result, context)
  end

  defp maybe_after_tool_call(_agent_module, _tool_call, result, _context), do: {:ok, Effects.normalize_result(result)}

  defp tool_call_from_pending(%PendingToolCall{} = pending_call) do
    %{
      id: pending_call.id,
      name: pending_call.name,
      arguments: pending_call.arguments,
      action_module: pending_call.action_module
    }
  end

  defp run_pending_tool_round(%State{} = state, owner, ref, %Config{} = config, context) do
    run_tool_round(
      State.put_status(state, :awaiting_tools),
      owner,
      ref,
      config,
      context,
      Enum.map(state.pending_tool_calls, fn
        %PendingToolCall{} = call -> tool_call_from_pending(call)
        %{} = call -> call
      end)
    )
  end

  defp preflight_tool_calls(tool_calls, context) when is_list(tool_calls) and is_map(context) do
    Enum.reduce_while(tool_calls, :ok, fn tool_call, :ok ->
      case maybe_apply_tool_guardrail_callback(
             %{
               tool_name: tool_call_field(tool_call, :name, ""),
               tool_call_id: tool_call_field(tool_call, :id, ""),
               arguments: tool_call_field(tool_call, :arguments, %{}),
               context: context
             },
             context
           ) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, reason}}

        {:interrupt, interrupt} ->
          {:halt, {:error, {:interrupt, interrupt}}}
      end
    end)
  end

  defp preflight_tool_calls(_tool_calls, _context), do: :ok

  defp tool_call_field(tool_call, key, default) when is_map(tool_call) do
    Map.get(tool_call, key, Map.get(tool_call, Atom.to_string(key), default))
  end

  defp maybe_apply_tool_guardrail_callback(tool_call, context) when is_map(context) do
    callback = context[:__tool_guardrail_callback__]

    case callback do
      fun when is_function(fun, 1) -> fun.(tool_call)
      _ -> :ok
    end
  rescue
    error ->
      {:error, {:tool_guardrail_callback_failed, Exception.message(error)}}
  end

  defp evolve_context_state_snapshot(context, results) when is_map(context) and is_list(results) do
    case current_state_snapshot(context) do
      {:ok, snapshot} ->
        updated_snapshot =
          Enum.reduce(results, snapshot, fn
            {_pending_call, result, _attempts, _duration_ms}, acc ->
              apply_state_effects(acc, result)

            {:error, _reason}, acc ->
              acc

            _other, acc ->
              acc
          end)

        Map.put(context, :state, updated_snapshot)

      :error ->
        context
    end
  end

  defp evolve_context_state_snapshot(context, _results), do: context

  defp current_state_snapshot(context) when is_map(context) do
    case context[:state] do
      %{} = snapshot -> {:ok, snapshot}
      _ -> :error
    end
  end

  defp build_runtime_context(context, %State{} = state, %Config{} = config) when is_map(context) do
    context
    |> Turn.clear_tool_entry_id()
    |> Map.put_new(:request_id, state.request_id)
    |> Map.put_new(:run_id, state.run_id)
    |> Map.put_new(:effect_policy, config.effect_policy)
    |> Map.put_new(:observability, config.observability)
  end

  defp build_runtime_context(_context, %State{} = state, %Config{} = config) do
    build_runtime_context(%{}, state, config)
  end

  defp apply_state_effects(snapshot, result) when is_map(snapshot) do
    {_status, _payload, effects} = Effects.normalize_result(result)

    Enum.reduce(effects, snapshot, fn
      %Jido.Agent.StateOp.SetState{attrs: attrs}, acc when is_map(attrs) ->
        AgentState.merge(acc, attrs)

      %Jido.Agent.StateOp.ReplaceState{state: new_state}, _acc when is_map(new_state) ->
        new_state

      %Jido.Agent.StateOp.DeleteKeys{keys: keys}, acc when is_list(keys) ->
        Map.drop(acc, keys)

      %Jido.Agent.StateOp.SetPath{path: path, value: value}, acc when is_list(path) ->
        put_in_path(acc, path, value)

      %Jido.Agent.StateOp.DeletePath{path: path}, acc when is_list(path) ->
        delete_in_path(acc, path)

      _other, acc ->
        acc
    end)
  end

  defp apply_state_effects(snapshot, _result), do: snapshot

  defp put_in_path(map, [key], value) when is_map(map), do: Map.put(map, key, value)

  defp put_in_path(map, [key | rest], value) when is_map(map) do
    nested =
      case Map.get(map, key) do
        %{} = current -> current
        _ -> %{}
      end

    Map.put(map, key, put_in_path(nested, rest, value))
  end

  defp put_in_path(map, _path, _value), do: map

  defp delete_in_path(map, [key]) when is_map(map), do: Map.delete(map, key)

  defp delete_in_path(map, [key | rest]) when is_map(map) do
    case Map.get(map, key) do
      %{} = nested ->
        Map.put(map, key, delete_in_path(nested, rest))

      _ ->
        map
    end
  end

  defp delete_in_path(map, _path), do: map

  defp execute_tool_batch([], _config, _context, _owner, ref), do: tool_batch_result([], ref)

  defp execute_tool_batch(pending, %Config{tools: tools, tool_exec: tool_exec} = config, context, owner, ref) do
    work =
      Enum.map(pending, fn call ->
        tool = Map.get(tools, call.name)
        {call, tool, Config.tool_policy(tool, tool_exec)}
      end)

    coordinator = self()
    cancelled = :atomics.new(1, [])
    active? = fn -> :atomics.get(cancelled, 1) == 0 and Process.alive?(coordinator) end
    supervisor = Jido.Exec.Supervisors.task_supervisor([])

    # Keep the batch alive on cancellation so active Exec calls can reap their callbacks.
    batch =
      Task.Supervisor.async_nolink(supervisor, fn ->
        work
        |> Task.async_stream(
          fn item ->
            result = run_tool_slot(item, context, active?, supervisor)

            if config.stream_timeout_ms == 0 and active?.(), do: notify_progress(owner, ref)
            result
          end,
          ordered: true,
          max_concurrency: tool_exec.concurrency,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)
      end)

    await_tool_batch(batch, ref, cancelled)
  end

  defp run_tool_slot({call, nil, _policy}, _context, _active?, _supervisor) do
    {call, {:error, %{type: :unknown_tool, message: "Tool '#{call.name}' not found"}, []}, 1, 0}
  end

  defp run_tool_slot({call, tool, policy} = work, context, active?, supervisor) do
    budget = Config.tool_budget_ms(policy)
    deadline = monotonic_ms() + budget

    deadline =
      case context do
        %{__jido_deadline_ms__: inherited} when is_integer(inherited) -> min(deadline, inherited)
        _ -> deadline
      end

    context = Map.put(context, :__jido_deadline_ms__, deadline)
    context = if call.id != "", do: Map.put(context, :tool_call_id, call.id), else: context

    cond do
      not active?.() ->
        nil

      deadline <= monotonic_ms() ->
        tool_worker_timeout(work, 0, 0)

      true ->
        opts = [
          timeout: policy.timeout_ms,
          max_retries: 0,
          telemetry_metadata: %{
            call_id: call.id,
            tool_call_id: call.id,
            tool_interceptor: context[:agent_module]
          }
        ]

        execute = fn guard_opts -> safe_execute_tool(call, tool, context, guard_opts ++ opts) end
        execute_tool_with_retries(work, context, active?, supervisor, execute, 1)
    end
  end

  defp tool_worker_timeout({call, _tool, policy}, budget, attempt) do
    error =
      Error.error_envelope(
        :timeout,
        "Tool execution timed out",
        %{tool_name: call.name, timeout_ms: budget},
        not policy.single_attempt?
      )

    {call, {:error, error, []}, attempt, budget}
  end

  defp await_tool_batch(%Task{ref: task_ref} = batch, ref, cancelled) do
    receive do
      {^task_ref, results} ->
        Task.ignore(batch)
        tool_batch_result(results, ref)

      {:react_cancel, ^ref, reason} ->
        :atomics.put(cancelled, 1, 1)
        Task.ignore(batch)
        {:cancelled, reason}

      {:DOWN, ^task_ref, :process, _pid, reason} ->
        exit(reason)
    end
  end

  defp tool_batch_result(results, ref) do
    receive do
      {:react_cancel, ^ref, reason} -> {:cancelled, reason}
    after
      0 -> results
    end
  end

  defp tool_worker_error({call, tool, _policy}, reason, attempt) do
    details = %{tool_name: call.name}

    details =
      if is_nil(ToolAdapter.entry_id(tool)) do
        reason = inspect(reason)
        Logger.error("tool task failure", reason: reason)
        Map.put(details, :reason, reason)
      else
        details
      end

    error = Error.error_envelope(:task_exit, "Tool task exited", details)
    {call, {:error, error, []}, attempt, 0}
  end

  defp execute_tool_with_retries({call, _tool, policy} = work, context, active?, supervisor, execute, attempt) do
    start_ms = monotonic_ms()
    remaining = max(context.__jido_deadline_ms__ - start_ms, 0)

    case Turn.guard_validation(supervisor, remaining, execute, active?) do
      {:ok, result} ->
        duration_ms = max(monotonic_ms() - start_ms, 0)

        retry? =
          attempt <= policy.max_retries and Error.retryable?(result) and active?.() and
            ToolInvocation.retry_fits_deadline?(policy.retry_backoff_ms, context)

        if retry? and policy.retry_backoff_ms > 0, do: Process.sleep(policy.retry_backoff_ms)

        if retry? and active?.() and ToolInvocation.retry_fits_deadline?(0, context) do
          execute_tool_with_retries(work, context, active?, supervisor, execute, attempt + 1)
        else
          {call, result, attempt, duration_ms}
        end

      nil ->
        tool_worker_timeout(work, remaining, attempt)

      {:exit, reason} ->
        tool_worker_error(work, reason, attempt)
    end
  end

  defp finalize(%State{} = state, owner, ref) do
    send(owner, {:react_runner, ref, :done})
    state
  end

  defp complete_run(%State{} = state, owner, ref, %Config{} = config, termination_reason, runtime_context) do
    with {:ok, state} <- finalize_output(state, owner, ref, config, runtime_context) do
      {state, _} =
        emit_terminal_event(state, owner, ref, config, :request_completed, %{
          result: state.result,
          termination_reason: termination_reason,
          usage: state.usage,
          output: state.output
        })

      {:ok, state}
    end
  end

  defp finalize_output(%State{} = state, _owner, _ref, %Config{output: nil}, _runtime_context), do: {:ok, state}

  defp finalize_output(%State{} = state, owner, ref, %Config{output: %Output{} = output} = config, runtime_context) do
    {state, _} = emit_output_event(state, owner, ref, :output_started, output, :started, state.result, attempt: 0)

    case Output.parse(output, state.result) do
      {:ok, parsed} ->
        meta = Output.meta(output, :validated, state.result, attempt: 0)

        {state, _} =
          emit_output_event(state, owner, ref, :output_validated, output, :validated, parsed, attempt: 0)

        {:ok, state |> State.put_result(parsed) |> State.put_output(meta)}

      {:error, reason} ->
        repair_or_fail_output(state, owner, ref, config, output, runtime_context, state.result, reason, 1)
    end
  end

  defp repair_or_fail_output(
         state,
         owner,
         ref,
         config,
         %Output{on_validation_error: :repair, retries: retries} = output,
         runtime_context,
         raw,
         reason,
         attempt
       )
       when attempt <= retries do
    {state, _} =
      emit_output_event(state, owner, ref, :output_repair, output, :repair, raw,
        attempt: attempt,
        validation_error: reason
      )

    case output_context(state, config, runtime_context, raw, reason) do
      {:ok, context} ->
        case Output.repair(output, raw, reason, context) do
          {:ok, parsed} ->
            meta = Output.meta(output, :repaired, raw, attempt: attempt, validation_error: reason)

            {state, _} =
              emit_output_event(state, owner, ref, :output_validated, output, :validated, parsed, attempt: attempt)

            {:ok, state |> State.put_result(parsed) |> State.put_output(meta)}

          {:error, repair_reason} ->
            repair_or_fail_output(
              state,
              owner,
              ref,
              config,
              output,
              runtime_context,
              raw,
              repair_reason,
              attempt + 1
            )
        end

      {:error, transform_reason} ->
        fail_output(state, owner, ref, output, raw, transform_reason, attempt, :request_transform)
    end
  end

  defp repair_or_fail_output(
         state,
         owner,
         ref,
         _config,
         %Output{} = output,
         _runtime_context,
         raw,
         reason,
         attempt
       ) do
    fail_output(state, owner, ref, output, raw, reason, max(attempt - 1, 0), :output_validation)
  end

  defp fail_output(state, owner, ref, output, raw, reason, attempt, error_type) do
    meta = Output.meta(output, :error, raw, attempt: attempt, error: reason)

    {state, _} =
      emit_output_event(state, owner, ref, :output_failed, output, :error, raw,
        attempt: attempt,
        error: reason
      )

    {:error, State.put_output(state, meta), reason, error_type}
  end

  defp emit_output_event(%State{} = state, owner, ref, kind, %Output{} = output, status, raw, opts) do
    data =
      output
      |> Output.meta(status, raw, opts)
      |> Map.put(:schema_summary, output_schema_summary(output))

    emit_event(state, owner, ref, kind, data)
  end

  defp output_context(%State{} = state, %Config{} = config, runtime_context, raw, reason) do
    base_context = %{
      model: config.model,
      llm_opts: Config.llm_opts(config),
      user_message: latest_query(state),
      messages: state.context |> AIContext.to_messages() |> Output.repair_messages(reason),
      request_id: state.request_id,
      run_id: state.run_id
    }

    base_request = Output.repair_request(raw, reason, base_context)

    with {:ok, request} <- maybe_transform_request(base_request, state, config, runtime_context),
         {:ok, messages} <- normalize_request_messages(request) do
      context =
        base_context
        |> Map.put(:model, Map.get(request, :model, config.model))
        |> Map.put(:messages, messages)
        |> Map.put(:llm_opts, request.llm_opts)

      repair_request = Output.repair_request(raw, reason, context)

      {:ok, Map.merge(context, Map.take(repair_request, [:model, :messages, :llm_opts]))}
    end
  end

  defp output_schema_summary(%Output{} = output) do
    schema = Output.json_schema(output)

    %{
      schema_kind: output.schema_kind,
      required: Map.get(schema, "required", Map.get(schema, :required, [])),
      properties:
        schema
        |> Map.get("properties", Map.get(schema, :properties, %{}))
        |> Map.keys()
    }
  rescue
    _ -> %{schema_kind: output.schema_kind}
  end

  defp emit_checkpoint(%State{} = state, owner, ref, %Config{} = config, reason)
       when reason in [:after_llm, :after_tools, :terminal] do
    Process.put(runtime_state_key(ref), state)
    token = Token.issue(state, config)

    emit_event(state, owner, ref, :checkpoint, %{
      token: token,
      reason: reason
    })
    |> then(fn {updated, _event} -> {updated, token} end)
  end

  defp emit_terminal_event(state, owner, ref, config, kind, data) do
    # Request streams stop at the terminal event. Send the final checkpoint
    # first so it reaches the consumer before the request drops its sink.
    {state, _token} = emit_checkpoint(state, owner, ref, config, :terminal)
    emit_event(state, owner, ref, kind, data)
  end

  defp emit_event(%State{} = state, owner, ref, kind, data, extra \\ %{}) do
    {state, seq} = State.bump_seq(state)

    event =
      Event.new(%{
        seq: seq,
        run_id: state.run_id,
        request_id: state.request_id,
        iteration: state.iteration,
        kind: kind,
        llm_call_id: fetch_extra(extra, :llm_call_id, state.llm_call_id),
        tool_call_id: fetch_extra(extra, :tool_call_id),
        tool_name: fetch_extra(extra, :tool_name),
        data: data
      })

    # The coordinator's catch clause cannot see state passed through nested
    # calls. Retain the latest event state so an exception does not restart
    # sequence numbers or discard completed turns in the failure checkpoint.
    Process.put(runtime_state_key(ref), state)
    send(owner, {:react_runner, ref, :event, event})
    {state, event}
  end

  defp next_event(_owner, %{done?: true} = state), do: {:halt, state}

  defp next_event(_owner, %{done?: false, down?: true, ref: ref} = state) do
    receive do
      {:react_stream_cancel, _reason} ->
        next_event(nil, state)

      {:react_runner, ^ref, :stream_control, control} ->
        next_event(nil, apply_stream_control(state, control))

      {:react_runner, ^ref, :progress} ->
        next_event(nil, state)

      {:react_runner, ^ref, :event, event} ->
        yield_event(event, state)

      {:react_runner, ^ref, :done} ->
        {:halt, %{state | done?: true}}
    after
      0 ->
        {:halt, %{state | done?: true}}
    end
  end

  defp next_event(_owner, %{ref: ref} = state) do
    receive_timeout_ms = Map.get(state, :receive_timeout_ms, 30_000)

    receive do
      {:react_stream_cancel, reason} ->
        next_event(nil, request_stream_cancel(state, reason))

      {:react_runner, ^ref, :stream_control, control} ->
        next_event(nil, apply_stream_control(state, control))

      {:react_runner, ^ref, :progress} ->
        next_event(nil, state)

      {:react_runner, ^ref, :event, event} ->
        yield_event(event, state)

      {:react_runner, ^ref, :done} ->
        {:halt, %{state | done?: true}}

      {:DOWN, monitor_ref, :process, _pid, _reason} when monitor_ref == state.monitor_ref ->
        next_event(nil, %{state | down?: true})
    after
      receive_timeout_ms ->
        event =
          state.event_cursor
          |> Map.update!(:seq, &(&1 + 1))
          |> Map.put(:kind, :request_failed)
          |> Map.put(:data, %{error: :stream_timeout, error_type: :stream_timeout, timeout_ms: receive_timeout_ms})
          |> Event.new()

        {[event], %{state | done?: true}}
    end
  end

  defp yield_event(event, state) do
    cursor = Map.take(event, [:seq, :run_id, :request_id, :iteration, :llm_call_id])
    terminal? = Jido.AI.Request.Stream.terminal_kind?(event.kind)
    {[event], %{state | event_cursor: cursor, done?: terminal?}}
  end

  defp notify_progress(owner, ref) do
    send(owner, {:react_runner, ref, :progress})
    :ok
  end

  # Periodic keepalive during tool execution: tools produce no stream events
  # while they run, which would starve a consumer that set a short
  # `stream_event_timeout_ms` on the request stream enumerable. Emitting a real
  # `:keepalive` event keeps BOTH idle layers (runner `next_event/2` and
  # `Jido.AI.Request.Stream`) alive without affecting tool semantics. Opt-in via
  # `tool_heartbeat_ms` (0 = disabled).
  #
  # The heartbeat runs in a separate process because the runner is blocked inside
  # `Task.async_stream` for the whole tool window and cannot allocate seqs itself.
  # The runner does NOT emit any event during that window, so the seq range
  # `[base + 1, ..]` is exclusively the heartbeat's: it allocates a fresh,
  # strictly-increasing seq per keepalive (never reusing a value), and on stop
  # reports the highest seq it reached so the runner can resume above it via
  # `State.adopt_seq/2`. This keeps every event seq unique and monotonic.
  defp start_tool_heartbeat(%State{} = state, owner, ref, %Config{} = config) do
    case Config.tool_heartbeat_ms(config) do
      interval when is_integer(interval) and interval > 0 ->
        template = %{
          run_id: state.run_id,
          request_id: state.request_id,
          iteration: state.iteration
        }

        base_seq = state.seq
        spawn_link(fn -> tool_heartbeat_loop(owner, ref, interval, base_seq, template) end)

      _ ->
        nil
    end
  end

  # Synchronously stop the heartbeat and return the highest seq it allocated
  # (or `nil` when there was no heartbeat). The handshake guarantees the
  # heartbeat has emitted its last keepalive before the runner resumes, so the
  # reconciled seq covers every keepalive in flight.
  defp stop_tool_heartbeat(nil), do: nil

  defp stop_tool_heartbeat(pid) when is_pid(pid) do
    Process.unlink(pid)
    send(pid, {:stop, self()})

    receive do
      {:heartbeat_stopped, ^pid, last_seq} -> last_seq
    after
      1_000 ->
        Process.exit(pid, :kill)
        nil
    end
  end

  defp kill_tool_heartbeat(nil), do: :ok

  defp kill_tool_heartbeat(pid) when is_pid(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    :ok
  end

  defp tool_heartbeat_loop(owner, ref, interval, seq, template) do
    receive do
      {:stop, from} ->
        send(from, {:heartbeat_stopped, self(), seq})
        :ok
    after
      interval ->
        next_seq = seq + 1

        event =
          Event.new(%{
            seq: next_seq,
            run_id: template.run_id,
            request_id: template.request_id,
            iteration: template.iteration,
            kind: :keepalive,
            data: %{source: :tool_execution}
          })

        send(owner, {:react_runner, ref, :event, event})
        tool_heartbeat_loop(owner, ref, interval, next_seq, template)
    end
  end

  defp cleanup(_owner, %{pid: pid} = state) when is_pid(pid) do
    state = request_stream_cancel(state, :stream_halted)
    await_runner_shutdown(state)
    Process.demonitor(state.monitor_ref, [:flush])
    flush_stream_messages(state.ref)
    :ok
  end

  defp flush_stream_messages(ref) do
    receive do
      {:react_runner, ^ref, _, _} -> flush_stream_messages(ref)
      {:react_runner, ^ref, _} -> flush_stream_messages(ref)
    after
      0 -> :ok
    end
  end

  defp start_task(fun, opts) do
    case Keyword.get(opts, :task_supervisor) do
      task_sup when is_pid(task_sup) ->
        Task.Supervisor.start_child(task_sup, fun)

      task_sup when is_atom(task_sup) and not is_nil(task_sup) ->
        case Process.whereis(task_sup) do
          pid when is_pid(pid) ->
            Task.Supervisor.start_child(task_sup, fun)

          _ ->
            Task.start(fun)
        end

      _ ->
        Task.start(fun)
    end
  end

  defp initial_state_opts(opts) do
    opts
    |> Keyword.take([:request_id, :run_id, :name])
  end

  defp latest_query(%State{} = state) do
    case Enum.find(state.context.entries, &(&1.role == :user)) do
      %{role: :user, content: content} when is_binary(content) -> content
      %{role: :user, content: content} when is_list(content) -> Query.summarize(content)
      _ -> ""
    end
  end

  defp append_query(%State{} = state, query, opts) when (is_binary(query) or is_list(query)) and is_list(opts) do
    context = AIContext.append_user(state.context, query, name: Keyword.get(opts, :name))
    %{state | context: context, status: :running, updated_at_ms: now_ms()}
  end

  defp maybe_thinking_opt(nil), do: []
  defp maybe_thinking_opt(""), do: []
  defp maybe_thinking_opt(thinking), do: [thinking: thinking]

  defp assistant_context_opts(%Turn{} = turn) do
    turn.thinking_content
    |> maybe_thinking_opt()
    |> maybe_put_assistant_context_opt(:reasoning_details, turn.reasoning_details)
  end

  defp maybe_put_assistant_context_opt(opts, _key, nil), do: opts
  defp maybe_put_assistant_context_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp apply_stream_accumulator(%Turn{} = turn, %State{} = state) do
    turn
    |> maybe_put_accumulated_text(state.streaming_text)
    |> maybe_put_accumulated_thinking(state.streaming_thinking)
  end

  defp apply_stream_accumulator(%Turn{} = turn, _state), do: turn

  defp maybe_put_accumulated_text(%Turn{type: :final_answer, text: text} = turn, accumulated)
       when text in [nil, ""] and is_binary(accumulated) and accumulated != "" do
    %{turn | text: accumulated}
  end

  defp maybe_put_accumulated_text(turn, _accumulated), do: turn

  defp maybe_put_accumulated_thinking(%Turn{thinking_content: thinking} = turn, accumulated)
       when thinking in [nil, ""] and is_binary(accumulated) and accumulated != "" do
    %{turn | thinking_content: accumulated}
  end

  defp maybe_put_accumulated_thinking(turn, _accumulated), do: turn

  defp maybe_put_stream_usage(%Turn{usage: usage} = turn, _incoming) when is_map(usage) and map_size(usage) > 0,
    do: turn

  defp maybe_put_stream_usage(%Turn{} = turn, incoming) do
    case normalize_stream_usage(incoming) do
      %{} = usage when map_size(usage) > 0 -> %{turn | usage: usage}
      _ -> turn
    end
  end

  defp normalize_stream_usage(%{} = usage) do
    normalized = Usage.normalize(usage) || usage
    Usage.with_token_counts(normalized) || normalized
  end

  defp normalize_stream_usage(_usage), do: nil

  defp stream_response_usage(stream_response) do
    case ReqLLM.StreamResponse.usage(stream_response) do
      %{} = usage when map_size(usage) > 0 -> usage
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp maybe_note_owner_signal(true, _owner, _ref, _last_owner_signal_ms, _interval_ms), do: monotonic_ms()

  defp maybe_note_owner_signal(false, owner, ref, last_owner_signal_ms, interval_ms) do
    current_ms = monotonic_ms()

    if current_ms - last_owner_signal_ms >= interval_ms do
      notify_progress(owner, ref)
      current_ms
    else
      last_owner_signal_ms
    end
  end

  defp progress_interval_ms(%Config{} = config) do
    max(1, div(Config.stream_timeout(config), 2))
  end

  defp visible_chunk?(%ReqLLM.StreamChunk{type: :content, text: text}, trace_cfg), do: delta_captured?(text, trace_cfg)
  defp visible_chunk?(%ReqLLM.StreamChunk{type: :thinking, text: text}, trace_cfg), do: delta_captured?(text, trace_cfg)
  defp visible_chunk?(%ReqLLM.StreamChunk{type: :tool_call}, trace_cfg), do: trace_cfg[:capture_deltas?] == true

  defp visible_chunk?(%{__struct__: ReqLLM.StreamChunk, type: :content_part} = chunk, trace_cfg) do
    trace_cfg[:capture_deltas?] == true and match?({:ok, _content_part}, Turn.stream_content_part(chunk))
  end

  defp visible_chunk?(_chunk, _trace_cfg), do: false

  defp delta_captured?(text, trace_cfg), do: trace_cfg[:capture_deltas?] == true and is_binary(text) and text != ""

  defp stream_process_opts(owner, ref, trace_cfg, state_key, usage_key, heartbeat_interval_ms, model) do
    []
    |> Keyword.put(:on_chunk, fn chunk ->
      note_stream_chunk_activity(chunk, state_key, usage_key, owner, ref, trace_cfg, heartbeat_interval_ms)
      maybe_emit_content_part_delta(chunk, state_key, owner, ref, trace_cfg, model)
    end)
    |> maybe_put_stream_callback(trace_cfg, :on_result, fn text ->
      emit_stream_delta(state_key, owner, ref, :content, text, model)
    end)
    |> maybe_put_stream_callback(trace_cfg, :on_thinking, fn text ->
      emit_stream_delta(state_key, owner, ref, :thinking, text, model)
    end)
    |> maybe_put_stream_callback(trace_cfg, :on_tool_call, fn chunk ->
      emit_stream_delta(state_key, owner, ref, :tool_call, chunk.name || "", model)
    end)
  end

  defp maybe_put_stream_callback(opts, trace_cfg, callback_key, callback_fun) do
    case trace_cfg[:capture_deltas?] do
      true -> Keyword.put(opts, callback_key, callback_fun)
      _ -> opts
    end
  end

  defp maybe_emit_content_part_delta(chunk, state_key, owner, ref, trace_cfg, model) do
    with true <- trace_cfg[:capture_deltas?] == true,
         {:ok, content_part} <- Turn.stream_content_part(chunk) do
      emit_stream_delta(state_key, owner, ref, :content_part, content_part, model)
    else
      _other -> :ok
    end
  end

  defp emit_stream_delta(_state_key, _owner, _ref, _chunk_type, text, _model) when text in [nil, ""], do: :ok

  defp emit_stream_delta(state_key, owner, ref, chunk_type, text, model) do
    update_stream_state(state_key, fn
      %State{} = current_state ->
        current_state = append_stream_delta(current_state, chunk_type, text)

        {next_state, _} =
          emit_event(current_state, owner, ref, :llm_delta, %{
            chunk_type: chunk_type,
            delta: text,
            model: Jido.AI.model_label(model)
          })

        next_state

      other ->
        other
    end)

    :ok
  end

  defp append_stream_delta(%State{} = state, :content, text) when is_binary(text) do
    %{state | streaming_text: state.streaming_text <> text, updated_at_ms: now_ms()}
  end

  defp append_stream_delta(%State{} = state, :thinking, text) when is_binary(text) do
    %{state | streaming_thinking: state.streaming_thinking <> text, updated_at_ms: now_ms()}
  end

  defp append_stream_delta(%State{} = state, _chunk_type, _text), do: state

  defp runtime_state_key(ref), do: {__MODULE__, :runtime_state, ref}
  defp stream_state_key(ref), do: {__MODULE__, :stream_state, ref}
  defp stream_usage_key(ref), do: {__MODULE__, :stream_usage, ref}
  defp stream_signal_key(ref), do: {__MODULE__, :stream_signal, ref}

  defp note_stream_chunk_activity(chunk, state_key, usage_key, owner, ref, trace_cfg, heartbeat_interval_ms) do
    record_stream_chunk_usage(chunk, usage_key)

    case current_stream_state(state_key, nil) do
      %State{} = current_state -> check_cancel!(current_state, ref)
      _ -> :ok
    end

    last_owner_signal_ms = Process.get(stream_signal_key(ref), monotonic_ms())

    last_owner_signal_ms =
      maybe_note_owner_signal(
        visible_chunk?(chunk, trace_cfg),
        owner,
        ref,
        last_owner_signal_ms,
        heartbeat_interval_ms
      )

    Process.put(stream_signal_key(ref), last_owner_signal_ms)
    :ok
  end

  defp record_stream_chunk_usage(%ReqLLM.StreamChunk{metadata: metadata}, usage_key) when is_map(metadata) do
    case Map.get(metadata, :usage) || Map.get(metadata, "usage") do
      %{} = usage ->
        updated = merge_stream_usage(Process.get(usage_key, %{}), usage)
        Process.put(usage_key, updated)

      _ ->
        :ok
    end

    :ok
  end

  defp record_stream_chunk_usage(_chunk, _usage_key), do: :ok

  defp merge_stream_usage(existing, incoming) do
    normalized_existing = normalize_stream_usage(existing) || %{}
    normalized_incoming = normalize_stream_usage(incoming) || %{}

    Map.merge(normalized_existing, normalized_incoming)
    |> Map.merge(max_token_counts(normalized_existing, normalized_incoming))
  end

  defp max_token_counts(existing, incoming) do
    existing_counts = Usage.token_counts(existing)
    incoming_counts = Usage.token_counts(incoming)

    %{
      input_tokens: max(existing_counts.input_tokens, incoming_counts.input_tokens),
      output_tokens: max(existing_counts.output_tokens, incoming_counts.output_tokens),
      total_tokens: max(existing_counts.total_tokens, incoming_counts.total_tokens)
    }
  end

  defp current_stream_state(state_key, default) do
    Process.get(state_key, default)
  end

  defp current_stream_usage(usage_key) do
    case Process.get(usage_key) do
      %{} = usage when map_size(usage) > 0 -> usage
      _ -> nil
    end
  end

  defp update_stream_state(state_key, update_fun) when is_function(update_fun, 1) do
    current_state = Process.get(state_key)
    next_state = update_fun.(current_state)
    Process.put(state_key, next_state)
    next_state
  end

  defp maybe_redact_args(arguments, %Config{} = config) do
    case config.observability[:redact_tool_args?] do
      true -> Jido.AI.Observe.sanitize_sensitive(arguments)
      _ -> arguments
    end
  end

  defp check_cancel!(%State{} = state, ref) do
    receive do
      {:react_cancel, ^ref, reason} -> throw({:cancelled, state, reason})
    after
      0 -> :ok
    end
  end

  defp maybe_continue_after_final_answer(%State{} = state, owner, ref, %Config{} = config, runtime_context) do
    case seal_pending_input_server_if_empty(config) do
      :pending ->
        case drain_pending_input(state, owner, ref, config) do
          {:ok, state} ->
            state =
              state
              |> State.put_status(:running)
              |> State.put_result(nil)
              |> State.inc_iteration()

            {:continue, state}

          {:error, state, reason} ->
            {:error, state, {:pending_input_server, reason}, :runtime}
        end

      :sealed ->
        case complete_run(state, owner, ref, config, :final_answer, runtime_context) do
          {:ok, state} -> {:complete, state}
          {:error, state, reason, error_type} -> {:error, state, reason, error_type}
        end

      {:error, reason} ->
        {:error, state, {:pending_input_server, reason}, :runtime}
    end
  end

  defp drain_pending_input(%State{} = state, _owner, _ref, %Config{pending_input_server: nil}),
    do: {:ok, state}

  defp drain_pending_input(%State{} = state, owner, ref, %Config{pending_input_server: server}) do
    case PendingInputServer.drain_result(server) do
      {:ok, items} ->
        next_state =
          Enum.reduce(items, state, fn item, acc ->
            refs = normalize_optional_refs(item[:refs])
            next_context = AIContext.append_user(acc.context, item.content, name: item[:name], refs: refs)
            next_state = %{acc | context: next_context}

            {next_state, _} =
              emit_event(next_state, owner, ref, :input_injected, %{
                input_id: item.id,
                content: item.content,
                name: item[:name],
                source: item.source,
                refs: refs,
                at_ms: item.at_ms
              })

            next_state
          end)

        {:ok, next_state}

      {:error, reason} ->
        {:error, state, reason}
    end
  end

  # Returns :ok for tool-call turns and accepted terminal responses.
  # Rejects blank terminal responses when the provider reported a non-success
  # finish reason so we do not emit a phantom assistant turn or checkpoint it.
  defp validate_terminal_response(%Turn{} = turn) do
    cond do
      Turn.needs_tools?(turn) ->
        :ok

      Turn.result(turn) != "" ->
        :ok

      invalid_blank_terminal_finish_reason?(turn.finish_reason) ->
        {:error, {:incomplete_response, turn.finish_reason}}

      true ->
        :ok
    end
  end

  defp invalid_blank_terminal_finish_reason?(reason) when reason in [nil, :stop, :tool_calls], do: false
  defp invalid_blank_terminal_finish_reason?(_reason), do: true

  defp fail_run(%State{} = state, owner, ref, %Config{} = config, reason, error_type) do
    seal_pending_input_server(config)

    state
    |> State.put_status(:failed)
    |> State.put_error(reason)
    |> then(fn failed ->
      {failed, _} =
        emit_terminal_event(failed, owner, ref, config, :request_failed, %{
          error: reason,
          error_type: error_type,
          usage: failed.usage
        })

      failed
    end)
  end

  defp seal_pending_input_server(%Config{pending_input_server: nil}), do: :ok
  defp seal_pending_input_server(%Config{pending_input_server: server}), do: PendingInputServer.seal(server)

  defp seal_pending_input_server_if_empty(%Config{pending_input_server: nil}), do: :sealed

  defp seal_pending_input_server_if_empty(%Config{pending_input_server: server}) do
    PendingInputServer.seal_if_empty(server)
  end

  defp normalize_optional_refs(refs) when refs == %{}, do: nil
  defp normalize_optional_refs(%{} = refs), do: refs
  defp normalize_optional_refs(_), do: nil

  defp durable_tool_result_refs("load_skill", result, %{"load_skill" => LoadSkill}) do
    case Effects.normalize_result(result) do
      {:ok, payload, _effects} when is_map(payload) ->
        durable_skill_refs(payload)

      _ ->
        %{}
    end
  end

  defp durable_tool_result_refs(_tool_name, _result, _tools), do: %{}

  defp durable_skill_refs(payload) do
    name = Map.get(payload, :name, Map.get(payload, "name"))
    instructions = Map.get(payload, :instructions, Map.get(payload, "instructions"))

    if is_binary(name) and is_binary(instructions) do
      %{durable: true, kind: :skill_activation, skill_name: name}
    else
      %{}
    end
  end

  defp fetch_extra(extra, key, default \\ nil)

  defp fetch_extra(extra, key, default) when is_map(extra) do
    Map.get(extra, key, default)
  end

  defp fetch_extra(extra, key, default) when is_list(extra) do
    Keyword.get(extra, key, default)
  end

  defp request_stream_cancel(%{cancel_sent?: true} = state, _reason), do: state

  defp request_stream_cancel(%{pid: pid, ref: ref} = state, reason) when is_pid(pid) do
    case Process.alive?(pid) do
      true -> send(pid, {:react_cancel, ref, reason})
      _ -> :ok
    end

    state
    |> maybe_capture_stream_control()
    |> invoke_stream_cancel()
    |> Map.put(:cancel_sent?, true)
  end

  defp request_stream_cancel(state, _reason) do
    state
    |> maybe_capture_stream_control()
    |> invoke_stream_cancel()
    |> Map.put(:cancel_sent?, true)
  end

  defp announce_stream_control(owner, ref, stream_response) do
    case stream_cancel_fun(stream_response) do
      cancel_fun when is_function(cancel_fun, 0) ->
        send(owner, {:react_runner, ref, :stream_control, %{cancel: cancel_fun}})

      _ ->
        :ok
    end

    :ok
  end

  defp apply_stream_control(state, %{cancel: cancel_fun}) when is_function(cancel_fun, 0) do
    %{state | stream_cancel: cancel_fun}
  end

  defp apply_stream_control(state, _control), do: state

  defp maybe_capture_stream_control(%{stream_cancel: cancel_fun} = state) when is_function(cancel_fun, 0), do: state

  defp maybe_capture_stream_control(%{ref: ref} = state) do
    receive do
      {:react_runner, ^ref, :stream_control, control} ->
        apply_stream_control(state, control)
    after
      @stream_control_wait_ms ->
        state
    end
  end

  defp invoke_stream_cancel(%{stream_cancelled?: true} = state), do: state

  defp invoke_stream_cancel(%{stream_cancel: cancel_fun} = state) when is_function(cancel_fun, 0) do
    try do
      _ = cancel_fun.()
    catch
      _, _ -> :ok
    end

    %{state | stream_cancelled?: true}
  end

  defp invoke_stream_cancel(state), do: state

  defp await_runner_shutdown(%{pid: pid, monitor_ref: monitor_ref}) when is_pid(pid) do
    case Process.alive?(pid) do
      true ->
        receive do
          {:DOWN, ^monitor_ref, :process, ^pid, _reason} ->
            :ok
        after
          @cleanup_wait_ms ->
            Process.exit(pid, :kill)

            receive do
              {:DOWN, ^monitor_ref, :process, ^pid, _reason} -> :ok
            after
              @cleanup_wait_ms -> :ok
            end
        end

      _ ->
        :ok
    end
  end

  defp await_runner_shutdown(_state), do: :ok

  defp stream_cancel_fun(%{cancel: cancel_fun}) when is_function(cancel_fun, 0), do: cancel_fun
  defp stream_cancel_fun(_stream_response), do: nil

  defp safe_execute_tool(call, tool, context, opts) do
    Turn.execute_tool(call.name, tool, call.arguments, context, opts)
  rescue
    error ->
      if is_nil(ToolAdapter.entry_id(tool)),
        do: {:error, %{type: :exception, error: Exception.message(error), exception_type: error.__struct__}, []},
        else: {:error, Error.error_envelope(:execution_error, "Tool execution failed", %{tool_name: call.name}), []}
  catch
    kind, reason ->
      if is_nil(ToolAdapter.entry_id(tool)),
        do: {:error, %{type: :caught, kind: kind, error: inspect(reason)}, []},
        else: {:error, Error.error_envelope(:execution_error, "Tool execution failed", %{tool_name: call.name}), []}
  end

  defp now_ms, do: System.system_time(:millisecond)
  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  # Tool call maps may arrive with atom or string keys depending on the
  # provider adapter, so we check both.
  defp tool_call_signature(tool_calls) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(fn tc ->
      name = Map.get(tc, :name, "")
      args = Map.get(tc, :arguments, "")
      "#{name}:#{inspect(args)}"
    end)
    |> Enum.sort()
    |> Enum.join("|")
  end
end
