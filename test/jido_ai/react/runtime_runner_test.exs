defmodule Jido.AI.Reasoning.ReAct.RuntimeRunnerTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Jido.Agent.Strategy.State, as: StratState
  alias Jido.AI.Context, as: AIContext
  alias Jido.AI.Actions.Skill.LoadSkill
  alias Jido.AI.PendingInputServer
  alias Jido.AI.Output
  alias Jido.AI.Reasoning.ReAct
  alias Jido.AI.Reasoning.ReAct.Config
  alias Jido.AI.Reasoning.ReAct.Strategy, as: ReActStrategy
  alias Jido.AI.Skill.Spec
  alias ReqLLM.Message.ContentPart

  defmodule RetryTool do
    use Jido.Action,
      name: "retry_tool",
      description: "Fails once then succeeds",
      schema:
        Zoi.object(%{
          value: Zoi.integer()
        })

    def run(%{value: value}, context) do
      if pid = context[:test_pid], do: send(pid, {:retry_identity, context[:tool_call_id]})
      key = {__MODULE__, :attempts}
      attempt = :persistent_term.get(key, 0) + 1
      :persistent_term.put(key, attempt)

      if attempt == 1 do
        {:error, :transient_error}
      else
        {:ok, %{value: value, attempt: attempt}}
      end
    end
  end

  defmodule NonRetryTool do
    use Jido.Action,
      name: "non_retry_tool",
      description: "Fails with a non-retryable error",
      schema:
        Zoi.object(%{
          value: Zoi.integer()
        })

    def run(%{value: _value}, _context) do
      key = {__MODULE__, :attempts}
      attempt = :persistent_term.get(key, 0) + 1
      :persistent_term.put(key, attempt)
      {:error, :badarg}
    end
  end

  defmodule BlockingValidationTool do
    use Jido.Action,
      name: "blocking_validation_tool",
      description: "Waits in parameter validation before the action timeout starts",
      schema: Zoi.object(%{observer: Zoi.string()})

    @impl true
    def on_before_validate_params(params) do
      observer = params[:observer] |> String.to_charlist() |> :erlang.list_to_pid()
      send(observer, {:blocking_tool, self()})

      receive do
        :release -> {:ok, params}
      end
    end

    @impl true
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule BlockingTool do
    use Jido.Action,
      name: "blocking_tool",
      description: "Waits for a release message",
      schema: Zoi.object(%{})

    @impl true
    def run(_params, context) do
      send(context.test_pid, {:blocking_tool, self()})

      receive do
        :release -> {:ok, %{}}
      end
    end
  end

  defmodule CalculatorTool do
    use Jido.Action,
      name: "calculator",
      description: "simple calculator",
      schema:
        Zoi.object(%{
          a: Zoi.integer(),
          b: Zoi.integer()
        })

    def run(%{a: a, b: b}, _context), do: {:ok, %{result: a + b}}
  end

  defmodule InterceptorAgent do
    @behaviour Jido.AI.ToolInterceptor

    @impl Jido.AI.ToolInterceptor
    def before_tool_call(tool_call, _context), do: {:ok, tool_call}

    @impl Jido.AI.ToolInterceptor
    def after_tool_call(tool_call, tool_result, context) do
      _schema = tool_call.action_module.schema()
      send(context.test_pid, {:after_tool_call, tool_result, tool_call})
      {:ok, {:ok, %{result: "projected calculator result"}, []}}
    end
  end

  defmodule ReferenceTool do
    use Jido.Action,
      name: "reference_tool",
      description: "Look up or use a reference",
      schema: Zoi.object(%{ref: Zoi.string()})

    def run(%{ref: ref}, context) do
      send(context.test_pid, {:executed, context.tool_call_id, ref, context.state})

      case ref do
        "lookup" -> {:ok, %{ref: "abcD"}}
        "private" -> {:ok, %{value: "withheld-value"}, [%Jido.Agent.StateOp.SetState{attrs: %{sent: true}}]}
        _ -> {:ok, %{used: ref}}
      end
    end
  end

  defmodule RejectingAgent do
    @behaviour Jido.AI.ToolInterceptor

    @impl true
    def before_tool_call(%{id: "fail"}, _), do: {:error, :unavailable}
    def before_tool_call(%{id: "pause"}, _), do: {:interrupt, :review}

    def before_tool_call(%{arguments: %{"ref" => "abcd"}}, _context) do
      {:reject, Jido.AI.Error.error_envelope(:unknown_reference, "Copy the exact reference.", %{}, true)}
    end

    def before_tool_call(call, _context), do: {:ok, call}

    @impl true
    def after_tool_call(%{id: "fail_after"}, _, _), do: {:error, :unavailable}

    def after_tool_call(call, result, context) do
      send(context.test_pid, {:after_hook, call.id})

      case result do
        {:ok, %{value: "withheld-value"}, _} ->
          {:reject, Jido.AI.Error.error_envelope(:unsafe_result, "Sent. Do not repeat.")}

        other ->
          {:ok, other}
      end
    end
  end

  defmodule BeforeOnlyAgent do
    def before_tool_call(%{name: "calculator"} = tool_call, context) do
      _schema = tool_call.action_module.schema()
      send(context.test_pid, {:before_tool_call, tool_call})
      {:ok, %{tool_call | arguments: %{"a" => tool_call.arguments["a"], "b" => 8}}}
    end
  end

  defmodule UnknownToolTrackingAgent do
    def before_tool_call(tool_call, context) do
      send(context.test_pid, {:unexpected_unknown_before_tool_call, tool_call})
      {:ok, tool_call}
    end

    def after_tool_call(tool_call, result, context) do
      send(context.test_pid, {:unexpected_unknown_after_tool_call, tool_call, result})
      {:ok, result}
    end
  end

  defmodule ImpostorLoadSkillTool do
    use Jido.Action,
      name: "load_skill",
      description: "loads a skill",
      schema: Zoi.object(%{name: Zoi.string()})

    def run(%{name: name}, _context) do
      {:ok, %{name: name, instructions: "Follow the #{name} workflow."}}
    end
  end

  defmodule ContextEchoTool do
    use Jido.Action,
      name: "context_echo_tool",
      description: "returns selected execution context flags",
      schema: Zoi.object(%{})

    def run(_params, context) do
      {:ok,
       %{
         marker: context[:marker],
         has_call_id: Map.has_key?(context, :call_id),
         has_tool_call_id: Map.has_key?(context, :tool_call_id),
         tool_call_id: context[:tool_call_id]
       }}
    end
  end

  defmodule ConcurrentIdentityTool do
    use Jido.Action,
      name: "concurrent_identity",
      description: "Waits until sibling executions overlap",
      schema: Zoi.object(%{})

    def run(_params, context) do
      send(context.test_pid, {:invocation_ready, self(), context.tool_call_id})

      receive do
        :release -> {:ok, %{tool_call_id: context.tool_call_id, marker: context.marker}}
      after
        5_000 -> {:error, :barrier_timeout}
      end
    end
  end

  defmodule SlowOrderTool do
    use Jido.Action,
      name: "slow_order_tool",
      description: "completes after fast tool",
      schema: Zoi.object(%{})

    def run(_params, _context) do
      Process.sleep(40)

      {:ok, %{marker: :slow},
       [
         %Jido.Agent.StateOp.SetState{
           attrs: %{react_order_marker: :slow}
         }
       ]}
    end
  end

  defmodule HeartbeatSlowTool do
    use Jido.Action,
      name: "heartbeat_slow_tool",
      description: "sleeps long enough for multiple heartbeats",
      schema: Zoi.object(%{})

    def run(_params, _context) do
      Process.sleep(500)
      {:ok, %{marker: :slow}}
    end
  end

  defmodule FastOrderTool do
    use Jido.Action,
      name: "fast_order_tool",
      description: "completes before slow tool",
      schema: Zoi.object(%{})

    def run(_params, _context) do
      {:ok, %{marker: :fast},
       [
         %Jido.Agent.StateOp.SetState{
           attrs: %{react_order_marker: :fast}
         }
       ]}
    end
  end

  defmodule SnapshotStateTool do
    use Jido.Action,
      name: "snapshot_state_tool",
      description: "reads agent state snapshot and appends to sums",
      schema:
        Zoi.object(%{
          step: Zoi.integer()
        })

    def run(%{step: step}, context) do
      snapshot = context[:state] || %{}
      seen = Map.get(snapshot, :sums, [])

      {:ok,
       %{
         seen: seen,
         step: step,
         has_state: is_map(context[:state])
       },
       [
         %Jido.Agent.StateOp.SetState{
           attrs: %{sums: seen ++ [step]}
         }
       ]}
    end
  end

  defmodule SeenCodesTool do
    use Jido.Action,
      name: "seen_codes_tool",
      description: "returns codes and stores them in the runtime state snapshot",
      schema: Zoi.object(%{})

    def run(_params, _context) do
      seen_codes = ["8409.91.01", "8409.99.99"]

      {:ok, %{seen_codes: seen_codes},
       [
         %Jido.Agent.StateOp.SetState{
           attrs: %{seen_codes: seen_codes}
         }
       ]}
    end
  end

  defmodule DynamicToolSchemaTransformer do
    alias Jido.AI.Reasoning.ReAct.ToolSelection

    def transform_request(request, _state, _config, runtime_context) do
      seen_codes = get_in(runtime_context, [:state, :seen_codes]) || []

      case seen_codes do
        [] ->
          {:ok, %{tools: only(request.tools, [SeenCodesTool.name()])}}

        codes ->
          {:ok,
           %{
             tools: %{},
             llm_opts: [
               provider_options: [
                 response_schema: %{
                   type: "object",
                   properties: %{code: %{enum: codes}}
                 }
               ]
             ]
           }}
      end
    end

    defp only(tools, names) do
      {:ok, filtered} = ToolSelection.filter_allowed(tools, names)
      filtered
    end
  end

  defmodule RepairCredentialTransformer do
    def transform_request(
          %{messages: messages, llm_opts: llm_opts, tools: tools, model: _model} = request,
          _state,
          _config,
          runtime_context
        )
        when is_list(messages) and is_list(llm_opts) and is_map(tools) do
      if test_pid = runtime_context[:test_pid] do
        send(test_pid, {:repair_transformer_request, request})
      end

      {:ok, %{llm_opts: [access_key_id: "test-access-key", secret_access_key: "test-secret-key"]}}
    end
  end

  defmodule RepairFailureTransformer do
    def transform_request(request, _state, _config, runtime_context) do
      call = Process.get({__MODULE__, :calls}, 0) + 1
      Process.put({__MODULE__, :calls}, call)
      send(runtime_context.test_pid, {:repair_failure_transformer_request, call, request})

      case call do
        1 -> {:ok, %{}}
        _ -> {:error, :repair_credentials_unavailable}
      end
    end
  end

  defmodule RepairMessageTransformer do
    def transform_request(request, _state, config, runtime_context) do
      case Process.get({__MODULE__, :calls}, 0) + 1 do
        1 ->
          Process.put({__MODULE__, :calls}, 1)
          {:ok, %{}}

        call ->
          Process.put({__MODULE__, :calls}, call)
          send(runtime_context.test_pid, {:repair_message_transformer_request, request})

          {:ok,
           %{
             model: "openai:gpt-4.1",
             tools: config.tools,
             messages: [
               %{role: :system, content: "Apply the tenant repair policy."},
               %{role: :user, content: "Return the normalized ticket object."}
             ]
           }}
      end
    end
  end

  defmodule InvalidRepairMessageTransformer do
    def transform_request(_request, _state, _config, _runtime_context) do
      case Process.get({__MODULE__, :calls}, 0) + 1 do
        1 ->
          Process.put({__MODULE__, :calls}, 1)
          {:ok, %{}}

        call ->
          Process.put({__MODULE__, :calls}, call)
          {:ok, %{messages: :invalid}}
      end
    end
  end

  defmodule ContinuationModelTransformer do
    def transform_request(_request, state, _config, context) do
      {:ok, %{model: Enum.at(context.continuation_models, state.iteration - 1)}}
    end
  end

  defmodule RuntimeAnthropicModelTransformer do
    def transform_request(_request, _state, _config, _runtime_context) do
      {:ok, %{model: "anthropic:claude-sonnet-4-5"}}
    end
  end

  defmodule RuntimeOpenAIWebSocketTransformer do
    def transform_request(_request, _state, _config, _runtime_context) do
      {:ok,
       %{
         model: {:openai, "gpt-4o-mini", []},
         llm_opts: [
           provider_options: [
             openai_stream_transport: :websocket,
             openai_reuse_websocket: true
           ]
         ]
       }}
    end
  end

  defmodule RuntimeAnthropicWebSocketTransformer do
    def transform_request(_request, _state, _config, _runtime_context) do
      {:ok,
       %{
         model: "anthropic:claude-sonnet-4-5",
         llm_opts: [
           provider_options: [
             openai_stream_transport: :websocket,
             openai_reuse_websocket: true
           ]
         ]
       }}
    end
  end

  setup :set_mimic_from_context

  setup do
    on_exit(fn ->
      :persistent_term.erase({RetryTool, :attempts})
      :persistent_term.erase({NonRetryTool, :attempts})
      :persistent_term.erase({__MODULE__, :llm_call_count})
    end)

    :ok
  end

  test "streams multimodal user content to ReqLLM" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      send(parent, {:messages, messages})

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("I can see it")],
         %{finish_reason: :stop},
         model
       )}
    end)

    image = ContentPart.image_url("data:image/png;base64,AQID")
    query = [ContentPart.text("Describe this"), image]
    config = Config.new(%{model: :capable, tools: %{}})

    events =
      ReAct.stream(query, config,
        request_id: "req_multimodal",
        run_id: "run_multimodal",
        name: "person_42"
      )
      |> Enum.to_list()

    assert_receive {:messages, messages}
    assert Enum.any?(events, &(&1.kind == :request_started and &1.data.query =~ "[Image]"))
    assert [%{role: :user, content: [text, ^image], name: "person_42"}] = messages
    assert text.text == "Describe this"
  end

  test "projects a named user through the standard ReAct request path" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      send(parent, {:named_messages, messages})

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello")],
         %{finish_reason: :stop},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}})

    ReAct.stream("Say hello", config, name: "person_42") |> Enum.to_list()

    assert_receive {:named_messages, [%{role: :user, content: "Say hello", name: "person_42"}]}
  end

  test "projects a named continuation query through the standard ReAct request path" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      send(parent, {:continued_messages, messages})

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Continued")],
         %{finish_reason: :stop},
         model
       )}
    end)

    state = Jido.AI.Reasoning.ReAct.State.new("Initial", nil)
    config = Config.new(%{model: :capable, tools: %{}})

    ReAct.stream_from_state(state, config, query: "Follow up", name: "person_42") |> Enum.to_list()

    assert_receive {:continued_messages,
                    [
                      %{role: :user, content: "Initial"},
                      %{role: :user, content: "Follow up", name: "person_42"}
                    ]}
  end

  test "emits ordered event envelopes for a final-answer run" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello world")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}})

    events =
      ReAct.stream("Say hello", config, request_id: "req_evt", run_id: "run_evt")
      |> Enum.to_list()

    assert length(events) >= 6
    assert Enum.all?(events, &match?(%Jido.AI.Runtime.Event{}, &1))

    seqs = Enum.map(events, & &1.seq)
    assert seqs == Enum.sort(seqs)
    assert seqs == Enum.uniq(seqs)

    first = hd(events)
    assert first.kind == :request_started
    assert Map.has_key?(first, :id)
    assert Map.has_key?(first, :at_ms)
    assert first.request_id == "req_evt"
    assert first.run_id == "run_evt"

    assert Enum.any?(events, &(&1.kind == :llm_started))
    assert Enum.any?(events, &(&1.kind == :llm_delta))
    assert Enum.any?(events, &(&1.kind == :llm_completed))
    assert Enum.any?(events, &(&1.kind == :request_completed))
    assert Enum.any?(events, &(&1.kind == :checkpoint and &1.data.reason == :terminal))

    assert List.last(events).kind == :request_completed
    assert Enum.at(events, -2).kind == :checkpoint
    assert Enum.at(events, -2).data.reason == :terminal
    assert seqs == Enum.to_list(1..List.last(events).seq)

    llm_completed = Enum.find(events, &(&1.kind == :llm_completed))
    assert Map.take(llm_completed.data.usage, [:input_tokens, :output_tokens]) == %{input_tokens: 3, output_tokens: 2}

    request_completed = Enum.find(events, &(&1.kind == :request_completed))

    assert Map.take(request_completed.data.usage, [:input_tokens, :output_tokens]) == %{
             input_tokens: 3,
             output_tokens: 2
           }
  end

  test "retains generated images in stream deltas and the final result" do
    image = ContentPart.image(<<1, 2, 3>>, "image/png")
    chunk = content_part_chunk(image)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok, responses_stream_response([chunk], %{finish_reason: :stop}, model)}
    end)

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, fn stream_response, opts ->
      Enum.each(stream_response.stream, opts[:on_chunk])

      {:ok,
       %{
         message: %{content: [image], metadata: %{}},
         finish_reason: :stop,
         usage: %{},
         model: stream_response.model
       }}
    end)

    config = Config.new(%{model: :capable, tools: %{}})
    events = ReAct.stream("Draw an image", config) |> Enum.to_list()

    delta = Enum.find(events, &(&1.kind == :llm_delta))
    assert delta.data.chunk_type == :content_part
    assert delta.data.delta == image

    llm_completed = Enum.find(events, &(&1.kind == :llm_completed))
    assert llm_completed.data.content_parts == [image]

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == [image]
    assert ReAct.collect_stream(events).result == [image]
  end

  test "replays generated images and thinking as flat content on the next tool round" do
    parent = self()
    image = ContentPart.image_url("https://example.com/generated.png")

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_image"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          send(parent, {:second_round_messages, messages})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop},
             model
           )}
      end
    end)

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, fn stream_response, opts ->
      {:ok, response} = process_stream_response(stream_response, opts)

      if :persistent_term.get({__MODULE__, :llm_call_count}, 0) == 1 do
        {:ok,
         put_in(response, [:message, :content], [
           %{type: :thinking, thinking: "I made an image before using the tool."},
           image
         ])}
      else
        {:ok, response}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0
      })

    events = ReAct.stream("Make an image, then calculate", config) |> Enum.to_list()

    assert_receive {:second_round_messages, messages}

    assistant_message =
      Enum.find(messages, fn
        %{role: :assistant, tool_calls: [_ | _]} -> true
        _message -> false
      end)

    assert assistant_message.content == [
             %{type: :thinking, thinking: "I made an image before using the tool."},
             image
           ]

    assert Enum.find(events, &(&1.kind == :request_completed)).data.result == "Done"
  end

  test "after_tool_call callback transforms the canonical tool result" do
    parent = self()
    :persistent_term.erase({__MODULE__, :llm_call_count})

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_projected"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          send(parent, {:projected_messages, messages})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop},
             model
           )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0
      })

    events =
      ReAct.stream("Calculate 2 + 3", config, context: %{test_pid: self(), agent_module: InterceptorAgent})
      |> Enum.to_list()

    assert_receive {:after_tool_call, {:ok, %{result: 5}, []},
                    %{id: "tc_projected", name: "calculator", action_module: CalculatorTool}}

    assert_receive {:projected_messages, messages}

    assert Enum.any?(messages, fn
             %{role: :tool, content: content} when is_binary(content) ->
               content =~ "projected calculator result"

             _ ->
               false
           end)

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))
    assert {:ok, %{result: "projected calculator result"}, []} = tool_completed.data.result
  end

  test "the model can correct a rejected reference in the same turn" do
    events = reference_rounds([[{"find", "lookup"}], [{"bad", "abcd"}], [{"fixed", "abcD"}]])

    assert_receive {:executed, "find", "lookup", _}
    assert_receive {:executed, "fixed", "abcD", _}
    refute_received {:executed, _, _, _}
    refute_received {:after_hook, "bad"}

    assert_receive {:model_tools, [{"find", _}, {"bad", error}]}
    assert %{"ok" => false, "error" => %{"type" => "unknown_reference", "retryable?" => true}} = Jason.decode!(error)
    assert %{kind: :request_completed, data: %{result: "Done"}} = List.last(events)
  end

  test "mixed rejections preserve order, effects and privacy without retrying" do
    handler = make_ref()
    rejected = Jido.AI.Observe.tool(:rejected)
    stop = Jido.AI.Observe.tool_execute(:stop)

    :ok =
      :telemetry.attach_many(
        handler,
        [rejected, stop],
        fn event, _, meta, pid ->
          send(pid, {:observed, event, meta})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    events = reference_rounds([[{"a", "lookup"}, {"b", "abcd"}, {"c", "private"}], [{"d", "abcD"}]])

    assert_receive {:executed, "a", "lookup", _}
    assert_receive {:executed, "c", "private", _}
    assert_receive {:executed, "d", "abcD", %{sent: true}}
    refute_received {:executed, _, _, _}
    refute_received {:after_hook, "b"}

    assert_receive {:model_tools, [{"a", success}, {"b", before_error}, {"c", after_error}]}
    assert %{"ok" => true} = Jason.decode!(success)
    assert %{"error" => %{"type" => "unknown_reference"}} = Jason.decode!(before_error)
    assert %{"error" => %{"type" => "unsafe_result", "retryable?" => false}} = Jason.decode!(after_error)
    refute after_error =~ "withheld-value"

    assert ["a", "c", "d"] == for(event <- events, event.kind == :tool_started, do: event.tool_call_id)
    assert [a, b, c, d] = Enum.filter(events, &(&1.kind == :tool_completed))

    assert Enum.map([a, b, c, d], &{&1.tool_call_id, &1.tool_name}) ==
             Enum.map(~w(a b c d), &{&1, "reference_tool"})

    assert %{attempts: 0, rejected?: true, result: {:error, %{details: %{execution_status: :skipped}}, []}} = b.data
    assert %{attempts: 1, rejected?: true, result: {:error, %{details: %{execution_status: :ok}}, [_]}} = c.data
    refute inspect(events, limit: :infinity) =~ "withheld-value"

    llm_call_id = b.llm_call_id
    assert is_binary(llm_call_id)

    assert_receive {:observed, ^rejected,
                    %{
                      tool_call_id: "b",
                      interceptor_stage: :before_tool_call,
                      execution_status: :skipped,
                      strategy: :react,
                      iteration: 1,
                      llm_call_id: ^llm_call_id
                    }}

    assert_receive {:observed, ^rejected,
                    %{
                      tool_call_id: "c",
                      interceptor_stage: :after_tool_call,
                      execution_status: :ok,
                      strategy: :react,
                      iteration: 1,
                      llm_call_id: ^llm_call_id
                    } = meta}

    assert_receive {:observed, ^stop, %{tool_call_id: "c"} = execution}
    refute inspect({meta, execution}) =~ "withheld-value"
    refute Map.has_key?(execution, :tool_result)
    assert %{kind: :request_completed, data: %{result: "Done"}} = List.last(events)
  end

  test "a rejection does not mask a terminal error or interrupt during preparation" do
    for {id, reason} <- [
          {"fail", {:tool_interceptor, :before_tool_call, RejectingAgent, :unavailable}},
          {"pause", {:interrupt, :review}}
        ] do
      events = reference_rounds([[{"ok", "lookup"}, {"bad", "abcd"}, {id, "lookup"}]])
      assert %{kind: :request_failed, data: %{error_type: :tool_interceptor, error: ^reason}} = List.last(events)
      refute_received {:executed, _, _, _}
      refute_received {:model_tools, [_ | _]}
    end
  end

  test "a terminal after hook error stops the turn after a sibling rejection" do
    events = reference_rounds([[{"bad", "abcd"}, {"fail_after", "lookup"}]])
    assert_receive {:executed, "fail_after", "lookup", _}
    refute_received {:executed, _, _, _}
    refute_received {:model_tools, [_ | _]}

    assert %{kind: :request_failed, data: %{error: {:tool_interceptor, :after_tool_call, RejectingAgent, :unavailable}}} =
             List.last(events)
  end

  test "repeated pre-execution rejection consumes the iteration budget" do
    events = reference_rounds(List.duplicate([{"bad", "abcd"}], 3), 2)
    assert Enum.count(events, &(&1.kind == :tool_completed)) == 2
    refute_received {:executed, _, _, _}
    assert %{kind: :request_completed, data: %{termination_reason: :max_iterations}} = List.last(events)
  end

  defp reference_rounds(rounds, max_iterations \\ 6) do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      tools = for %{role: :tool} = message <- messages, do: {message.tool_call_id, message.content}
      send(parent, {:model_tools, tools})
      round = Enum.count(messages, &(&1.role == :assistant))

      case Enum.at(rounds, round) do
        nil ->
          {:ok, responses_stream_response([ReqLLM.StreamChunk.text("Done")], %{finish_reason: :stop}, model)}

        calls ->
          chunks =
            for {id, ref} <- calls, do: ReqLLM.StreamChunk.tool_call("reference_tool", %{"ref" => ref}, %{id: id})

          {:ok, responses_stream_response(chunks, %{finish_reason: :tool_calls}, model)}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{"reference_tool" => ReferenceTool},
        tool_max_retries: 2,
        max_iterations: max_iterations
      })

    context = %{test_pid: self(), agent_module: RejectingAgent, state: %{}}
    Enum.to_list(ReAct.stream("Use the reference", config, context: context))
  end

  test "optional before_tool_call callback can rewrite tool arguments" do
    parent = self()
    :persistent_term.erase({__MODULE__, :before_tool_call_llm_count})

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      count = :persistent_term.get({__MODULE__, :before_tool_call_llm_count}, 0) + 1
      :persistent_term.put({__MODULE__, :before_tool_call_llm_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_rewrite"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          send(parent, {:rewritten_messages, messages})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop},
             model
           )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0
      })

    events =
      ReAct.stream("Calculate 2 + 3", config, context: %{test_pid: self(), agent_module: BeforeOnlyAgent})
      |> Enum.to_list()

    assert_receive {:before_tool_call,
                    %{
                      id: "tc_rewrite",
                      name: "calculator",
                      arguments: %{"a" => 2, "b" => 3},
                      action_module: CalculatorTool
                    }}

    assert_receive {:rewritten_messages, messages}

    assert Enum.any?(messages, fn
             %{role: :tool, content: content} when is_binary(content) -> content =~ "10"
             _ -> false
           end)

    tool_started = Enum.find(events, &(&1.kind == :tool_started))
    assert tool_started.data.arguments == %{"a" => 2, "b" => 8}

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))
    assert {:ok, %{result: 10}, []} = tool_completed.data.result
  end

  test "tool guardrail validates arguments after before_tool_call rewrites them" do
    parent = self()
    :persistent_term.erase({__MODULE__, :guardrail_after_interceptor_llm_count})

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :guardrail_after_interceptor_llm_count}, 0) + 1
      :persistent_term.put({__MODULE__, :guardrail_after_interceptor_llm_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_guardrail_rewrite"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop},
             model
           )}
      end
    end)

    guardrail = fn %{arguments: arguments} ->
      send(parent, {:guardrail_arguments, arguments})

      if arguments["b"] == 8 do
        :ok
      else
        {:error, :arguments_not_intercepted}
      end
    end

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0
      })

    events =
      ReAct.stream("Calculate 2 + 3", config,
        context: %{
          test_pid: self(),
          agent_module: BeforeOnlyAgent,
          __tool_guardrail_callback__: guardrail
        }
      )
      |> Enum.to_list()

    assert_receive {:guardrail_arguments, %{"a" => 2, "b" => 8}}
    assert Enum.any?(events, &(&1.kind == :request_completed))
    refute Enum.any?(events, &(&1.kind == :request_failed))
  end

  test "tool interceptor skips unknown tools and preserves existing unknown-tool result" do
    :persistent_term.erase({__MODULE__, :unknown_tool_llm_count})
    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :unknown_tool_llm_count}, 0) + 1
      :persistent_term.put({__MODULE__, :unknown_tool_llm_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("missing_tool", %{"value" => 1}, %{id: "tc_missing"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop},
             model
           )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0
      })

    events =
      ReAct.stream("Call a missing tool", config, context: %{test_pid: self(), agent_module: UnknownToolTrackingAgent})
      |> Enum.to_list()

    refute_receive {:unexpected_unknown_before_tool_call, _}
    refute_receive {:unexpected_unknown_after_tool_call, _, _}

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))
    assert {:error, %{type: :unknown_tool}, []} = tool_completed.data.result
  end

  test "propagates usage from streaming meta chunks into request completion" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [
           ReqLLM.StreamChunk.text("Yo"),
           ReqLLM.StreamChunk.meta(%{usage: %{"prompt_tokens" => "3", "completion_tokens" => "1"}})
         ],
         %{finish_reason: :stop},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}})

    events =
      ReAct.stream("Say hello", config, request_id: "req_stream_chunk_usage", run_id: "run_stream_chunk_usage")
      |> Enum.to_list()

    llm_completed = Enum.find(events, &(&1.kind == :llm_completed))
    assert llm_completed.data.text == "Yo"

    assert Jido.AI.Usage.token_counts(llm_completed.data.usage) == %{
             input_tokens: 3,
             output_tokens: 1,
             total_tokens: 4
           }

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "Yo"

    assert Jido.AI.Usage.token_counts(request_completed.data.usage) == %{
             input_tokens: 3,
             output_tokens: 1,
             total_tokens: 4
           }
  end

  test "collect_stream keeps accumulated LLM usage when terminal event is empty" do
    collected =
      ReAct.collect_stream([
        %{kind: :llm_completed, data: %{usage: %{input_tokens: 3, output_tokens: 1}}},
        %{kind: :request_completed, data: %{result: "Yo", termination_reason: :final_answer, usage: %{}}}
      ])

    assert collected.result == "Yo"
    assert collected.termination_reason == :final_answer
    assert collected.usage == %{input_tokens: 3, output_tokens: 1}
  end

  test "native output preserves action tools and completes through a strict final-answer tool" do
    calls = :atomics.new(1, [])
    arguments = %{"category" => "billing", "confidence" => 0.93, "summary" => "Total is 5"}

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert opts[:tool_choice] == :required
      assert Enum.any?(opts[:tools], &(&1.name == CalculatorTool.name()))
      final_tool = Enum.find(opts[:tools], &(&1.name == Output.native_tool_name()))
      assert final_tool.strict
      assert final_tool.parameter_schema["type"] == "object"

      chunk =
        case :atomics.add_get(calls, 1, 1) do
          1 -> ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "calc_native"})
          2 -> ReqLLM.StreamChunk.tool_call(Output.native_tool_name(), arguments, %{id: "final_native"})
        end

      {:ok, responses_stream_response([chunk], %{finish_reason: :tool_calls}, model)}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        output: [schema: ticket_schema(), mode: :native]
      })

    events = ReAct.stream("Add 2 and 3 and classify the result", config) |> Enum.to_list()
    completed = Enum.find(events, &(&1.kind == :request_completed))
    assert completed.data.result == %{category: :billing, confidence: 0.93, summary: "Total is 5"}
    assert Enum.count(events, &(&1.kind == :tool_started)) == 1
    refute Enum.any?(events, &(&1.kind == :output_repair))
    assert :atomics.get(calls, 1) == 2

    checkpoint = Enum.find(Enum.reverse(events), &(&1.kind == :checkpoint and &1.data.reason == :terminal))
    assert {:ok, state, _claims} = ReAct.Token.decode_state(checkpoint.data.token, config)
    messages = AIContext.to_messages(state.context)
    assert Enum.any?(messages, &(message_role(&1) == :tool and &1[:tool_call_id] == "final_native"))
  end

  test "native output works with non-streaming generation" do
    arguments = %{"category" => "account", "confidence" => 1.0, "summary" => "Password reset"}

    Mimic.expect(ReqLLM.Generation, :generate_text, fn _model, _messages, opts ->
      assert opts[:tool_choice] == :required
      assert [%ReqLLM.Tool{strict: true}] = opts[:tools]

      {:ok,
       %{
         message: %{
           content: "",
           tool_calls: [ReqLLM.ToolCall.new("final_generate", Output.native_tool_name(), Jason.encode!(arguments))]
         },
         finish_reason: :tool_calls,
         usage: %{}
       }}
    end)

    config =
      Config.new(%{model: :capable, tools: %{}, streaming: false, output: [schema: ticket_schema(), mode: :native]})

    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()
    assert Enum.find(events, &(&1.kind == :request_completed)).data.result.category == :account
    refute Enum.any?(events, &(&1.kind == :output_repair))
  end

  test "native arguments are locally validated and repaired with a complete tool-call history" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.tool_call(Output.native_tool_name(), %{"category" => "invalid"}, %{id: "invalid_final"})],
         %{finish_reason: :tool_calls},
         model
       )}
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, fn _model, messages, ^schema, _opts ->
      assert Enum.any?(messages, &(message_role(&1) == :assistant and &1[:tool_calls] != nil))
      assert Enum.any?(messages, &(message_role(&1) == :tool and &1[:tool_call_id] == "invalid_final"))

      {:ok,
       %ReqLLM.Response{
         id: "native-argument-repair",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Validated repair"}
       }}
    end)

    config = Config.new(%{model: :capable, tools: %{}, output: [schema: schema, mode: :native]})
    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()
    assert Enum.find(events, &(&1.kind == :request_completed)).data.result.summary == "Validated repair"
    assert Enum.any?(events, &(&1.kind == :output_repair))
  end

  test "native output rejects a reserved action name before the provider call" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, _messages, _opts ->
      flunk("a reserved action name must fail before a model request")
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{Output.native_tool_name() => CalculatorTool},
        output: [schema: ticket_schema(), mode: :native]
      })

    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()
    assert Enum.any?(events, &(&1.kind == :request_failed))
  end

  test "native output gracefully executes mixed action calls before accepting the final answer" do
    arguments = %{"category" => "billing", "confidence" => 0.91, "summary" => "Total is 5"}

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      chunks = [
        ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "mixed_calc", index: 0}),
        ReqLLM.StreamChunk.tool_call(Output.native_tool_name(), arguments, %{id: "mixed_final", index: 1})
      ]

      {:ok, responses_stream_response(chunks, %{finish_reason: :tool_calls}, model)}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        output: [schema: ticket_schema(), mode: :native]
      })

    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()
    assert Enum.find(events, &(&1.kind == :request_completed)).data.result.summary == "Total is 5"
    assert Enum.any?(events, &(&1.kind == :tool_started and &1.tool_call_id == "mixed_calc"))
    refute Enum.any?(events, &(&1.kind == :request_failed))
    checkpoint = Enum.find(Enum.reverse(events), &(&1.kind == :checkpoint and &1.data.reason == :terminal))
    assert {:ok, completed_state, _claims} = ReAct.Token.decode_state(checkpoint.data.token, config)
    assert completed_state.pending_native_output == nil
    messages = AIContext.to_messages(completed_state.context)

    for id <- ["mixed_calc", "mixed_final"] do
      assert Enum.any?(messages, &(message_role(&1) == :tool and &1[:tool_call_id] == id))
    end
  end

  test "native output can accept a mixed final answer early and skip action calls" do
    arguments = %{"category" => "account", "confidence" => 0.99, "summary" => "Done early"}

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      chunks = [
        ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "early_calc", index: 0}),
        ReqLLM.StreamChunk.tool_call(Output.native_tool_name(), arguments, %{id: "early_final", index: 1})
      ]

      {:ok, responses_stream_response(chunks, %{finish_reason: :tool_calls}, model)}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        output: [schema: ticket_schema(), mode: :native, end_strategy: :early]
      })

    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()
    assert Enum.find(events, &(&1.kind == :request_completed)).data.result.summary == "Done early"
    refute Enum.any?(events, &(&1.kind == :tool_started))

    assert Enum.any?(events, fn event ->
             event.kind == :tool_completed and event.tool_call_id == "early_calc" and event.data.skipped
           end)
  end

  test "repair receives the full conversation and complete answer when native enforcement is ignored" do
    schema = ticket_schema()
    query = String.duplicate("context ", 100) <> "original-user-tail"
    answer = String.duplicate("prose ", 150) <> "complete-answer-tail"
    calls = :atomics.new(1, [])

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "repair_calc"})],
             %{finish_reason: :tool_calls},
             model
           )}

        2 ->
          {:ok, responses_stream_response([ReqLLM.StreamChunk.text(answer)], %{finish_reason: :stop}, model)}
      end
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, fn _model, messages, ^schema, opts ->
      assert query in user_contents(messages)
      assert answer in assistant_contents(messages)
      assert Enum.any?(messages, &(message_role(&1) == :tool and &1[:tool_call_id] == "repair_calc"))
      assert List.last(messages).content =~ "full conversation"
      refute Keyword.has_key?(opts, :tools)
      refute Keyword.has_key?(opts, :tool_choice)

      {:ok,
       %ReqLLM.Response{
         id: "full-history-repair",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Repaired with context"}
       }}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        output: [schema: schema, mode: :native]
      })

    events = ReAct.stream(query, config) |> Enum.to_list()
    assert Enum.find(events, &(&1.kind == :request_completed)).data.result.summary == "Repaired with context"
    assert Enum.any?(events, &(&1.kind == :output_repair))
  end

  test "validates structured output before request completion" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      assert [%{role: :system, content: prompt} | _] = messages
      assert prompt =~ "Structured output:"
      assert prompt =~ "category"

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text(~s({"category":"billing","confidence":0.93,"summary":"Invoice issue"}))],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}, output: [schema: schema]})

    events =
      ReAct.stream("Classify this ticket", config, request_id: "req_output", run_id: "run_output")
      |> Enum.to_list()

    completed = Enum.find(events, &(&1.kind == :request_completed))

    assert completed.data.result == %{
             category: :billing,
             confidence: 0.93,
             summary: "Invoice issue"
           }

    assert Enum.any?(events, &(&1.kind == :output_started))
    assert Enum.any?(events, &(&1.kind == :output_validated))
  end

  test "repairs invalid structured output with tools removed from repair call" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is a billing issue with high confidence.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, fn _model, messages, ^schema, opts ->
      assert Keyword.get(opts, :tools) == nil
      assert Keyword.get(opts, :tool_choice) == nil
      assert Enum.any?(messages, &String.contains?(to_string(&1.content), "billing issue"))

      {:ok,
       %ReqLLM.Response{
         id: "repair-output",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Billing issue"}
       }}
    end)

    config = Config.new(%{model: :capable, tools: %{CalculatorTool.name() => CalculatorTool}, output: [schema: schema]})

    events =
      ReAct.stream("Classify this ticket", config, request_id: "req_repair", run_id: "run_repair")
      |> Enum.to_list()

    completed = Enum.find(events, &(&1.kind == :request_completed))

    assert completed.data.result == %{
             category: :billing,
             confidence: 0.88,
             summary: "Billing issue"
           }

    assert Enum.any?(events, &(&1.kind == :output_repair))
    assert Enum.any?(events, &(&1.kind == :output_validated and &1.data.status == :validated))
  end

  test "structured output repair runs llm_opts through the configured request_transformer" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is a billing issue with high confidence.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, fn _model, _messages, ^schema, opts ->
      assert Keyword.get(opts, :access_key_id) == "test-access-key"
      assert Keyword.get(opts, :secret_access_key) == "test-secret-key"

      {:ok,
       %ReqLLM.Response{
         id: "repair-output",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Billing issue"}
       }}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        output: [schema: schema],
        request_transformer: RepairCredentialTransformer
      })

    events =
      ReAct.stream("Classify this ticket", config,
        request_id: "req_repair_creds",
        run_id: "run_repair_creds",
        context: %{test_pid: self()}
      )
      |> Enum.to_list()

    completed = Enum.find(events, &(&1.kind == :request_completed))
    assert completed.data.result.category == :billing

    assert_receive {:repair_transformer_request, turn_request}
    assert_receive {:repair_transformer_request, repair_request}
    refute_receive {:repair_transformer_request, _request}

    for request <- [turn_request, repair_request] do
      assert %{messages: messages, llm_opts: llm_opts, tools: tools, model: _model} = request
      assert is_list(messages)
      assert is_list(llm_opts)
      assert is_map(tools)
    end
  end

  test "structured output does not transform a repair request when parsing succeeds" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text(~s({"category":"billing","confidence":0.93,"summary":"Invoice issue"}))],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        output: [schema: schema],
        request_transformer: RepairCredentialTransformer
      })

    events =
      ReAct.stream("Classify this ticket", config, context: %{test_pid: self()})
      |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
    assert_receive {:repair_transformer_request, _turn_request}
    refute_receive {:repair_transformer_request, _repair_request}
  end

  test "structured output repair propagates request_transformer errors" do
    schema = ticket_schema()
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is not structured output.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.stub(ReqLLM.Generation, :generate_object, fn _model, _messages, ^schema, _opts ->
      send(parent, :unexpected_repair_request)

      {:ok,
       %ReqLLM.Response{
         id: "unexpected-repair-output",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Billing issue"}
       }}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        output: [schema: schema],
        request_transformer: RepairFailureTransformer
      })

    events =
      ReAct.stream("Classify this ticket", config, context: %{test_pid: self()})
      |> Enum.to_list()

    assert_receive {:repair_failure_transformer_request, 1, _turn_request}
    assert_receive {:repair_failure_transformer_request, 2, _repair_request}
    refute_receive :unexpected_repair_request

    failed = Enum.find(events, &(&1.kind == :request_failed))
    assert failed.data.error_type == :request_transform
    assert failed.data.error == {:request_transformer, :repair_credentials_unavailable}
    assert Enum.any?(events, &(&1.kind == :output_failed))
    refute Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "structured output transforms every repair attempt" do
    schema = ticket_schema()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is not structured output.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, 2, fn _model, _messages, ^schema, _opts ->
      attempt = Process.get({__MODULE__, :repair_attempt}, 0) + 1
      Process.put({__MODULE__, :repair_attempt}, attempt)

      case attempt do
        1 ->
          {:error, :temporary_repair_failure}

        2 ->
          {:ok,
           %ReqLLM.Response{
             id: "repair-output",
             model: "test",
             context: nil,
             object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Billing issue"}
           }}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        output: [schema: schema, retries: 2],
        request_transformer: RepairCredentialTransformer
      })

    events =
      ReAct.stream("Classify this ticket", config, context: %{test_pid: self()})
      |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
    assert_receive {:repair_transformer_request, _turn_request}
    assert_receive {:repair_transformer_request, _first_repair_request}
    assert_receive {:repair_transformer_request, _second_repair_request}
    refute_receive {:repair_transformer_request, _request}
  end

  test "structured output transformer receives and overrides the exact repair request" do
    schema = ticket_schema()

    transformed_messages = [
      %{role: :system, content: "Apply the tenant repair policy."},
      %{role: :user, content: "Return the normalized ticket object."}
    ]

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is a billing issue with high confidence.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.expect(ReqLLM.Generation, :generate_object, fn model, messages, ^schema, opts ->
      assert model == "openai:gpt-4.1"
      assert messages == transformed_messages
      assert Keyword.get(opts, :stream) == false
      refute Keyword.has_key?(opts, :tools)
      refute Keyword.has_key?(opts, :tool_choice)

      {:ok,
       %ReqLLM.Response{
         id: "repair-output",
         model: "test",
         context: nil,
         object: %{"category" => "billing", "confidence" => 0.88, "summary" => "Billing issue"}
       }}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        output: [schema: schema],
        request_transformer: RepairMessageTransformer
      })

    events =
      ReAct.stream("Classify this ticket", config, context: %{test_pid: self()})
      |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
    assert_receive {:repair_message_transformer_request, repair_request}

    assert repair_request.tools == %{}
    assert Keyword.get(repair_request.llm_opts, :stream) == false
    refute Keyword.has_key?(repair_request.llm_opts, :tools)
    refute Keyword.has_key?(repair_request.llm_opts, :tool_choice)

    assert "Classify this ticket" in user_contents(repair_request.messages)
    assert "This is a billing issue with high confidence." in assistant_contents(repair_request.messages)
  end

  test "structured output repair rejects invalid transformed messages before the provider call" do
    schema = ticket_schema()
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("This is not structured output.")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 8}},
         model
       )}
    end)

    Mimic.stub(ReqLLM.Generation, :generate_object, fn _model, _messages, ^schema, _opts ->
      send(parent, :unexpected_repair_request)
      {:error, :unexpected_repair_request}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        output: [schema: schema],
        request_transformer: InvalidRepairMessageTransformer
      })

    events = ReAct.stream("Classify this ticket", config) |> Enum.to_list()

    refute_receive :unexpected_repair_request
    failed = Enum.find(events, &(&1.kind == :request_failed))
    assert failed.data.error_type == :request_transform
    assert failed.data.error == :invalid_request_messages
    assert Enum.any?(events, &(&1.kind == :output_failed))
  end

  test "passes inline model specs through to ReqLLM requests" do
    inline_model = %{provider: :openai, id: "gpt-4o-mini", base_url: "http://localhost:4000/v1"}

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      assert model == inline_model

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello from inline model")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: inline_model, tools: %{}})

    events =
      ReAct.stream("Say hello", config, request_id: "req_inline_model", run_id: "run_inline_model")
      |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "drains pending input after a final answer before completing the request" do
    {:ok, pending_input_server} =
      PendingInputServer.start_link(owner: self(), request_id: "req_pending_after_final")

    on_exit(fn ->
      if Process.alive?(pending_input_server), do: PendingInputServer.stop(pending_input_server)
    end)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          assert user_contents(messages) == ["Q1"]
          assert assistant_contents(messages) == []

          assert :ok =
                   PendingInputServer.enqueue(pending_input_server, %{
                     content: "Actually answer Q2",
                     name: "person_42",
                     source: "/test/runtime",
                     refs: %{origin: "suite"}
                   })

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("A1")],
             %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
             model
           )}

        2 ->
          assert user_contents(messages) == ["Q1", "Actually answer Q2"]
          assert assistant_contents(messages) == ["A1"]
          assert Enum.any?(messages, &(&1[:content] == "Actually answer Q2" and &1[:name] == "person_42"))

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("A2")],
             %{finish_reason: :stop, usage: %{input_tokens: 4, output_tokens: 2}},
             model
           )}
      end
    end)

    config = Config.new(%{model: :capable, tools: %{}, pending_input_server: pending_input_server})

    events =
      ReAct.stream("Q1", config, request_id: "req_pending_after_final", run_id: "req_pending_after_final")
      |> Enum.to_list()

    assert Enum.all?(events, &match?(%Jido.AI.Runtime.Event{}, &1))
    assert Enum.count(events, &(&1.kind == :llm_started)) == 2
    assert Enum.count(events, &(&1.kind == :llm_completed)) == 2
    assert Enum.count(events, &(&1.kind == :input_injected)) == 1
    assert Enum.count(events, &(&1.kind == :request_completed)) == 1

    input_injected = Enum.find(events, &(&1.kind == :input_injected))
    assert input_injected.data.content == "Actually answer Q2"
    assert input_injected.data.name == "person_42"
    assert input_injected.data.source == "/test/runtime"
    assert input_injected.data.refs == %{origin: "suite"}

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "A2"

    assert Map.take(request_completed.data.usage, [:input_tokens, :output_tokens]) == %{
             input_tokens: 7,
             output_tokens: 4
           }
  end

  test "fails the request when the pending input queue disappears before final completion" do
    {:ok, pending_input_server} =
      PendingInputServer.start(owner: self(), request_id: "req_pending_server_exit")

    on_exit(fn ->
      if Process.alive?(pending_input_server), do: PendingInputServer.stop(pending_input_server)
    end)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      assert user_contents(messages) == ["Q1"]
      assert assistant_contents(messages) == []

      Process.exit(pending_input_server, :kill)

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("A1")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}, pending_input_server: pending_input_server})

    events =
      ReAct.stream("Q1", config, request_id: "req_pending_server_exit", run_id: "req_pending_server_exit")
      |> Enum.to_list()

    refute Enum.any?(events, &(&1.kind == :request_completed))

    request_failed = Enum.find(events, &(&1.kind == :request_failed))
    assert request_failed.data.error == {:pending_input_server, :unavailable}
    assert request_failed.data.error_type == :runtime
  end

  test "blank truncated terminal responses fail before llm_completed and after_llm checkpoint emission" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [],
         %{finish_reason: :length, usage: %{input_tokens: 3, output_tokens: 0}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        token_secret: "blank-terminal-secret"
      })

    events =
      ReAct.stream("Say hello", config, request_id: "req_blank_terminal", run_id: "req_blank_terminal")
      |> Enum.to_list()

    refute Enum.any?(events, &(&1.kind == :llm_completed))
    refute Enum.any?(events, &(&1.kind == :checkpoint and &1.data.reason == :after_llm))

    request_failed = Enum.find(events, &(&1.kind == :request_failed))
    assert request_failed.data.error == {:incomplete_response, :length}
    assert request_failed.data.error_type == :llm_response
    assert Map.take(request_failed.data.usage, [:input_tokens, :output_tokens]) == %{input_tokens: 3, output_tokens: 0}

    terminal_checkpoint = Enum.find(events, &(&1.kind == :checkpoint and &1.data.reason == :terminal))
    assert is_binary(terminal_checkpoint.data.token)
    assert List.last(events).kind == :request_failed
    assert Enum.at(events, -2) == terminal_checkpoint

    assert {:ok, failed_state, _payload} =
             Jido.AI.Reasoning.ReAct.Token.decode_state(terminal_checkpoint.data.token, config)

    assert failed_state.status == :failed
    assert failed_state.error == {:incomplete_response, :length}
    assert Map.take(failed_state.usage, [:input_tokens, :output_tokens]) == %{input_tokens: 3, output_tokens: 0}
    assert user_contents(AIContext.to_messages(failed_state.context)) == ["Say hello"]
    assert assistant_contents(AIContext.to_messages(failed_state.context)) == []
  end

  test "uses non-streaming generation when streaming is disabled" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, _messages, _opts ->
      flunk("stream_text should not be called when ReAct streaming is disabled")
    end)

    Mimic.stub(ReqLLM.Generation, :generate_text, fn _model, _messages, _opts ->
      {:ok,
       %{
         message: %{content: "Hello from generate", tool_calls: nil},
         finish_reason: :stop,
         usage: %{input_tokens: 3, output_tokens: 2}
       }}
    end)

    config = Config.new(%{model: :capable, tools: %{}, streaming: false})

    events =
      ReAct.stream("Say hello", config, request_id: "req_non_stream", run_id: "run_non_stream")
      |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_started))
    assert Enum.any?(events, &(&1.kind == :llm_started))
    refute Enum.any?(events, &(&1.kind == :llm_delta))
    assert Enum.any?(events, &(&1.kind == :llm_completed))
    assert Enum.any?(events, &(&1.kind == :request_completed))
    assert Enum.any?(events, &(&1.kind == :checkpoint and &1.data.reason == :terminal))

    llm_completed = Enum.find(events, &(&1.kind == :llm_completed))
    assert llm_completed.data.text == "Hello from generate"
    assert llm_completed.data.turn_type == :final_answer
    assert llm_completed.data.usage == %{input_tokens: 3, output_tokens: 2}

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "Hello from generate"
    assert request_completed.data.usage == %{input_tokens: 3, output_tokens: 2}
  end

  test "passes req_http_options to streaming requests" do
    req_http_options = [plug: {Req.Test, []}]
    llm_opts = [thinking: %{type: :enabled, budget_tokens: 1_024}, reasoning_effort: :high]

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert opts[:req_http_options] == req_http_options
      assert opts[:thinking] == %{type: :enabled, budget_tokens: 1_024}
      assert opts[:reasoning_effort] == :high

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello with req_http_options")],
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}, req_http_options: req_http_options, llm_opts: llm_opts})
    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "passes req_http_options to non-streaming requests" do
    req_http_options = [plug: {Req.Test, []}]
    llm_opts = [thinking: %{type: :enabled, budget_tokens: 2_048}, reasoning_effort: :low]

    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, _messages, _opts ->
      flunk("stream_text should not be called when ReAct streaming is disabled")
    end)

    Mimic.stub(ReqLLM.Generation, :generate_text, fn _model, _messages, opts ->
      assert opts[:req_http_options] == req_http_options
      assert opts[:thinking] == %{type: :enabled, budget_tokens: 2_048}
      assert opts[:reasoning_effort] == :low

      {:ok,
       %{
         message: %{content: "Hello from generate", tool_calls: nil},
         finish_reason: :stop,
         usage: %{input_tokens: 1, output_tokens: 1}
       }}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        streaming: false,
        req_http_options: req_http_options,
        llm_opts: llm_opts
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "normalizes string-key llm_opts maps and forwards ReqLLM options" do
    llm_opts = %{
      "thinking" => %{type: :enabled, budget_tokens: 768},
      "reasoning_effort" => :medium,
      "top_p" => 0.75,
      "unknown_provider_flag" => true
    }

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert opts[:thinking] == %{type: :enabled, budget_tokens: 768}
      assert opts[:reasoning_effort] == :medium
      assert opts[:top_p] == 0.75
      refute Keyword.has_key?(opts, nil)

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("String-key llm opts normalized")],
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}, llm_opts: llm_opts})
    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "normalizes provider_options maps in llm_opts before forwarding to ReqLLM" do
    llm_opts = %{
      "provider_options" => %{
        "verbosity" => "high",
        "__jido_ai_nonexistent_provider_option__" => true
      }
    }

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert opts[:provider_options] == [verbosity: "high"]

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Provider options normalized")],
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 2}},
         model
       )}
    end)

    config = Config.new(%{model: "openai:gpt-4o", tools: %{}, llm_opts: llm_opts})
    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "preserves caller-owned websocket session in OpenAI provider options" do
    session = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert model == "openai_codex:gpt-5.5"

      assert opts
             |> Keyword.fetch!(:provider_options)
             |> Keyword.fetch!(:openai_websocket_session) == session

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("WebSocket session forwarded")],
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 2}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: "openai_codex:gpt-5.5",
        tools: %{},
        llm_opts: [
          provider_options: [
            openai_stream_transport: :websocket,
            openai_reuse_websocket: true,
            openai_websocket_session: session
          ]
        ]
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "request_transformer model override is reflected in runtime turn events" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :generate_text, fn model, _messages, _opts ->
      send(parent, {:generate_model, model})

      {:ok,
       %{
         message: %{content: "Runtime model answer", tool_calls: nil},
         finish_reason: :stop,
         usage: %{input_tokens: 3, output_tokens: 2},
         model: "openai:gpt-4.1"
       }}
    end)

    config =
      Config.new(%{
        model: "openai:gpt-4.1",
        tools: %{},
        streaming: false,
        request_transformer: RuntimeAnthropicModelTransformer
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert_receive {:generate_model, "anthropic:claude-sonnet-4-5"}, 200

    llm_started = Enum.find(events, &(&1.kind == :llm_started))
    llm_completed = Enum.find(events, &(&1.kind == :llm_completed))

    assert llm_started.data.model == "anthropic:claude-sonnet-4-5"
    assert llm_completed.data.model == "anthropic:claude-sonnet-4-5"
    assert llm_completed.data.text == "Runtime model answer"
  end

  test "request_transformer OpenAI model override enables websocket session setup" do
    parent = self()
    session = exited_pid()

    Mimic.stub(ReqLLM.Providers.OpenAI, :start_responses_session, fn model, _opts ->
      send(parent, {:websocket_started, Jido.AI.model_label(model)})
      {:ok, session}
    end)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert model == {:openai, "gpt-4o-mini", []}

      assert opts
             |> Keyword.fetch!(:provider_options)
             |> Keyword.fetch!(:openai_websocket_session) == session

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("OpenAI override answer")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: "anthropic:claude-sonnet-4-5",
        tools: %{},
        request_transformer: RuntimeOpenAIWebSocketTransformer
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    assert_receive {:websocket_started, "openai:gpt-4o-mini"}, 200
    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  test "request_transformer non-OpenAI model override skips OpenAI websocket setup" do
    parent = self()

    Mimic.stub(ReqLLM.Providers.OpenAI, :start_responses_session, fn model, _opts ->
      send(parent, {:unexpected_websocket_start, Jido.AI.model_label(model)})
      {:ok, exited_pid()}
    end)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      assert model == "anthropic:claude-sonnet-4-5"

      refute opts
             |> Keyword.get(:provider_options, [])
             |> Keyword.has_key?(:openai_websocket_session)

      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Anthropic override answer")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: "openai:gpt-4.1",
        tools: %{},
        request_transformer: RuntimeAnthropicWebSocketTransformer
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    refute_receive {:unexpected_websocket_start, _model}, 100
    assert Enum.any?(events, &(&1.kind == :request_completed))
  end

  for streaming <- [true, false],
      {scenario, models, expected_ids} <- [
        {"OpenRouter", ["openrouter:openai/gpt-4o-mini", "openrouter:openai/gpt-4o-mini"], [nil, nil]},
        {"OpenAI", ["openai:gpt-4o-mini", "openai:gpt-4o-mini"], [nil, "resp_1"]},
        {"provider switch", ["openai:gpt-4o-mini", "openrouter:openai/gpt-4o-mini"], [nil, nil]},
        {"model switch", ["openai:gpt-4o-mini", "openai:gpt-4o"], [nil, nil]},
        {"return to OpenAI", ["openai:gpt-4o-mini", "openrouter:openai/gpt-4o-mini", "openai:gpt-4o-mini"],
         [nil, nil, nil]},
        {"runtime OpenAI override", ["openai:gpt-4o-mini", "openai:gpt-4o-mini"], [nil, "resp_1"]}
      ] do
    test "continuation for #{scenario}, streaming=#{streaming}" do
      models = unquote(models)
      expected_ids = unquote(expected_ids)
      calls = :atomics.new(1, [])

      respond = fn model, messages, opts ->
        call = :atomics.add_get(calls, 1, 1)
        assert model == Enum.at(models, call - 1)
        provider_options = Keyword.get(opts, :provider_options, [])
        assert Keyword.get(provider_options, :previous_response_id) == Enum.at(expected_ids, call - 1)
        if unquote(scenario) == "OpenRouter", do: assert(provider_options[:openrouter_route] == "fallback")
        # Use the real provider schema so the mock cannot hide rejected options.
        {:ok, resolved} = ReqLLM.model(model)
        {:ok, provider} = ReqLLM.provider(resolved.provider)
        assert {:ok, _} = NimbleOptions.validate(provider_options, provider.provider_schema())
        if call > 1, do: assert(Enum.any?(messages, &(message_role(&1) == :tool)))

        final? = call == length(models)
        metadata = %{finish_reason: if(final?, do: :stop, else: :tool_calls), response_id: "resp_#{call}"}

        if unquote(streaming) do
          chunk =
            if final?,
              do: ReqLLM.StreamChunk.text("Result is 5"),
              else: ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "calc_#{call}"})

          {:ok, responses_stream_response([chunk, ReqLLM.StreamChunk.meta(metadata)], metadata, model)}
        else
          tool_calls =
            if final?,
              do: nil,
              else: [ReqLLM.ToolCall.new("calc_#{call}", "calculator", Jason.encode!(%{a: 2, b: 3}))]

          {:ok,
           %{
             message: %{content: if(final?, do: "Result is 5", else: ""), tool_calls: tool_calls, metadata: metadata},
             finish_reason: metadata.finish_reason,
             usage: %{}
           }}
        end
      end

      if unquote(streaming),
        do: Mimic.stub(ReqLLM.Generation, :stream_text, respond),
        else: Mimic.stub(ReqLLM.Generation, :generate_text, respond)

      config =
        Config.new(%{
          model:
            if(unquote(scenario) == "runtime OpenAI override", do: "openrouter:openai/gpt-4o-mini", else: hd(models)),
          tools: %{CalculatorTool.name() => CalculatorTool},
          streaming: unquote(streaming),
          llm_opts:
            if(unquote(scenario) == "OpenRouter", do: [provider_options: [openrouter_route: "fallback"]], else: []),
          request_transformer:
            if(unquote(scenario) in ["OpenRouter", "OpenAI"], do: nil, else: ContinuationModelTransformer),
          tool_max_retries: 0,
          tool_retry_backoff_ms: 0
        })

      events = ReAct.stream("Calculate 2 + 3", config, context: %{continuation_models: models}) |> Enum.to_list()
      assert %{data: %{result: "Result is 5"}} = Enum.find(events, &(&1.kind == :request_completed))
      assert :atomics.get(calls, 1) == length(models)
    end
  end

  test "continuation model survives checkpoints and old checkpoints remain readable" do
    alias Jido.AI.Reasoning.ReAct.State

    pending_output = %{id: "final_1", name: Output.native_tool_name(), arguments: %{"summary" => "Done"}}

    state =
      State.new("Calculate", nil)
      |> State.put_llm_response_id("resp_1", "openai:gpt-4o-mini")
      |> State.put_pending_native_output(pending_output)

    checkpoint = State.minimal_checkpoint_map(state)
    assert {:ok, restored} = State.from_checkpoint_map(checkpoint)
    assert restored.llm_response_model == "openai:gpt-4o-mini"
    assert restored.llm_response_id == "resp_1"
    assert restored.pending_native_output == pending_output

    assert {:ok, legacy} =
             checkpoint
             |> Map.delete(:llm_response_model)
             |> Map.delete(:pending_native_output)
             |> State.from_checkpoint_map()

    assert legacy.llm_response_model == nil
    assert legacy.pending_native_output == nil
  end

  test "passes previous_response_id between streaming tool rounds for OpenAI Responses models" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, _messages, opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      previous_response_id =
        opts
        |> Keyword.get(:provider_options, [])
        |> Keyword.get(:previous_response_id)

      case count do
        1 ->
          assert is_nil(previous_response_id)

          {:ok,
           responses_stream_response(
             [
               ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "call_calc_1"}),
               ReqLLM.StreamChunk.meta(%{
                 finish_reason: :tool_calls,
                 response_id: "resp_tool_round_1",
                 usage: %{input_tokens: 4, output_tokens: 2}
               })
             ],
             %{
               finish_reason: :tool_calls,
               response_id: "resp_tool_round_1",
               usage: %{input_tokens: 4, output_tokens: 2}
             },
             "openai:gpt-4o-mini"
           )}

        2 ->
          assert previous_response_id == "resp_tool_round_1"

          {:ok,
           responses_stream_response(
             [
               ReqLLM.StreamChunk.text("Result is 5"),
               ReqLLM.StreamChunk.meta(%{
                 finish_reason: :stop,
                 response_id: "resp_tool_round_2",
                 usage: %{input_tokens: 3, output_tokens: 2}
               })
             ],
             %{
               finish_reason: :stop,
               response_id: "resp_tool_round_2",
               usage: %{input_tokens: 3, output_tokens: 2}
             },
             "openai:gpt-4o-mini"
           )}
      end
    end)

    config =
      Config.new(%{
        model: "openai:gpt-4o-mini",
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events = ReAct.stream("Calculate 2 + 3", config) |> Enum.to_list()

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "Result is 5"
  end

  test "keeps tool-call argument fragment streams alive across idle timeout" do
    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          arg_fragments = chunk_string(~s({"a":2,"b":3}), 2)

          chunks =
            [
              ReqLLM.StreamChunk.tool_call("calculator", %{}, %{id: "tc_calc_fragments", index: 0})
              | Enum.map(arg_fragments, fn fragment ->
                  ReqLLM.StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: fragment}})
                end)
            ]

          {:ok,
           %{
             stream: delayed_stream(chunks, 150),
             finish_reason: :tool_calls,
             usage: %{input_tokens: 4, output_tokens: 2}
           }}

        2 ->
          {:ok,
           %{
             stream: delayed_stream([ReqLLM.StreamChunk.text("Result is 5")], 150),
             finish_reason: :stop,
             usage: %{input_tokens: 3, output_tokens: 2}
           }}
      end
    end)

    config =
      Config.new(%{
        model: "anthropic:claude-sonnet-4-5",
        tools: %{CalculatorTool.name() => CalculatorTool},
        stream_timeout_ms: 500,
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events = ReAct.stream("Calculate 2 + 3", config) |> Enum.to_list()

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_calc_fragments"))

    assert request_completed.data.result == "Result is 5"
    assert {:ok, %{result: 5}, _effects} = tool_completed.data.result
  end

  test "keeps active streams alive when llm deltas are not captured" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         delayed_stream(
           [
             ReqLLM.StreamChunk.text("Hello "),
             ReqLLM.StreamChunk.text("from "),
             ReqLLM.StreamChunk.text("stream")
           ],
           35
         ),
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 3}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        capture_deltas?: false,
        stream_timeout_ms: 150
      })

    events = ReAct.stream("Say hello", config) |> Enum.to_list()
    request_completed = Enum.find(events, &(&1.kind == :request_completed))

    refute Enum.any?(events, &(&1.kind == :llm_delta))
    assert request_completed.data.result == "Hello from stream"
  end

  test "throttles synthetic progress for dense hidden chunk streams" do
    parent = self()
    hidden_text_chunks = for _ <- 1..200, do: ReqLLM.StreamChunk.text("x")

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         delayed_stream(hidden_text_chunks, 5),
         %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 200}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        capture_deltas?: false,
        stream_timeout_ms: 500
      })

    consumer =
      spawn(fn ->
        send(parent, {:consumer_started, self()})
        send(parent, {:consumer_done, ReAct.stream("Dense hidden stream", config) |> Enum.to_list()})
      end)

    assert_receive {:consumer_started, ^consumer}, 200
    Process.sleep(180)

    assert {:message_queue_len, queue_len} = Process.info(consumer, :message_queue_len)
    assert queue_len < 20

    assert_receive {:consumer_done, events}, 5_000
    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == String.duplicate("x", 200)
  end

  test "halts inactive streams after stream_timeout_ms" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         delayed_stream([ReqLLM.StreamChunk.text("too late")], 250),
         %{finish_reason: :stop, usage: %{input_tokens: 1, output_tokens: 1}},
         model,
         cancel: fn ->
           send(parent, :idle_stream_cancelled)
           :ok
         end
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{},
        stream_timeout_ms: 80
      })

    started_at = System.monotonic_time(:millisecond)
    events = ReAct.stream("stall", config) |> Enum.to_list()
    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    assert elapsed_ms >= 60
    assert elapsed_ms < 200
    refute Enum.any?(events, &(&1.kind == :request_completed))
    assert_receive :idle_stream_cancelled, 200
  end

  test "successful stream cleanup ignores dead cancel process exits" do
    {:ok, dead_pid} = Agent.start_link(fn -> :ok end)
    dead_ref = Process.monitor(dead_pid)
    Agent.stop(dead_pid)

    assert_receive {:DOWN, ^dead_ref, :process, ^dead_pid, :normal}, 200

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello")],
         %{finish_reason: :stop, usage: %{input_tokens: 1, output_tokens: 1}},
         model,
         cancel: fn -> GenServer.call(dead_pid, :cancel, 5_000) end
       )}
    end)

    config = Config.new(%{model: :capable, tools: %{}})

    events = ReAct.stream("Say hello", config) |> Enum.to_list()

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "Hello"
  end

  test "preserves reasoning_details across tool turns" do
    parent = self()

    reasoning_details = [
      %ReqLLM.Message.ReasoningDetails{
        text: "Need calculator result before answering",
        signature: "rsig_123",
        encrypted?: true,
        provider: :openai,
        format: "responses/v1",
        index: 0,
        provider_data: %{token: "opaque-token"}
      }
    ]

    Mimic.stub(ReqLLM.StreamResponse, :process_stream, &process_stream_response/2)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn _model, messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          {:ok,
           %{
             stream: [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_reasoning"})],
             finish_reason: :tool_calls,
             reasoning_details: reasoning_details,
             usage: %{input_tokens: 4, output_tokens: 2}
           }}

        2 ->
          assistant_message =
            Enum.find(messages, fn
              %{role: role, tool_calls: tool_calls} when role in [:assistant, "assistant"] ->
                is_list(tool_calls) and tool_calls != []

              _ ->
                false
            end)

          send(parent, {:assistant_reasoning_details, Map.get(assistant_message, :reasoning_details)})

          {:ok,
           %{
             stream: [ReqLLM.StreamChunk.text("Result is 5")],
             finish_reason: :stop,
             usage: %{input_tokens: 3, output_tokens: 2}
           }}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events = ReAct.stream("Calculate 2 + 3", config) |> Enum.to_list()
    request_completed = Enum.find(events, &(&1.kind == :request_completed))

    assert_receive {:assistant_reasoning_details, ^reasoning_details}, 200
    assert request_completed.data.result == "Result is 5"
  end

  test "allows retry backoff beyond the first attempt timeout and reports both attempts" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      if count == 1 do
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.tool_call("retry_tool", %{"value" => 7}, %{id: "tc_retry"})],
           %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Tool complete")],
           %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
           model
         )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{RetryTool.name() => RetryTool},
        tool_timeout_ms: 100,
        tool_max_retries: 1,
        tool_retry_backoff_ms: 250
      })

    events =
      ReAct.stream("Run retry tool", config, context: %{test_pid: self(), tool_call_id: "stale"}) |> Enum.to_list()

    assert_receive {:retry_identity, "tc_retry"}
    assert_receive {:retry_identity, "tc_retry"}
    refute_receive {:retry_identity, _}

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))
    refute is_nil(tool_completed)
    assert tool_completed.data.attempts == 2
    assert match?({:ok, _, _}, tool_completed.data.result)
  end

  test "cancellation stops blocked validation before callback dispatch" do
    config = Config.new(tools: [BlockingValidationTool], tool_timeout_ms: 65_000)
    observer = self() |> :erlang.pid_to_list() |> List.to_string()

    call =
      ReAct.PendingToolCall.from_tool_call(%{
        id: "blocked",
        name: BlockingValidationTool.name(),
        arguments: %{"observer" => observer}
      })

    state =
      ReAct.State.new("Validate", nil)
      |> ReAct.State.put_status(:awaiting_tools)
      |> ReAct.State.put_pending_tools([call])

    runner = Task.async(fn -> ReAct.Runner.stream_from_state(state, config) |> Enum.to_list() end)
    assert_receive {:blocking_tool, worker}, 1_000
    monitor = Process.monitor(worker)

    try do
      send(runner.pid, {:react_stream_cancel, :requested})
      assert %{kind: :request_cancelled} = List.last(Task.await(runner, 1_000))
      assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
    after
      send(worker, :release)
    end
  end

  for {blocking_tool, phase} <- [{BlockingValidationTool, :validation}, {BlockingTool, :callback}] do
    test "bounds blocked tool #{phase} and completes the round with the other tool results" do
      parent = self()
      tool = unquote(blocking_tool)

      params =
        if unquote(phase == :validation),
          do: %{"observer" => parent |> :erlang.pid_to_list() |> List.to_string()},
          else: %{}

      Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
        if Enum.any?(messages, &(&1.role == :tool)) do
          send(parent, {:messages_after_tool_timeout, messages})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Tool round complete")],
             %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
             model
           )}
        else
          {:ok,
           responses_stream_response(
             [
               ReqLLM.StreamChunk.tool_call(tool.name(), params, %{id: "tc_timeout"}),
               ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_calculator"})
             ],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
             model
           )}
        end
      end)

      config =
        Config.new(%{
          model: :capable,
          tools: %{tool.name() => tool, CalculatorTool.name() => CalculatorTool},
          tool_timeout_ms: 100,
          tool_max_retries: 0
        })

      runner = Task.async(fn -> Enum.to_list(ReAct.stream("Run both tools", config, context: %{test_pid: parent})) end)
      assert_receive {:blocking_tool, worker}, 1_000

      try do
        events = Task.await(runner, 2_000)
        refute Process.alive?(worker)

        assert [
                 %{tool_call_id: "tc_timeout", data: %{result: {:error, %{type: :timeout}, []}}},
                 %{tool_call_id: "tc_calculator", data: %{result: {:ok, %{result: 5}, []}}}
               ] = Enum.filter(events, &(&1.kind == :tool_completed))

        assert_receive {:messages_after_tool_timeout, messages}
        assert %{content: content} = Enum.find(messages, &(&1[:tool_call_id] == "tc_timeout"))
        assert {:ok, %{"ok" => false, "error" => %{"type" => "timeout"}}} = Jason.decode(content)

        assert Enum.any?(events, &(&1.kind == :checkpoint and &1.data.reason == :after_tools))
        assert %{kind: :request_completed, data: %{result: "Tool round complete", usage: usage}} = List.last(events)
        assert %{input_tokens: 7, output_tokens: 4} = usage
      after
        send(worker, :release)
      end
    end
  end

  test "marks only the real load_skill action durable in runtime events" do
    start_supervised!(Jido.AI.Skill.Registry)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      if count == 1 do
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.tool_call("load_skill", %{"name" => "review"}, %{id: "tc_load_skill"})],
           %{finish_reason: :tool_calls},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Loaded")],
           %{finish_reason: :stop},
           model
         )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{ImpostorLoadSkillTool.name() => ImpostorLoadSkillTool}
      })

    events = ReAct.stream("Load review", config) |> Enum.to_list()
    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))

    assert tool_completed.data.refs == %{}

    :persistent_term.erase({__MODULE__, :llm_call_count})

    spec = %Spec{
      name: "review",
      description: "Review code safely.",
      body_ref: {:inline, "Follow the review workflow."}
    }

    context = %{
      LoadSkill.context_skills_key() => %{"review" => spec},
      agent_id: "runtime-load-skill-authenticity"
    }

    config = Config.new(%{model: :capable, tools: %{LoadSkill.name() => LoadSkill}})
    events = ReAct.stream("Load review", config, context: context) |> Enum.to_list()

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))

    assert tool_completed.data.refs == %{
             durable: true,
             kind: :skill_activation,
             skill_name: "review"
           }
  end

  test "does not retry non-retryable tool failures" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      if count == 1 do
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.tool_call("non_retry_tool", %{"value" => 7}, %{id: "tc_non_retry"})],
           %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Tool failed")],
           %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
           model
         )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{NonRetryTool.name() => NonRetryTool},
        tool_max_retries: 2,
        tool_retry_backoff_ms: 0
      })

    events = ReAct.stream("Run non-retry tool", config) |> Enum.to_list()

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed))
    refute is_nil(tool_completed)
    assert tool_completed.data.attempts == 1
    assert match?({:error, _, _}, tool_completed.data.result)
  end

  test "preflight tool callback can block a tool round before execution" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_calc_blocked"})],
         %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events =
      ReAct.stream(
        "Calculate 2 + 3",
        config,
        context: %{
          __tool_guardrail_callback__: fn tool_call ->
            send(parent, {:preflight_tool_call, tool_call})
            {:error, :tool_blocked}
          end
        }
      )
      |> Enum.to_list()

    assert_receive {:preflight_tool_call,
                    %{
                      tool_name: "calculator",
                      tool_call_id: "tc_calc_blocked",
                      arguments: %{"a" => 2, "b" => 3}
                    }},
                   200

    refute Enum.any?(events, &(&1.kind == :tool_started))
    refute Enum.any?(events, &(&1.kind == :tool_completed))
    refute Enum.any?(events, &(&1.kind == :request_completed))

    request_failed = Enum.find(events, &(&1.kind == :request_failed))
    assert request_failed.data.error == :tool_blocked
    assert request_failed.data.error_type == :tool_guardrail
  end

  test "preflight tool callback can interrupt a tool round before execution" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 20, "b" => 30}, %{id: "tc_calc_interrupt"})],
         %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
         model
       )}
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{CalculatorTool.name() => CalculatorTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events =
      ReAct.stream(
        "Calculate 20 + 30",
        config,
        context: %{
          __tool_guardrail_callback__: fn tool_call ->
            send(parent, {:preflight_interrupt_tool_call, tool_call})
            {:interrupt, %{kind: :approval, message: "Approval required"}}
          end
        }
      )
      |> Enum.to_list()

    assert_receive {:preflight_interrupt_tool_call,
                    %{
                      tool_name: "calculator",
                      tool_call_id: "tc_calc_interrupt",
                      arguments: %{"a" => 20, "b" => 30}
                    }},
                   200

    refute Enum.any?(events, &(&1.kind == :tool_started))
    refute Enum.any?(events, &(&1.kind == :tool_completed))
    refute Enum.any?(events, &(&1.kind == :request_completed))

    request_failed = Enum.find(events, &(&1.kind == :request_failed))
    assert request_failed.data.error == {:interrupt, %{kind: :approval, message: "Approval required"}}
    assert request_failed.data.error_type == :tool_guardrail
  end

  test "emits tool_completed events in original tool call order for parallel tools" do
    stub_parallel_order_run()

    config =
      Config.new(%{
        model: :capable,
        tools: %{SlowOrderTool.name() => SlowOrderTool, FastOrderTool.name() => FastOrderTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events = ReAct.stream("Run tools in order", config) |> Enum.to_list()

    tool_completed_ids =
      events
      |> Enum.filter(&(&1.kind == :tool_completed))
      |> Enum.map(& &1.data.tool_call_id)

    assert tool_completed_ids == ["tc_slow", "tc_fast"]
  end

  test "strategy applies tool effects in deterministic call order" do
    stub_parallel_order_run()
    request_id = "req_strategy_ordering"

    runtime_events =
      ReAct.stream(
        "Run tools in order",
        Config.new(%{
          model: :capable,
          tools: %{SlowOrderTool.name() => SlowOrderTool, FastOrderTool.name() => FastOrderTool},
          tool_max_retries: 0,
          tool_retry_backoff_ms: 0
        }),
        request_id: request_id,
        run_id: request_id
      )
      |> Enum.map(&Map.from_struct/1)

    tool_completed_ids =
      runtime_events
      |> Enum.filter(&(&1.kind == :tool_completed))
      |> Enum.map(&get_in(&1, [:data, :tool_call_id]))

    assert tool_completed_ids == ["tc_slow", "tc_fast"]

    agent = create_strategy_agent(tools: [SlowOrderTool, FastOrderTool])

    {agent, [_spawn]} =
      ReActStrategy.cmd(
        agent,
        [strategy_instruction(ReActStrategy.start_action(), %{query: "Run tools in order", request_id: request_id})],
        %{}
      )

    {agent, []} =
      Enum.reduce(runtime_events, {agent, []}, fn event, {acc_agent, _} ->
        ReActStrategy.cmd(
          acc_agent,
          [strategy_instruction(:ai_react_worker_event, %{request_id: request_id, event: event})],
          %{}
        )
      end)

    state = StratState.get(agent, %{})
    assert state.status == :completed
    assert state.termination_reason == :final_answer
    assert agent.state.react_order_marker == :fast
  end

  test "parallel invocations of the same Action receive isolated native identities without telemetry" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
      if Enum.any?(messages, &(&1.role == :tool)) do
        {:ok, responses_stream_response([ReqLLM.StreamChunk.text("Done")], %{finish_reason: :stop}, model)}
      else
        chunks =
          for id <- ["sibling_a", "sibling_b"], do: ReqLLM.StreamChunk.tool_call("concurrent_identity", %{}, %{id: id})

        {:ok, responses_stream_response(chunks, %{finish_reason: :tool_calls}, model)}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{ConcurrentIdentityTool.name() => ConcurrentIdentityTool},
        tool_max_retries: 0,
        tool_concurrency: 2,
        emit_telemetry?: false
      })

    context = %{test_pid: self(), marker: :kept, tool_call_id: "stale"}
    task = Task.async(fn -> ReAct.stream("Run siblings", config, context: context) |> Enum.to_list() end)

    assert_receive {:invocation_ready, first, first_id}, 5_000
    assert_receive {:invocation_ready, second, second_id}, 5_000
    assert Enum.sort([first_id, second_id]) == ["sibling_a", "sibling_b"]
    send(first, :release)
    send(second, :release)
    events = Task.await(task, 10_000)

    started = Enum.filter(events, &(&1.kind == :tool_started))
    completed = Enum.filter(events, &(&1.kind == :tool_completed))
    assert Enum.sort(Enum.map(started, & &1.tool_call_id)) == ["sibling_a", "sibling_b"]
    assert length(completed) == 2

    for event <- completed do
      assert event.data.tool_call_id == event.tool_call_id
      assert {:ok, %{tool_call_id: id, marker: :kept}, _} = event.data.result
      assert id == event.tool_call_id
    end

    assert context.tool_call_id == "stale"
  end

  test "passes native invocation identity to the action and lifecycle events without injecting call_id" do
    test_pid = self()
    handler_id = "react-tool-execute-stop-id-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:jido, :ai, :tool, :execute, :stop],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:stop_metadata, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      if count == 1 do
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.tool_call("context_echo_tool", %{}, %{id: "tc_context_echo"})],
           %{finish_reason: :tool_calls, usage: %{input_tokens: 4, output_tokens: 2}},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Done")],
           %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
           model
         )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{ContextEchoTool.name() => ContextEchoTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events =
      ReAct.stream("Echo context", config, context: %{marker: :kept, tool_call_id: "stale"})
      |> Enum.to_list()

    tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_context_echo"))

    assert {:ok, %{marker: :kept, has_call_id: false, has_tool_call_id: true, tool_call_id: "tc_context_echo"},
            _effects} =
             tool_completed.data.result

    for event <- Enum.filter(events, &(&1.kind in [:tool_started, :tool_completed])) do
      assert event.tool_call_id == "tc_context_echo"
      assert event.data.tool_call_id == "tc_context_echo"
    end

    assert_receive {:stop_metadata, stop_metadata}
    assert stop_metadata.tool_call_id == "tc_context_echo"
    assert stop_metadata.call_id == "tc_context_echo"
  end

  test "refreshes tool context state snapshot between rounds when state effects are allowed" do
    stub_state_snapshot_round_trip()

    config =
      Config.new(%{
        model: :capable,
        tools: %{SnapshotStateTool.name() => SnapshotStateTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events =
      ReAct.stream(
        "Update sums twice",
        config,
        context: %{state: %{sums: []}}
      )
      |> Enum.to_list()

    first_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_1"))
    second_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_2"))

    assert {:ok, %{seen: [], step: 1}, _effects} = first_tool_completed.data.result
    assert {:ok, %{seen: [1], step: 2}, _effects} = second_tool_completed.data.result
  end

  test "does not refresh tool context state snapshot when policy removes state effects" do
    stub_state_snapshot_round_trip()

    config =
      Config.new(%{
        model: :capable,
        tools: %{SnapshotStateTool.name() => SnapshotStateTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0,
        effect_policy: %{mode: :deny_all}
      })

    events =
      ReAct.stream(
        "Update sums twice",
        config,
        context: %{state: %{sums: []}, effect_policy: %{mode: :deny_all}}
      )
      |> Enum.to_list()

    first_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_1"))
    second_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_2"))

    assert {:ok, %{seen: [], step: 1}, _effects} = first_tool_completed.data.result
    assert {:ok, %{seen: [], step: 2}, _effects} = second_tool_completed.data.result
  end

  test "uses runtime config effect_policy with standalone state snapshot context" do
    stub_state_snapshot_round_trip()

    config =
      Config.new(%{
        model: :capable,
        tools: %{SnapshotStateTool.name() => SnapshotStateTool},
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0,
        effect_policy: %{mode: :deny_all}
      })

    events =
      ReAct.stream(
        "Update sums twice",
        config,
        context: %{state: %{sums: []}}
      )
      |> Enum.to_list()

    first_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_1"))
    second_tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_step_2"))

    assert {:ok, %{seen: [], step: 1, has_state: true}, _effects} =
             first_tool_completed.data.result

    assert {:ok, %{seen: [], step: 2}, _effects} = second_tool_completed.data.result
  end

  test "resumes from after_llm checkpoint token" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      assert get_in(opts, [:provider_options, :previous_response_id]) == if(count == 1, do: nil, else: "resp_resume")

      if count == 1 do
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.tool_call("calculator", %{"a" => 2, "b" => 3}, %{id: "tc_calc"})],
           %{finish_reason: :tool_calls, response_id: "resp_resume", usage: %{input_tokens: 4, output_tokens: 3}},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Result is 5")],
           %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 2}},
           model
         )}
      end
    end)

    config =
      Config.new(%{
        model: "openai:gpt-4o-mini",
        tools: %{CalculatorTool.name() => CalculatorTool},
        token_secret: "resume-secret"
      })

    after_llm_token =
      ReAct.stream("Calculate", config)
      |> Enum.reduce_while(nil, fn event, _acc ->
        if event.kind == :checkpoint and event.data.reason == :after_llm do
          {:halt, event.data.token}
        else
          {:cont, nil}
        end
      end)

    assert is_binary(after_llm_token)

    assert {:ok, resumed} = ReAct.continue(after_llm_token, config)
    collected = ReAct.collect_stream(resumed.events)

    assert collected.termination_reason == :final_answer
    assert collected.result == "Result is 5"
    assert is_binary(collected.final_token)
  end

  test "request_transformer can narrow tools and add llm opts from runtime state" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          send(parent, {:turn_one_tool_names, Enum.map(opts[:tools], & &1.name)})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("seen_codes_tool", %{}, %{id: "tc_seen_codes"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 4, output_tokens: 2}},
             model
           )}

        2 ->
          send(parent, {:turn_two_tool_names, Enum.map(opts[:tools], & &1.name)})

          response_schema =
            opts
            |> Keyword.get(:provider_options, [])
            |> Keyword.get(:response_schema)

          send(parent, {:turn_two_response_schema, response_schema})

          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Selected code 8409.91.01")],
             %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
             model
           )}
      end
    end)

    config =
      Config.new(%{
        model: :capable,
        tools: %{
          CalculatorTool.name() => CalculatorTool,
          SeenCodesTool.name() => SeenCodesTool
        },
        request_transformer: DynamicToolSchemaTransformer,
        tool_max_retries: 0,
        tool_retry_backoff_ms: 0
      })

    events =
      ReAct.stream(
        "Classify using seen codes only",
        config,
        context: %{state: %{seen_codes: []}}
      )
      |> Enum.to_list()

    assert_receive {:turn_one_tool_names, ["seen_codes_tool"]}, 200
    assert_receive {:turn_two_tool_names, []}, 200

    assert_receive {:turn_two_response_schema, response_schema}, 200
    assert get_in(response_schema, [:properties, :code, :enum]) == ["8409.91.01", "8409.99.99"]

    request_completed = Enum.find(events, &(&1.kind == :request_completed))
    assert request_completed.data.result == "Selected code 8409.91.01"
  end

  for failure_kind <- [:error, :exit, :throw] do
    test "provider #{failure_kind} preserves event sequence and checkpoint state after a tool round" do
      Mimic.stub(ReqLLM.Generation, :stream_text, fn model, messages, _opts ->
        if Enum.any?(messages, &(&1.role == :tool)) do
          :erlang.raise(unquote(failure_kind), :provider_crashed, [])
        else
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("calculator", %{a: 1, b: 2}, %{id: "tc_before_crash"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 3, output_tokens: 2}},
             model
           )}
        end
      end)

      config = Config.new(%{model: :capable, tools: %{"calculator" => CalculatorTool}})
      events = ReAct.stream("calculate then fail", config) |> Enum.to_list()

      assert Enum.any?(events, &(&1.kind == :tool_completed))
      assert Enum.map(events, & &1.seq) == Enum.to_list(1..List.last(events).seq)
      assert %{kind: :request_failed, data: %{error_type: :runtime}} = List.last(events)
      assert %{kind: :checkpoint, data: %{reason: :terminal, token: token}} = Enum.at(events, -2)
      assert {:ok, state, _payload} = Jido.AI.Reasoning.ReAct.Token.decode_state(token, config)
      assert state.status == :failed
      assert state.iteration == 2
      assert Map.take(state.usage, [:input_tokens, :output_tokens]) == %{input_tokens: 3, output_tokens: 2}
      assert Enum.any?(AIContext.to_messages(state.context), &(&1.role == :tool))
    end
  end

  test "a stream throw preserves delta sequence and partial text in the failure checkpoint" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      chunks =
        Stream.concat(
          [ReqLLM.StreamChunk.text("partial answer")],
          Stream.map([:fail], fn _ -> throw(:stream_crashed) end)
        )

      {:ok, responses_stream_response(chunks, %{finish_reason: :stop}, model)}
    end)

    config = Config.new(%{model: :capable, tools: %{}})
    events = ReAct.stream("fail during stream", config) |> Enum.to_list()

    assert Enum.any?(events, &(&1.kind == :llm_delta))
    assert Enum.map(events, & &1.seq) == Enum.to_list(1..List.last(events).seq)
    assert %{kind: :request_failed, data: %{error_type: :runtime}} = List.last(events)
    assert %{kind: :checkpoint, data: %{reason: :terminal, token: token}} = Enum.at(events, -2)
    assert {:ok, state, _payload} = Jido.AI.Reasoning.ReAct.Token.decode_state(token, config)
    assert state.status == :failed
    assert state.streaming_text == "partial answer"
  end

  test "continuing a terminal state still returns its checkpoint" do
    config = Config.new(%{model: :capable, tools: %{}})

    state =
      Jido.AI.Reasoning.ReAct.State.new("done", nil)
      |> Jido.AI.Reasoning.ReAct.State.put_status(:completed)
      |> Jido.AI.Reasoning.ReAct.State.put_result("answer")

    assert [%{kind: :checkpoint, data: %{reason: :terminal, token: token}}] =
             ReAct.stream_from_state(state, config) |> Enum.to_list()

    assert {:ok, restored, _payload} = Jido.AI.Reasoning.ReAct.Token.decode_state(token, config)
    assert restored.status == :completed
    assert restored.result == "answer"
  end

  test "runtime cancellation emits the final checkpoint before the terminal event" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      chunks =
        Stream.repeatedly(fn ->
          Process.sleep(5)
          ReqLLM.StreamChunk.text("x")
        end)

      {:ok, responses_stream_response(chunks, %{finish_reason: :stop}, model)}
    end)

    config = Config.new(%{model: :capable, tools: %{}})

    events =
      ReAct.stream("cancel me", config)
      |> Stream.each(fn
        %{kind: :llm_delta} -> send(self(), {:react_stream_cancel, :user_cancelled})
        _ -> :ok
      end)
      |> Enum.to_list()

    assert List.last(events).kind == :request_cancelled
    assert %{kind: :checkpoint, data: %{reason: :terminal, token: token}} = Enum.at(events, -2)
    assert Enum.map(events, & &1.seq) == Enum.to_list(1..List.last(events).seq)
    assert {:ok, state, _payload} = Jido.AI.Reasoning.ReAct.Token.decode_state(token, config)
    assert state.status == :cancelled
  end

  test "halting event consumption cancels active runner task" do
    parent = self()

    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      infinite_stream =
        Stream.repeatedly(fn ->
          Process.sleep(5)
          ReqLLM.StreamChunk.text("x")
        end)

      {:ok,
       responses_stream_response(
         infinite_stream,
         %{finish_reason: :stop, usage: %{input_tokens: 1, output_tokens: 1}},
         model,
         cancel: fn ->
           send(parent, :stream_cancelled)
           :ok
         end
       )}
    end)

    {:ok, task_supervisor} = Task.Supervisor.start_link()
    on_exit(fn -> if Process.alive?(task_supervisor), do: Process.exit(task_supervisor, :shutdown) end)

    config = Config.new(%{model: :capable, tools: %{}})

    [first_event] =
      ReAct.stream("cancel me", config, task_supervisor: task_supervisor)
      |> Enum.take(1)

    assert first_event.kind == :request_started
    assert_receive :stream_cancelled, 200

    assert wait_until(fn ->
             Task.Supervisor.children(task_supervisor) == []
           end)
  end

  describe "stream_timeout" do
    test "default derives from tool_exec.timeout_ms + 60s" do
      config = Config.new(%{model: :capable, tool_timeout_ms: 120_000})
      assert Config.stream_timeout(config) == 180_000
    end

    test "explicit stream_timeout_ms overrides auto-derive" do
      config = Config.new(%{model: :capable, stream_timeout_ms: 600_000})
      assert Config.stream_timeout(config) == 600_000
    end

    test "default tool timeout gives 75s stream timeout" do
      config = Config.new(%{model: :capable})
      assert Config.stream_timeout(config) == 75_000
    end
  end

  describe "tool_heartbeat" do
    test "emits :keepalive events while a slow tool executes" do
      Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
        count = :persistent_term.get({__MODULE__, :hb_llm_call_count}, 0) + 1
        :persistent_term.put({__MODULE__, :hb_llm_call_count}, count)

        if count == 1 do
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("heartbeat_slow_tool", %{}, %{id: "tc_hb_slow"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
             model
           )}
        else
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Slow tool complete")],
             %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
             model
           )}
        end
      end)

      config =
        Config.new(%{
          model: :capable,
          tools: %{HeartbeatSlowTool.name() => HeartbeatSlowTool},
          # A 250ms stream idle timeout is shorter than the 500ms tool, so without
          # heartbeats the run would abort mid-tool. The 50ms heartbeat fires well
          # within that window and resets both idle layers, so the run survives.
          stream_timeout_ms: 250,
          tool_heartbeat_ms: 50
        })

      events =
        ReAct.stream("Run slow tool", config, request_id: "req_hb", run_id: "run_hb")
        |> Enum.to_list()

      keepalives = Enum.filter(events, &(&1.kind == :keepalive))

      assert keepalives != [], "expected at least one :keepalive event during slow tool execution"
      assert Enum.all?(keepalives, &(&1.data.source == :tool_execution))

      # Regression: keepalive events must not reuse or duplicate sequence numbers.
      # The heartbeat allocates seqs out-of-band (separate process) while the
      # runner is blocked in Task.async_stream; every event seq across the whole
      # run must remain unique and monotonically increasing, and the keepalives
      # must interleave above the prior events and below the events emitted after
      # the tool completes.
      seqs = Enum.map(events, & &1.seq)
      assert seqs == Enum.sort(seqs), "event seqs must be monotonically increasing across keepalives"
      assert seqs == Enum.uniq(seqs), "event seqs must be unique even when keepalives are emitted"

      keepalive_seqs = Enum.map(keepalives, & &1.seq)
      assert keepalive_seqs == Enum.uniq(keepalive_seqs), "each keepalive must carry a distinct seq"

      tool_completed = Enum.find(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_hb_slow"))
      assert tool_completed
      # Every keepalive precedes the post-tool event, proving the runner resumed
      # above the heartbeat's allocated range rather than colliding with it.
      assert Enum.all?(keepalive_seqs, &(&1 < tool_completed.seq))

      # The run is NOT aborted mid-tool: the tool completes and the run finishes.
      assert Enum.any?(events, &(&1.kind == :request_completed))
    after
      :persistent_term.erase({__MODULE__, :hb_llm_call_count})
    end

    test "emits no :keepalive events when tool_heartbeat_ms is 0 (default)" do
      Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
        count = :persistent_term.get({__MODULE__, :hb0_llm_call_count}, 0) + 1
        :persistent_term.put({__MODULE__, :hb0_llm_call_count}, count)

        if count == 1 do
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("heartbeat_slow_tool", %{}, %{id: "tc_hb0_slow"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 5, output_tokens: 3}},
             model
           )}
        else
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Slow tool complete")],
             %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
             model
           )}
        end
      end)

      config =
        Config.new(%{
          model: :capable,
          tools: %{HeartbeatSlowTool.name() => HeartbeatSlowTool}
        })

      assert Config.tool_heartbeat_ms(config) == 0

      events =
        ReAct.stream("Run slow tool", config, request_id: "req_hb0", run_id: "run_hb0")
        |> Enum.to_list()

      refute Enum.any?(events, &(&1.kind == :keepalive))
      assert Enum.any?(events, &(&1.kind == :tool_completed and &1.data.tool_call_id == "tc_hb0_slow"))
      assert Enum.any?(events, &(&1.kind == :request_completed))
    after
      :persistent_term.erase({__MODULE__, :hb0_llm_call_count})
    end
  end

  test "strategy consumes runtime runner event stream to terminal state" do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      {:ok,
       responses_stream_response(
         [ReqLLM.StreamChunk.text("Hello from runtime runner")],
         %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}},
         model
       )}
    end)

    request_id = "req_strategy_runtime"

    runtime_events =
      ReAct.stream("Say hello", Config.new(%{model: :capable, tools: %{}}), request_id: request_id, run_id: request_id)
      |> Enum.map(&Map.from_struct/1)

    agent = create_strategy_agent(tools: [CalculatorTool])

    {agent, [_spawn]} =
      ReActStrategy.cmd(
        agent,
        [strategy_instruction(ReActStrategy.start_action(), %{query: "Say hello", request_id: request_id})],
        %{}
      )

    {agent, []} =
      Enum.reduce(runtime_events, {agent, []}, fn event, {acc_agent, _} ->
        ReActStrategy.cmd(
          acc_agent,
          [strategy_instruction(:ai_react_worker_event, %{request_id: request_id, event: event})],
          %{}
        )
      end)

    state = StratState.get(agent, %{})
    assert state.status == :completed
    assert state.result == "Hello from runtime runner"
    assert state.termination_reason == :final_answer
    assert state.active_request_id == nil
    assert state.react_worker_status == :ready
  end

  defp create_strategy_agent(opts) do
    %Jido.Agent{
      id: "react_strategy_test_agent",
      name: "react_strategy_test_agent",
      state: %{}
    }
    |> then(fn agent ->
      {agent, []} = ReActStrategy.init(agent, %{strategy_opts: opts})
      agent
    end)
  end

  defp strategy_instruction(action, params) do
    %Jido.Instruction{action: action, params: params}
  end

  defp stub_parallel_order_run do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      if count == 1 do
        {:ok,
         responses_stream_response(
           [
             ReqLLM.StreamChunk.tool_call("slow_order_tool", %{}, %{id: "tc_slow"}),
             ReqLLM.StreamChunk.tool_call("fast_order_tool", %{}, %{id: "tc_fast"})
           ],
           %{finish_reason: :tool_calls, usage: %{input_tokens: 6, output_tokens: 3}},
           model
         )}
      else
        {:ok,
         responses_stream_response(
           [ReqLLM.StreamChunk.text("Tool round complete")],
           %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
           model
         )}
      end
    end)
  end

  defp stub_state_snapshot_round_trip do
    Mimic.stub(ReqLLM.Generation, :stream_text, fn model, _messages, _opts ->
      count = :persistent_term.get({__MODULE__, :llm_call_count}, 0) + 1
      :persistent_term.put({__MODULE__, :llm_call_count}, count)

      case count do
        1 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("snapshot_state_tool", %{"step" => 1}, %{id: "tc_step_1"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 4, output_tokens: 2}},
             model
           )}

        2 ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.tool_call("snapshot_state_tool", %{"step" => 2}, %{id: "tc_step_2"})],
             %{finish_reason: :tool_calls, usage: %{input_tokens: 3, output_tokens: 2}},
             model
           )}

        _ ->
          {:ok,
           responses_stream_response(
             [ReqLLM.StreamChunk.text("Done")],
             %{finish_reason: :stop, usage: %{input_tokens: 2, output_tokens: 1}},
             model
           )}
      end
    end)
  end

  defp ticket_schema do
    Zoi.object(%{
      category: Zoi.enum([:billing, :technical, :account]),
      confidence: Zoi.float(),
      summary: Zoi.string()
    })
  end

  defp delayed_stream(chunks, delay_ms) do
    Stream.map(chunks, fn chunk ->
      Process.sleep(delay_ms)
      chunk
    end)
  end

  defp chunk_string(value, chunk_size) when is_binary(value) and is_integer(chunk_size) and chunk_size > 0 do
    value
    |> String.graphemes()
    |> Enum.chunk_every(chunk_size)
    |> Enum.map(&Enum.join/1)
  end

  defp responses_stream_response(chunks, metadata, model_spec, opts \\ []) do
    {:ok, model} = ReqLLM.model(model_spec)
    {:ok, metadata_handle} = ReqLLM.StreamResponse.MetadataHandle.start_link(fn -> metadata end)

    %ReqLLM.StreamResponse{
      stream: chunks,
      metadata_handle: metadata_handle,
      cancel: Keyword.get(opts, :cancel, fn -> :ok end),
      model: model,
      context: Keyword.get(opts, :context, ReqLLM.Context.new([]))
    }
  end

  defp content_part_chunk(content_part) do
    ReqLLM.StreamChunk.meta(%{})
    |> Map.put(:type, :content_part)
    |> Map.put(:content_part, content_part)
  end

  defp exited_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 200
    pid
  end

  defp process_stream_response(%{stream: stream} = stream_response, opts) do
    callbacks = %{
      on_chunk: Keyword.get(opts, :on_chunk),
      on_meta: Keyword.get(opts, :on_meta),
      on_result: Keyword.get(opts, :on_result),
      on_thinking: Keyword.get(opts, :on_thinking),
      on_tool_call: Keyword.get(opts, :on_tool_call)
    }

    chunks =
      Enum.map(stream, fn chunk ->
        invoke_stream_callback(chunk, callbacks)
        chunk
      end)

    summary = ReqLLM.Response.Stream.summarize(chunks)

    {:ok,
     %{
       message: %{
         content: build_stream_content(summary.text, summary.thinking),
         tool_calls: summary.tool_calls,
         reasoning_details: Map.get(stream_response, :reasoning_details)
       },
       finish_reason: stream_finish_reason(summary.tool_calls, Map.get(stream_response, :finish_reason)),
       usage: Map.get(stream_response, :usage, summary.usage),
       model: Map.get(stream_response, :model)
     }}
  end

  defp invoke_stream_callback(chunk, callbacks) do
    maybe_invoke_chunk_callback(chunk, callbacks.on_chunk)
    maybe_invoke_meta_callback(chunk, callbacks.on_meta)
    invoke_stream_specific_callback(chunk, callbacks)
  end

  defp invoke_stream_specific_callback(%ReqLLM.StreamChunk{type: :content, text: text}, %{on_result: callback})
       when is_function(callback, 1) and is_binary(text),
       do: callback.(text)

  defp invoke_stream_specific_callback(%ReqLLM.StreamChunk{type: :thinking, text: text}, %{on_thinking: callback})
       when is_function(callback, 1) and is_binary(text),
       do: callback.(text)

  defp invoke_stream_specific_callback(%ReqLLM.StreamChunk{type: :tool_call} = chunk, %{on_tool_call: callback})
       when is_function(callback, 1),
       do: callback.(chunk)

  defp invoke_stream_specific_callback(_chunk, _callbacks), do: :ok

  defp user_contents(messages) when is_list(messages) do
    messages
    |> Enum.filter(&(message_role(&1) == :user))
    |> Enum.map(&message_content/1)
  end

  defp assistant_contents(messages) when is_list(messages) do
    messages
    |> Enum.filter(&(message_role(&1) == :assistant))
    |> Enum.map(&message_content/1)
  end

  defp message_role(message) when is_map(message) do
    case Map.get(message, :role, Map.get(message, "role")) do
      role when is_atom(role) -> role
      "user" -> :user
      "assistant" -> :assistant
      "tool" -> :tool
      "system" -> :system
      _ -> :unknown
    end
  end

  defp message_content(message) when is_map(message) do
    Map.get(message, :content, Map.get(message, "content"))
  end

  defp maybe_invoke_chunk_callback(_chunk, callback) when not is_function(callback, 1), do: :ok
  defp maybe_invoke_chunk_callback(chunk, callback), do: callback.(chunk)

  defp maybe_invoke_meta_callback(%ReqLLM.StreamChunk{type: :meta} = chunk, callback) when is_function(callback, 1),
    do: callback.(chunk)

  defp maybe_invoke_meta_callback(_chunk, _callback), do: :ok

  defp build_stream_content(text, nil), do: text
  defp build_stream_content(text, ""), do: text

  defp build_stream_content(text, thinking) do
    [
      %{type: :thinking, thinking: thinking},
      %{type: :text, text: text || ""}
    ]
  end

  defp stream_finish_reason(tool_calls, _finish_reason) when is_list(tool_calls) and tool_calls != [], do: :tool_calls
  defp stream_finish_reason(_tool_calls, finish_reason) when not is_nil(finish_reason), do: finish_reason
  defp stream_finish_reason(_tool_calls, _finish_reason), do: :stop

  defp wait_until(fun, timeout_ms \\ 500) when is_function(fun, 0) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    wait_until_loop(fun, deadline)
  end

  defp wait_until_loop(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(5)
        wait_until_loop(fun, deadline)
      end
    end
  end
end
