defmodule Jido.AI.Directive.ExecRuntimeTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Jido.AI.Directive.{LLMEmbed, LLMGenerate, LLMStream, ToolExec}
  alias Jido.AI.TestSupport.DirectiveExec, as: DirectiveSupport
  alias Jido.AgentServer.DirectiveExec

  defmodule DummyAction do
  end

  defmodule IdentityAction do
    use Jido.Action,
      name: "identity_action",
      description: "Reports Action invocation identity",
      schema: Zoi.object(%{})

    @impl true
    def on_before_validate_params(%{observer: _} = params) do
      observer = params.observer |> String.to_charlist() |> :erlang.list_to_pid()
      send(observer, {:directive_validation, self()})

      receive do
        :release -> {:ok, params}
      end
    end

    def on_before_validate_params(params), do: {:ok, params}

    @impl true
    def run(_params, context) do
      send(context.test_pid, {:action_identity, context.tool_call_id})

      if context[:tool_entry_id] do
        remaining = context.__jido_deadline_ms__ - System.monotonic_time(:millisecond)
        send(context.test_pid, {:catalog_dispatch, context.tool_entry_id, remaining})
      end

      count = Agent.get_and_update(context.attempts, &{&1, &1 + 1})

      cond do
        count == 0 and context[:hold?] ->
          send(context.test_pid, {:action_worker, self()})

          receive do
            :release -> {:ok, %{}}
          end

        context[:business_error?] ->
          {:error, Jido.Action.Error.execution_error("Task exited: request declined", %{retry: false})}

        count == 0 and is_map_key(context, :retryable_timeout) ->
          {:error, Jido.Action.Error.timeout_error("Retry via Exec")}

        count == 0 ->
          {:error, :transient_error}

        true ->
          {:ok, Map.take(context, [:tool_call_id, :call_id, :origin])}
      end
    end
  end

  setup :set_mimic_from_context

  setup do
    Mimic.copy(Jido.AI.Turn)
    :ok
  end

  defp attach_llm_complete_probe(call_id) do
    test_pid = self()
    handler_id = "directive-llm-complete-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:jido, :ai, :llm, :complete],
        fn _event, measurements, metadata, _config ->
          if metadata[:llm_call_id] == call_id do
            send(test_pid, {:llm_complete, call_id, measurements, metadata})
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp assert_ok_result({:ok, value, []}), do: value
  defp assert_error_result({:error, error, []}), do: error

  defp content_part_chunk(content_part) do
    ReqLLM.StreamChunk.meta(%{})
    |> Map.put(:type, :content_part)
    |> Map.put(:content_part, content_part)
  end

  describe "LLMGenerate DirectiveExec" do
    test "emits usage and llm response signals on success" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM.Generation, :generate_text, fn model, messages, opts ->
        assert model == Jido.AI.resolve_model(:fast)
        assert [%{role: :system, content: "Keep it brief"}, %{role: :user, content: "hello"}] = messages
        assert opts[:receive_timeout] == 321

        {:ok,
         %{
           message: %{content: "hello world", tool_calls: nil},
           finish_reason: :stop,
           usage: %{
             "prompt_tokens" => "2",
             "completion_tokens" => 3,
             "cache_creation_input_tokens" => "1",
             "cache_read_input_tokens" => 2
           }
         }}
      end)

      directive =
        LLMGenerate.new!(%{
          id: "llm_gen_ok",
          model_alias: :fast,
          system_prompt: "Keep it brief",
          context: [%{role: :user, content: "hello"}],
          timeout: 321,
          metadata: %{observability: %{emit_telemetry?: true}, request_id: "req_llm_gen_ok"}
        })

      attach_llm_complete_probe("llm_gen_ok")
      state = DirectiveSupport.state_with_supervisor(supervisor)

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      usage_signal = DirectiveSupport.assert_signal_cast("ai.usage")
      assert usage_signal.data.call_id == "llm_gen_ok"
      assert usage_signal.data.total_tokens == 5
      assert usage_signal.data.metadata.cache_creation_input_tokens == 1
      assert usage_signal.data.metadata.cache_read_input_tokens == 2

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert response_signal.data.call_id == "llm_gen_ok"
      assert %Jido.AI.Turn{text: "hello world"} = assert_ok_result(response_signal.data.result)

      assert response_signal.data.metadata == %{
               origin: :directive,
               operation: :generate_text,
               request_id: "req_llm_gen_ok",
               run_id: "req_llm_gen_ok"
             }

      assert_receive {:llm_complete, "llm_gen_ok", measurements, metadata}
      assert measurements.input_tokens == 2
      assert measurements.output_tokens == 3
      assert measurements.total_tokens == 5
      assert metadata.usage.input_tokens == 2
      assert metadata.usage.output_tokens == 3
      assert metadata.usage.total_tokens == 5
    end

    test "returns sync ok with supervisor error envelope when task cannot start" do
      Mimic.copy(Task.Supervisor)

      Mimic.stub(Task.Supervisor, :start_child, fn _task_supervisor, _fun ->
        {:error, :cannot_start_task}
      end)

      state = DirectiveSupport.state_with_supervisor(self())

      directive =
        LLMGenerate.new!(%{
          id: "llm_gen_supervisor_error",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hi"}]
        })

      assert {:ok, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :supervisor, retryable?: true} = assert_error_result(response_signal.data.result)
    end

    test "converts generate_text exceptions into error envelopes" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM.Generation, :generate_text, fn _model, _messages, _opts ->
        raise "boom"
      end)

      directive =
        LLMGenerate.new!(%{
          id: "llm_gen_raise",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :llm_error, message: "LLM request failed"} = assert_error_result(response_signal.data.result)
    end
  end

  describe "LLMEmbed DirectiveExec" do
    test "emits embed result on success" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM.Embedding, :embed, fn model, texts, opts ->
        assert model == "openai:text-embedding-3-small"
        assert texts == ["a", "b"]
        assert opts[:dimensions] == 3
        assert opts[:receive_timeout] == 250
        {:ok, [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]]}
      end)

      directive =
        LLMEmbed.new!(%{
          id: "embed_ok",
          model: "openai:text-embedding-3-small",
          texts: ["a", "b"],
          dimensions: 3,
          timeout: 250
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      embed_signal = DirectiveSupport.assert_signal_cast("ai.embed.result")
      assert embed_signal.data.call_id == "embed_ok"
      assert {:ok, %{count: 2, embeddings: _embeddings}} = embed_signal.data.result
    end

    test "returns sync ok with supervisor error envelope when task cannot start" do
      Mimic.copy(Task.Supervisor)

      Mimic.stub(Task.Supervisor, :start_child, fn _task_supervisor, _fun ->
        {:error, :cannot_start_task}
      end)

      state = DirectiveSupport.state_with_supervisor(self())

      directive =
        LLMEmbed.new!(%{
          id: "embed_supervisor_error",
          model: "openai:text-embedding-3-small",
          texts: "hello"
        })

      assert {:ok, ^state} = DirectiveExec.exec(directive, nil, state)

      embed_signal = DirectiveSupport.assert_signal_cast("ai.embed.result")
      assert {:error, %{type: :supervisor}} = embed_signal.data.result
    end

    test "converts embed exceptions into error envelopes" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM.Embedding, :embed, fn _model, _texts, _opts ->
        raise "embed boom"
      end)

      directive =
        LLMEmbed.new!(%{
          id: "embed_raise",
          model: "openai:text-embedding-3-small",
          texts: "hello"
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      embed_signal = DirectiveSupport.assert_signal_cast("ai.embed.result")

      assert {:error, %{exception: "embed boom", type: RuntimeError, error_type: :unknown}} =
               embed_signal.data.result
    end
  end

  describe "LLMStream DirectiveExec" do
    test "emits deltas, usage, and final response on successful stream processing" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
      image = ReqLLM.Message.ContentPart.image(<<1, 2, 3>>, "image/png")

      Mimic.copy(ReqLLM.StreamResponse)

      Mimic.stub(ReqLLM, :stream_text, fn model, messages, opts ->
        assert model == Jido.AI.resolve_model(:fast)
        assert [%{role: :system, content: "Keep it brief"}, %{role: :user, content: "hello"}] = messages
        assert opts[:receive_timeout] == 321
        {:ok, :stream_response}
      end)

      Mimic.stub(ReqLLM.StreamResponse, :process_stream, fn :stream_response, callbacks ->
        callbacks[:on_chunk].(content_part_chunk(image))
        callbacks[:on_thinking].("thinking chunk")
        callbacks[:on_result].("content chunk")

        {:ok,
         %{
           message: %{content: "hello world"},
           usage: %{"promptTokenCount" => "2", "candidatesTokenCount" => 3}
         }}
      end)

      Mimic.stub(Jido.AI.Turn, :from_response, fn response, model: model ->
        assert model == Jido.AI.resolve_model(:fast)
        %Jido.AI.Turn{text: response.message.content, usage: response.usage}
      end)

      directive =
        LLMStream.new!(%{
          id: "llm_stream_ok",
          model_alias: :fast,
          system_prompt: "Keep it brief",
          context: [%{role: :user, content: "hello"}],
          timeout: 321,
          metadata: %{observability: %{emit_telemetry?: true}, request_id: "req_llm_stream_ok"}
        })

      attach_llm_complete_probe("llm_stream_ok")
      state = DirectiveSupport.state_with_supervisor(supervisor)

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal_1 = DirectiveSupport.assert_signal_cast("ai.llm.delta")
      signal_2 = DirectiveSupport.assert_signal_cast("ai.llm.delta")
      signal_3 = DirectiveSupport.assert_signal_cast("ai.llm.delta")

      signals = [signal_1, signal_2, signal_3]

      assert Enum.sort_by(Enum.map(signals, & &1.data.chunk_type), &Atom.to_string/1) == [
               :content,
               :content_part,
               :thinking
             ]

      assert Enum.find(signals, &(&1.data.chunk_type == :content_part)).data.delta == image

      usage_signal = DirectiveSupport.assert_signal_cast("ai.usage")
      assert usage_signal.data.call_id == "llm_stream_ok"
      assert usage_signal.data.total_tokens == 5

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %Jido.AI.Turn{text: "hello world"} = assert_ok_result(response_signal.data.result)

      assert_receive {:llm_complete, "llm_stream_ok", measurements, metadata}
      assert measurements.input_tokens == 2
      assert measurements.output_tokens == 3
      assert measurements.total_tokens == 5
      assert metadata.usage.input_tokens == 2
      assert metadata.usage.output_tokens == 3
      assert metadata.usage.total_tokens == 5
    end

    test "does not emit usage signal when stream usage is nil" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.copy(ReqLLM.StreamResponse)

      Mimic.stub(ReqLLM, :stream_text, fn _model, _messages, _opts ->
        {:ok, :stream_response}
      end)

      Mimic.stub(ReqLLM.StreamResponse, :process_stream, fn :stream_response, callbacks ->
        callbacks[:on_result].("content chunk")
        {:ok, %{message: %{content: "no usage"}}}
      end)

      Mimic.stub(Jido.AI.Turn, :from_response, fn response, _opts ->
        %Jido.AI.Turn{text: response.message.content, usage: nil}
      end)

      directive =
        LLMStream.new!(%{
          id: "llm_stream_no_usage",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      assert DirectiveSupport.assert_signal_cast("ai.llm.delta").data.chunk_type == :content
      refute_receive {:"$gen_cast", {:signal, %Jido.Signal{type: "ai.usage"}}}, 100

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %Jido.AI.Turn{text: "no usage"} = assert_ok_result(response_signal.data.result)
    end

    test "returns error envelope when stream processing returns error" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.copy(ReqLLM.StreamResponse)

      Mimic.stub(ReqLLM, :stream_text, fn _model, _messages, _opts ->
        {:ok, :stream_response}
      end)

      Mimic.stub(ReqLLM.StreamResponse, :process_stream, fn :stream_response, _callbacks ->
        {:error, :bad_stream}
      end)

      directive =
        LLMStream.new!(%{
          id: "llm_stream_process_error",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :llm_error, message: "bad_stream"} = assert_error_result(response_signal.data.result)
    end

    test "returns error envelope when stream_text fails" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM, :stream_text, fn _model, _messages, _opts ->
        {:error, :network}
      end)

      directive =
        LLMStream.new!(%{
          id: "llm_stream_start_error",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :llm_error, message: "network"} = assert_error_result(response_signal.data.result)
    end

    test "converts thrown values into catch error envelopes" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(ReqLLM, :stream_text, fn _model, _messages, _opts ->
        throw(:boom)
      end)

      directive =
        LLMStream.new!(%{
          id: "llm_stream_throw",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :llm_error, message: "LLM request failed"} = assert_error_result(response_signal.data.result)
    end

    test "returns sync ok with supervisor error envelope when task cannot start" do
      Mimic.copy(Task.Supervisor)

      Mimic.stub(Task.Supervisor, :start_child, fn _task_supervisor, _fun ->
        {:error, :cannot_start_task}
      end)

      state = DirectiveSupport.state_with_supervisor(self())

      directive =
        LLMStream.new!(%{
          id: "llm_stream_supervisor_error",
          model: "openai:gpt-4o-mini",
          context: [%{role: :user, content: "hello"}]
        })

      assert {:ok, ^state} = DirectiveExec.exec(directive, nil, state)

      response_signal = DirectiveSupport.assert_signal_cast("ai.llm.response")
      assert %{type: :supervisor, retryable?: true} = assert_error_result(response_signal.data.result)
    end
  end

  describe "ToolExec DirectiveExec" do
    test "named catalog execution honors the selected entry and never retries a marked failure" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
      attempts = start_supervised!({Agent, fn -> 0 end})

      entry =
        Jido.Action.Catalog.Entry.from_module!(IdentityAction,
          id: "private:directive",
          name: "named_catalog_tool",
          timeout: 65_000,
          metadata: %{single_attempt: true}
        )

      config = %{actions_by_name: %{entry.name => entry}, catalog_tool_timeout_cap_ms: 20_000}
      state = DirectiveSupport.state_with_supervisor(supervisor, %{__strategy__: %{config: config}})

      attrs = %{
        id: "named",
        tool_name: entry.name,
        context: %{test_pid: self(), attempts: attempts, tool_entry_id: "spoof"},
        timeout_ms: 10_000,
        max_retries: 3
      }

      assert {:async, nil, ^state} = DirectiveExec.exec(ToolExec.new!(attrs), nil, state)
      assert_receive {:catalog_dispatch, "private:directive", remaining}, 1_000
      assert remaining in 9_000..10_000
      completed = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{retryable?: false}, []} = completed.data.result
      refute inspect(completed.data.result) =~ entry.id
      assert Agent.get(attempts, & &1) == 1

      directive = ToolExec.new!(Map.put(attrs, :action_module, IdentityAction))
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)
      rejected = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :validation}, []} = rejected.data.result
      assert Agent.get(attempts, & &1) == 1

      state =
        DirectiveSupport.state_with_supervisor(supervisor, %{
          tools: %{entry.name => entry},
          __strategy__: %{config: %{actions_by_name: %{}}}
        })

      assert {:async, nil, ^state} = DirectiveExec.exec(ToolExec.new!(attrs), nil, state)
      excluded = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :not_found}, []} = excluded.data.result
      assert Agent.get(attempts, & &1) == 1
    end

    test "named catalog execution does not retry public business errors that resemble task exits" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
      attempts = start_supervised!({Agent, fn -> 0 end})
      entry = Jido.Action.Catalog.Entry.from_module!(IdentityAction, name: "unmarked_catalog_tool")
      state = DirectiveSupport.state_with_supervisor(supervisor, %{tools: %{entry.name => entry}})

      directive =
        ToolExec.new!(%{
          id: "business",
          tool_name: entry.name,
          context: %{test_pid: self(), attempts: attempts, business_error?: true},
          max_retries: 2
        })

      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)
      completed = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{message: "Task exited: request declined", retryable?: false}, []} = completed.data.result
      assert Agent.get(attempts, & &1) == 1
    end

    for mode <- [:module, :lookup] do
      test "inherits Exec retries with zero native directive retries through #{mode} dispatch" do
        previous = Application.fetch_env(:jido_action, :default_max_retries)
        Application.put_env(:jido_action, :default_max_retries, 1)

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(:jido_action, :default_max_retries, value)
            :error -> Application.delete_env(:jido_action, :default_max_retries)
          end
        end)

        supervisor = DirectiveSupport.start_task_supervisor!()
        on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
        attempts = start_supervised!({Agent, fn -> 0 end})
        context = %{test_pid: self(), attempts: attempts, retryable_timeout: true}

        attrs = %{id: "native-inherited", tool_name: IdentityAction.name(), context: context}

        attrs =
          if unquote(mode) == :module,
            do: Map.merge(attrs, %{action_module: IdentityAction, timeout_ms: 1_000}),
            else: attrs

        directive = ToolExec.new!(attrs)
        state = DirectiveSupport.state_with_supervisor(supervisor, %{tools: %{IdentityAction.name() => IdentityAction}})

        assert directive.max_retries == 0
        assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

        assert %{data: %{result: {:ok, %{tool_call_id: "native-inherited"}, []}}} =
                 DirectiveSupport.assert_signal_cast("ai.tool.result")

        assert Agent.get(attempts, & &1) == 2
      end

      test "passes stable native identity to a real Action across retries through #{mode} dispatch" do
        supervisor = DirectiveSupport.start_task_supervisor!()
        on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
        attempts = start_supervised!({Agent, fn -> 0 end})
        context = %{test_pid: self(), attempts: attempts, origin: :test, call_id: "caller", tool_call_id: "stale"}

        attrs = %{id: "native", tool_name: IdentityAction.name(), context: context, max_retries: 1, retry_backoff_ms: 0}
        attrs = if unquote(mode) == :module, do: Map.put(attrs, :action_module, IdentityAction), else: attrs
        directive = ToolExec.new!(attrs)
        state = DirectiveSupport.state_with_supervisor(supervisor, %{tools: %{IdentityAction.name() => IdentityAction}})

        assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)
        started = DirectiveSupport.assert_signal_cast("ai.tool.started")
        assert_receive {:action_identity, "native"}, 5_000
        assert_receive {:action_identity, "native"}, 5_000
        completed = DirectiveSupport.assert_signal_cast("ai.tool.result")
        assert started.data.call_id == "native"
        assert completed.data.call_id == "native"
        assert completed.data.result == {:ok, %{tool_call_id: "native", call_id: "caller", origin: :test}, []}
        assert directive.context.tool_call_id == "stale"
      end
    end

    test "emits successful tool_result for direct module execution" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(Jido.AI.Turn, :execute_module, fn module, params, context, opts ->
        assert module == DummyAction
        assert params == %{"value" => 7}
        assert context == %{origin: :test, tool_call_id: "tool_ok"}
        assert get_in(opts, [:telemetry_metadata, :tool_call_id]) == "tool_ok"
        assert get_in(opts, [:telemetry_metadata, :call_id]) == "tool_ok"
        {:ok, %{value: 8}, []}
      end)

      directive =
        ToolExec.new!(%{
          id: "tool_ok",
          tool_name: "dummy",
          action_module: DummyAction,
          arguments: %{"value" => 7},
          context: %{origin: :test}
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert signal.data.call_id == "tool_ok"
      assert signal.data.tool_name == "dummy"
      assert signal.data.result == {:ok, %{value: 8}, []}

      assert signal.data.metadata == %{
               operation: :tool_execute,
               origin: :worker_runtime
             }
    end

    test "passes the directive timeout_ms through to Turn execution" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.stub(Jido.AI.Turn, :execute_module, fn _module, _params, _context, opts ->
        # Without threading, Turn falls back to its own 30s default and can
        # kill an action whose directive granted a larger budget.
        assert Keyword.get(opts, :timeout) == 120_000
        {:ok, %{value: :ok}, []}
      end)

      directive =
        ToolExec.new!(%{
          id: "tool_timeout_threaded",
          tool_name: "dummy",
          action_module: DummyAction,
          timeout_ms: 120_000
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert signal.data.result == {:ok, %{value: :ok}, []}
    end

    test "a native directive timeout prevents a second dispatch by Exec" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
      attempts = start_supervised!({Agent, fn -> 0 end})

      directive =
        ToolExec.new!(%{
          id: "tool_timeout",
          tool_name: IdentityAction.name(),
          action_module: IdentityAction,
          context: %{test_pid: self(), attempts: attempts, hold?: true},
          timeout_ms: 100
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :timeout, retryable?: true}, []} = signal.data.result
      assert signal.data.metadata.operation == :tool_execute
      assert_received {:action_worker, worker}
      refute Process.alive?(worker)
      assert Agent.get(attempts, & &1) == 1
    end

    test "an explicit native directive timeout also bounds blocked validation" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)
      attempts = start_supervised!({Agent, fn -> 0 end})

      directive =
        ToolExec.new!(%{
          id: "blocked-validation",
          tool_name: IdentityAction.name(),
          action_module: IdentityAction,
          arguments: %{observer: self() |> :erlang.pid_to_list() |> List.to_string()},
          context: %{test_pid: self(), attempts: attempts},
          timeout_ms: 100
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)
      assert_receive {:directive_validation, worker}, 1_000

      try do
        assert %{data: %{result: {:error, %{type: :timeout}, []}}} =
                 DirectiveSupport.assert_signal_cast("ai.tool.result")

        refute Process.alive?(worker)
        assert Agent.get(attempts, & &1) == 0
      after
        send(worker, :release)
      end
    end

    test "retries retryable errors and succeeds on a later attempt" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      key = {__MODULE__, :retryable_attempts}
      :persistent_term.put(key, 0)
      on_exit(fn -> :persistent_term.erase(key) end)

      Mimic.stub(Jido.AI.Turn, :execute, fn _tool_name, _params, context, _opts ->
        assert context.tool_call_id == "tool_retry"
        attempt = :persistent_term.get(key, 0) + 1
        :persistent_term.put(key, attempt)

        if attempt == 1 do
          {:error, %{type: :timeout, message: "timeout", retryable?: true, details: %{}}, []}
        else
          {:ok, %{attempt: attempt}, []}
        end
      end)

      directive =
        ToolExec.new!(%{
          id: "tool_retry",
          tool_name: "dummy",
          max_retries: 1,
          retry_backoff_ms: 0
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert signal.data.result == {:ok, %{attempt: 2}, []}
      assert :persistent_term.get(key) == 2
    end

    test "does not retry non-retryable errors" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      key = {__MODULE__, :non_retryable_attempts}
      :persistent_term.put(key, 0)
      on_exit(fn -> :persistent_term.erase(key) end)

      Mimic.stub(Jido.AI.Turn, :execute, fn _tool_name, _params, _context, _opts ->
        attempt = :persistent_term.get(key, 0) + 1
        :persistent_term.put(key, attempt)

        {:error, %{type: :validation, message: "bad args", retryable?: false, details: %{}}, []}
      end)

      directive =
        ToolExec.new!(%{
          id: "tool_no_retry",
          tool_name: "dummy",
          max_retries: 3,
          retry_backoff_ms: 0
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :validation}, []} = signal.data.result
      assert :persistent_term.get(key) == 1
    end

    test "returns sync ok with supervisor error envelope when task cannot start" do
      Mimic.copy(Task.Supervisor)

      Mimic.stub(Task.Supervisor, :start_child, fn _task_supervisor, _fun ->
        {:error, :cannot_start_task}
      end)

      state = DirectiveSupport.state_with_supervisor(self())

      directive =
        ToolExec.new!(%{
          id: "tool_supervisor_error",
          tool_name: "dummy"
        })

      assert {:ok, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :supervisor}, []} = signal.data.result
      assert signal.data.metadata.operation == :tool_execute
    end

    test "falls back to internal_error signal when tool result signal construction fails" do
      supervisor = DirectiveSupport.start_task_supervisor!()
      on_exit(fn -> DirectiveSupport.stop_task_supervisor(supervisor) end)

      Mimic.copy(Jido.AI.Signal.ToolResult)

      Mimic.stub(Jido.AI.Signal.ToolResult, :new!, fn attrs ->
        case Process.get(:tool_result_build_attempt, 0) do
          0 ->
            Process.put(:tool_result_build_attempt, 1)
            raise "signal build failed"

          _ ->
            Jido.Signal.new!("ai.tool.result", attrs, source: "/ai/strategy")
        end
      end)

      Mimic.stub(Jido.AI.Turn, :execute_module, fn _module, _params, _context, _opts ->
        {:ok, %{value: :ok}, []}
      end)

      directive =
        ToolExec.new!(%{
          id: "tool_signal_fallback",
          tool_name: "dummy",
          action_module: DummyAction
        })

      state = DirectiveSupport.state_with_supervisor(supervisor)
      assert {:async, nil, ^state} = DirectiveExec.exec(directive, nil, state)

      signal = DirectiveSupport.assert_signal_cast("ai.tool.result")
      assert {:error, %{type: :internal_error}, []} = signal.data.result
      assert signal.data.metadata.operation == :tool_execute
    end
  end
end
