defmodule Jido.AI.TurnTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Jido.AI.Turn
  alias Jido.Action.Error, as: ActionError
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolResult

  @moduletag :unit

  defp decode_tool_content(content) when is_binary(content), do: Jason.decode!(content)

  defmodule Calculator do
    use Jido.Action,
      name: "calculator",
      description: "Test calculator",
      schema:
        Zoi.object(%{
          operation: Zoi.string(),
          a: Zoi.integer(),
          b: Zoi.integer()
        })

    def run(%{operation: "add", a: a, b: b}, _context), do: {:ok, %{result: a + b}}
    def run(_params, _context), do: {:error, :unsupported_operation}
  end

  defmodule ContextEcho do
    use Jido.Action,
      name: "context_echo",
      description: "Returns selected execution context flags",
      schema: Zoi.object(%{})

    def run(_params, context) do
      {:ok,
       %{
         origin: context[:origin],
         has_call_id: Map.has_key?(context, :call_id),
         has_tool_call_id: Map.has_key?(context, :tool_call_id),
         tool_call_id: context[:tool_call_id]
       }}
    end
  end

  defmodule InvocationContext do
    use Jido.Action,
      name: "invocation_context",
      description: "Returns invocation context fields",
      schema: Zoi.object(%{})

    def run(_params, context) do
      {:ok, Map.take(context, [:tool_call_id, :call_id, :origin, :nested])}
    end
  end

  defmodule ExecOptionProbe do
    use Jido.Action, name: "exec_option_probe", description: "Reports Exec routing and context", schema: []

    def run(_params, context) do
      {:ok,
       %{
         budget: context.__jido_deadline_ms__ - System.monotonic_time(:millisecond),
         instance?: self() in Task.Supervisor.children(context.supervisor),
         marker: Process.get(__MODULE__)
       }}
    end
  end

  defmodule ProbePropagator do
    @behaviour Jido.Exec.ContextPropagator

    @impl true
    def capture, do: Process.get(ExecOptionProbe)

    @impl true
    def attach(marker), do: Process.put(ExecOptionProbe, marker)

    @impl true
    def detach(previous) do
      Process.put(ExecOptionProbe, previous)
      :ok
    end
  end

  defmodule NestedInvocation do
    use Jido.Action,
      name: "nested_invocation",
      description: "Executes a child tool call",
      schema: Zoi.object(%{})

    def run(_params, context) do
      {:ok, [child]} =
        Jido.AI.Turn.run_tool_calls(
          [%{id: "child", name: "invocation_context", arguments: %{}}],
          context,
          tools: %{"invocation_context" => InvocationContext}
        )

      {:ok, %{parent_id: context[:tool_call_id], child: child.raw_result}}
    end
  end

  describe "invocation context identity" do
    test "native calls override conflicting identity without leaking between siblings or into the caller" do
      context = %{tool_call_id: "stale", call_id: "caller", origin: :test, nested: %{tenant: "acme"}}
      calls = for id <- ["first", "second"], do: %{id: id, name: InvocationContext.name(), arguments: %{}}

      assert {:ok, results} =
               Turn.run_tool_calls(calls, context, tools: %{InvocationContext.name() => InvocationContext})

      for {result, id} <- Enum.zip(results, ["first", "second"]) do
        assert result.raw_result == {:ok, %{context | tool_call_id: id}, []}
      end

      assert context.tool_call_id == "stale"
    end

    test "missing and empty IDs preserve caller identity or its absence" do
      tools = %{InvocationContext.name() => InvocationContext}

      for call <- [%{name: InvocationContext.name()}, %{id: "", name: InvocationContext.name()}],
          context <- [%{}, %{tool_call_id: "inherited"}] do
        assert {:ok, [%{raw_result: {:ok, ^context, []}}]} = Turn.run_tool_calls([call], context, tools: tools)
      end
    end

    test "normalizes non-map context before injecting native identity" do
      assert {:ok, [%{raw_result: {:ok, %{tool_call_id: "native"}, []}}]} =
               Turn.run_tool_calls([%{id: "native", name: InvocationContext.name()}], nil,
                 tools: %{InvocationContext.name() => InvocationContext}
               )
    end

    test "nested native execution receives child identity without changing the parent" do
      assert {:ok, [%{raw_result: {:ok, result, []}}]} =
               Turn.run_tool_calls([%{id: "parent", name: NestedInvocation.name()}], %{origin: :test},
                 tools: %{NestedInvocation.name() => NestedInvocation}
               )

      assert result == %{parent_id: "parent", child: {:ok, %{tool_call_id: "child", origin: :test}, []}}
    end
  end

  describe "from_response/2" do
    test "classifies final answer and extracts thinking/text content" do
      response = %{
        message: %{
          content: [
            %{type: :thinking, thinking: "let me think"},
            %{type: :text, text: "hello"},
            %{type: :text, text: "world"}
          ],
          metadata: %{response_id: "resp_plain_1"},
          tool_calls: nil
        },
        finish_reason: :stop,
        usage: %{input_tokens: 10, output_tokens: 5}
      }

      turn = Turn.from_response(response, model: "anthropic:claude-haiku-4-5")

      assert turn.type == :final_answer
      assert turn.text == "hello\nworld"
      assert Turn.assistant_content(turn) == "hello\nworld"
      assert Turn.result(turn) == "hello\nworld"
      assert turn.thinking_content == "let me think"
      assert turn.tool_calls == []
      assert turn.usage == %{input_tokens: 10, output_tokens: 5}
      assert turn.model == "anthropic:claude-haiku-4-5"
      assert turn.message_metadata == %{response_id: "resp_plain_1"}
    end

    test "classifies tool calls from finish reason and tool call payload" do
      response = %{
        message: %{
          content: "",
          tool_calls: [
            %{id: "tc_1", name: "calculator", arguments: %{a: 1, b: 2}}
          ]
        },
        finish_reason: :tool_calls,
        usage: %{"input_tokens" => "2", "output_tokens" => "3"}
      }

      turn = Turn.from_response(response)

      assert turn.type == :tool_calls
      assert length(turn.tool_calls) == 1
      assert turn.usage == %{input_tokens: 2, output_tokens: 3}
      assert Turn.needs_tools?(turn)
    end

    test "preserves nested provider usage metadata" do
      response = %{
        message: %{content: "hello", tool_calls: nil},
        finish_reason: :stop,
        usage: %{
          input_tokens: "10",
          output_tokens: "5",
          input_includes_cached: false,
          cost: %{
            total: "0.003",
            currency: "USD",
            line_items: [%{id: "001", cost: "0.001"}]
          }
        }
      }

      turn = Turn.from_response(response)

      assert turn.usage == %{
               input_tokens: 10,
               output_tokens: 5,
               input_includes_cached: false,
               cost: %{
                 total: 0.003,
                 currency: "USD",
                 line_items: [%{id: "001", cost: 0.001}]
               }
             }
    end

    test "uses ReqLLM.Response classification for canonical responses" do
      reasoning_details = [
        %ReqLLM.Message.ReasoningDetails{
          text: "Need a tool",
          signature: "sig_1",
          encrypted?: false,
          provider: :anthropic,
          format: "thinking/v1",
          index: 0,
          provider_data: %{}
        }
      ]

      response = %ReqLLM.Response{
        id: "resp_1",
        model: "anthropic:claude-haiku-4-5",
        context: ReqLLM.Context.new(),
        message:
          ReqLLM.Context.assistant("",
            tool_calls: [ReqLLM.ToolCall.new("tc_1", "calculator", ~s({"a":1,"b":2}))],
            metadata: %{response_id: "resp_1"}
          )
          |> Map.put(:reasoning_details, reasoning_details),
        stream?: false,
        stream: nil,
        usage: %{"input_tokens" => "4", "output_tokens" => "2"},
        finish_reason: :tool_calls,
        provider_meta: %{},
        error: nil
      }

      turn = Turn.from_response(response)

      assert turn.type == :tool_calls
      assert turn.text == ""
      assert turn.thinking_content == nil
      assert turn.reasoning_details == reasoning_details
      assert turn.tool_calls == [%{id: "tc_1", name: "calculator", arguments: %{"a" => 1, "b" => 2}}]
      assert turn.usage == %{input_tokens: 4, output_tokens: 2}
      assert turn.model == "anthropic:claude-haiku-4-5"
      assert turn.message_metadata == %{response_id: "resp_1"}
    end

    test "retains generated images from canonical and map responses" do
      image = ContentPart.image(<<1, 2, 3>>, "image/png")
      image_url = ContentPart.image_url("https://example.com/generated.png")

      response = %ReqLLM.Response{
        id: "resp_image",
        model: "openrouter:google/gemini-3-pro-image",
        context: ReqLLM.Context.new(),
        message: ReqLLM.Context.assistant([ContentPart.text("Generated:"), image, image_url]),
        stream?: false,
        stream: nil,
        usage: %{},
        finish_reason: :stop,
        provider_meta: %{},
        error: nil
      }

      turn = Turn.from_response(response)

      assert turn.text == "Generated:"
      assert turn.content_parts == [ContentPart.text("Generated:"), image, image_url]
      assert Turn.images(turn) == [image, image_url]
      assert Turn.result(turn) == turn.content_parts
      assert Turn.assistant_message(turn).content == turn.content_parts
      assert Turn.to_result_map(turn).content_parts == turn.content_parts

      map_turn =
        Turn.from_response(%{
          message: %{
            content: [
              %{"type" => "image_url", "url" => "https://example.com/generated.png"},
              %{"type" => "text", "text" => "Caption"}
            ]
          },
          finish_reason: :stop
        })

      assert map_turn.content_parts == [image_url, ContentPart.text("Caption")]
      assert Turn.result(map_turn) == map_turn.content_parts
    end

    test "retains ordered complete content parts from stream chunks" do
      image = ContentPart.image(<<1, 2, 3>>, "image/png")

      chunks = [
        ReqLLM.StreamChunk.text("Before "),
        ReqLLM.StreamChunk.text("image"),
        content_part_chunk(image),
        ReqLLM.StreamChunk.text("After")
      ]

      assert Turn.content_parts_from_chunks(chunks) == [
               ContentPart.text("Before image"),
               image,
               ContentPart.text("After")
             ]
    end

    test "propagates finish_reason from ReqLLM.Response for incomplete responses" do
      response = %ReqLLM.Response{
        id: "resp_incomplete",
        model: "test:model",
        context: ReqLLM.Context.new(),
        message: ReqLLM.Context.assistant("", metadata: %{}),
        stream?: false,
        stream: nil,
        usage: %{input_tokens: 5, output_tokens: 0},
        finish_reason: :incomplete,
        provider_meta: %{},
        error: nil
      }

      turn = Turn.from_response(response)

      assert turn.type == :final_answer
      assert turn.text == ""
      assert turn.finish_reason == :incomplete
    end

    test "propagates finish_reason from generic map responses" do
      response = %{
        message: %{content: "", tool_calls: nil},
        finish_reason: :incomplete,
        usage: %{input_tokens: 5, output_tokens: 0}
      }

      turn = Turn.from_response(response)

      assert turn.type == :final_answer
      assert turn.text == ""
      assert turn.finish_reason == :incomplete
    end

    test "normalizes string finish_reason values from generic map responses" do
      response = %{
        message: %{content: "", tool_calls: nil},
        finish_reason: "max_tokens",
        usage: %{input_tokens: 5, output_tokens: 0}
      }

      turn = Turn.from_response(response)

      assert turn.type == :final_answer
      assert turn.text == ""
      assert turn.finish_reason == :length
    end

    test "normalizes finish_reason in result maps" do
      turn =
        Turn.from_result_map(%{
          type: :final_answer,
          text: "",
          finish_reason: "content_filter",
          usage: %{input_tokens: 5, output_tokens: 0}
        })

      assert turn.finish_reason == :content_filter
    end

    test "finish_reason is :stop for normal successful responses" do
      response = %{
        message: %{content: "Hello!", tool_calls: nil},
        finish_reason: :stop,
        usage: %{input_tokens: 5, output_tokens: 3}
      }

      turn = Turn.from_response(response)

      assert turn.type == :final_answer
      assert turn.text == "Hello!"
      assert turn.finish_reason == :stop
    end

    test "finish_reason defaults to nil when not present in map response" do
      response = %{
        message: %{content: "Hello!", tool_calls: nil},
        usage: %{input_tokens: 5, output_tokens: 3}
      }

      turn = Turn.from_response(response)

      assert turn.type == :final_answer
      assert turn.finish_reason == nil
    end
  end

  describe "message projections" do
    test "projects assistant message metadata, reasoning_details, and tool messages as ReqLLM messages" do
      reasoning_details = [%{signature: "sig_123"}]

      turn =
        %Turn{
          type: :tool_calls,
          text: "",
          tool_calls: [%{id: "tc_1", name: "calculator", arguments: %{a: 5, b: 3}}],
          message_metadata: %{response_id: "resp_tool_round_1"},
          reasoning_details: reasoning_details
        }
        |> Turn.with_tool_results([
          %{id: "tc_1", name: "calculator", content: "{\"result\":8}", raw_result: {:ok, %{result: 8}, []}}
        ])

      assistant_message = Turn.assistant_message(turn)
      [tool_message] = Turn.tool_messages(turn)

      assert %ReqLLM.Message{} = assistant_message
      assert assistant_message.role == :assistant
      assert assistant_message.metadata == %{response_id: "resp_tool_round_1"}
      assert assistant_message.reasoning_details == reasoning_details
      assert [%ReqLLM.ToolCall{} = tool_call] = assistant_message.tool_calls
      assert tool_call.id == "tc_1"
      assert ReqLLM.ToolCall.name(tool_call) == "calculator"
      assert ReqLLM.ToolCall.args_map(tool_call) == %{"a" => 5, "b" => 3}

      assert %ReqLLM.Message{} = tool_message
      assert tool_message.role == :tool
      assert tool_message.tool_call_id == "tc_1"
      assert tool_message.name == "calculator"

      assert decode_tool_content(Turn.extract_from_content(tool_message.content)) == %{
               "ok" => true,
               "result" => %{"result" => 8}
             }
    end
  end

  describe "format_tool_result_content/1" do
    test "formats common success and error shapes" do
      assert decode_tool_content(Turn.format_tool_result_content({:ok, %{value: 1}})) == %{
               "ok" => true,
               "result" => %{"value" => 1}
             }

      assert decode_tool_content(Turn.format_tool_result_content({:error, %{message: "boom"}})) == %{
               "ok" => false,
               "error" => %{
                 "message" => "boom",
                 "type" => "execution_error",
                 "retryable?" => false,
                 "details" => %{}
               }
             }

      assert decode_tool_content(Turn.format_tool_result_content({:error, :badarg})) == %{
               "ok" => false,
               "error" => %{
                 "message" => "badarg",
                 "type" => "execution_error",
                 "retryable?" => false,
                 "details" => %{"reason" => "badarg"}
               }
             }
    end

    test "formats Jido.Action error structs without leaking struct metadata into details" do
      error = ActionError.execution_error("boom", %{step: :list, retry: false})

      assert decode_tool_content(Turn.format_tool_result_content({:error, error})) == %{
               "ok" => false,
               "error" => %{
                 "message" => "boom",
                 "type" => "execution_error",
                 "retryable?" => false,
                 "details" => %{"step" => "list", "retry" => false}
               }
             }
    end

    test "preserves explicit content parts alongside structured tool output" do
      image = ContentPart.image_url("https://example.com/chart.png")

      assert [
               %ContentPart{type: :text, text: encoded_payload},
               %ContentPart{type: :image_url, url: "https://example.com/chart.png"}
             ] =
               Turn.format_tool_result_content(
                 {:ok,
                  %{
                    "__content_parts__" => [image],
                    value: 1
                  }}
               )

      assert Jason.decode!(encoded_payload) == %{
               "ok" => true,
               "result" => %{
                 "output" => %{"value" => 1},
                 "content" => [%{"type" => "image_url", "url" => "https://example.com/chart.png"}]
               }
             }
    end

    test "map-based file content parts with non-UTF-8 binary data are excluded from JSON payload" do
      pdf_binary = <<0xE2, 0x28, 0xA1>>
      file_part = ContentPart.file(pdf_binary, "test.pdf", "application/pdf")

      assert [
               %ContentPart{type: :text, text: encoded_payload},
               %ContentPart{type: :file}
             ] =
               Turn.format_tool_result_content(
                 {:ok,
                  %{
                    "__content_parts__" => [file_part],
                    summary: "test result"
                  }}
               )

      decoded = Jason.decode!(encoded_payload)
      assert decoded["ok"] == true
      assert decoded["result"] == %{"summary" => "test result"}
    end

    test "ToolResult file content parts with non-UTF-8 binary data are excluded from JSON payload" do
      pdf_binary = <<0xE2, 0x28, 0xA1>>
      file_part = ContentPart.file(pdf_binary, "test.pdf", "application/pdf")

      assert [
               %ContentPart{type: :text, text: encoded_payload},
               %ContentPart{type: :file}
             ] =
               Turn.format_tool_result_content(
                 {:ok, %ToolResult{output: %{summary: "test result"}, content: [file_part], metadata: %{}}}
               )

      assert Jason.decode!(encoded_payload) == %{
               "ok" => true,
               "result" => %{"summary" => "test result"}
             }
    end

    test "bare file content-part lists with non-UTF-8 binary data omit JSON content payload" do
      pdf_binary = <<0xE2, 0x28, 0xA1>>
      file_part = ContentPart.file(pdf_binary, "test.pdf", "application/pdf")

      assert [
               %ContentPart{type: :text, text: encoded_payload},
               %ContentPart{type: :file}
             ] = Turn.format_tool_result_content({:ok, [file_part]})

      assert Jason.decode!(encoded_payload) == %{
               "ok" => true,
               "result" => nil
             }
    end

    test "map-based uploaded file references preserve media types outside JSON payload" do
      file_part = %{
        type: :file_id,
        file_id: "file_text",
        media_type: "text/plain",
        filename: "notes.txt",
        metadata: %{purpose: "fixture"}
      }

      assert [
               %ContentPart{type: :text, text: encoded_payload},
               %ContentPart{
                 type: :file,
                 file_id: "file_text",
                 media_type: "text/plain",
                 filename: "notes.txt",
                 metadata: %{purpose: "fixture"}
               }
             ] = Turn.format_tool_result_content({:ok, [file_part]})

      assert Jason.decode!(encoded_payload) == %{
               "ok" => true,
               "result" => nil
             }
    end
  end

  describe "run_tools/3" do
    test "executes tool calls and appends normalized tool results" do
      turn = %Turn{
        type: :tool_calls,
        text: "",
        tool_calls: [
          %{id: "tc_1", name: "calculator", arguments: %{"operation" => "add", "a" => 5, "b" => 3}}
        ]
      }

      context = %{tools: %{Calculator.name() => Calculator}}

      assert {:ok, updated_turn} = Turn.run_tools(turn, context, timeout: 1000)
      assert length(updated_turn.tool_results) == 1

      [tool_result] = updated_turn.tool_results
      assert tool_result.id == "tc_1"
      assert tool_result.name == "calculator"

      assert decode_tool_content(tool_result.content) == %{
               "ok" => true,
               "result" => %{"result" => 8}
             }

      assert tool_result.raw_result == {:ok, %{result: 8}, []}
    end

    test "returns original turn when no tool calls are requested" do
      turn = %Turn{type: :final_answer, text: "done", tool_calls: []}
      assert {:ok, ^turn} = Turn.run_tools(turn, %{})
    end

    test "passes native identity to the action and telemetry while preserving other context fields" do
      test_pid = self()
      handler_id = "turn-run-tools-stop-id-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_run_tools_1" do
              send(test_pid, {:stop_metadata, metadata})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      turn = %Turn{
        type: :tool_calls,
        text: "",
        tool_calls: [
          %{id: "tc_run_tools_1", name: "context_echo", arguments: %{}}
        ]
      }

      context = %{
        tools: %{ContextEcho.name() => ContextEcho},
        observability: %{emit_telemetry?: true},
        origin: :test
      }

      assert {:ok, updated_turn} = Turn.run_tools(turn, context)

      assert [
               %{
                 id: "tc_run_tools_1",
                 raw_result:
                   {:ok, %{origin: :test, has_call_id: false, has_tool_call_id: true, tool_call_id: "tc_run_tools_1"},
                    []}
               }
             ] = updated_turn.tool_results

      assert_receive {:stop_metadata, stop_metadata}
      assert stop_metadata.tool_call_id == "tc_run_tools_1"
      assert stop_metadata.call_id == "tc_run_tools_1"
    end
  end

  describe "tool execution telemetry" do
    test "native instructions retain instance routing, propagation, and Exec timeout and telemetry options" do
      supervisor = start_supervised!({Task.Supervisor, name: ExecOptionInstance.TaskSupervisor})
      context = %{supervisor: supervisor}
      caller = self()
      event = [:jido, :action, :start]
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          event,
          fn _, _, metadata, pid ->
            if metadata.action == ExecOptionProbe, do: send(pid, :exec_action_started)
          end,
          caller
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      Process.put(ExecOptionProbe, :instance_context)

      Mimic.copy(Jido.Exec)

      Mimic.stub(Jido.Exec, :run, fn %Jido.Instruction{opts: exec_opts} = instruction ->
        send(caller, {:instruction_timeout, Keyword.fetch(exec_opts, :timeout)})
        Mimic.call_original(Jido.Exec, :run, [instruction])
      end)

      opts = [
        jido: ExecOptionInstance,
        context_propagators: [ProbePropagator],
        context_propagator_failure_mode: :strict,
        catalog_tool_timeout_cap_ms: 100
      ]

      assert {:ok, %{instance?: true, marker: :instance_context, budget: budget}, []} =
               Turn.execute_module(ExecOptionProbe, %{}, context, opts)

      assert budget in 29_000..30_000
      assert_received {:instruction_timeout, {:ok, 30_000}}
      assert_received :exec_action_started

      for {timeout, expected} <- [{nil, :error}, {0, :error}, {:invalid, :error}, {2_000, {:ok, 2_000}}] do
        opts = [timeout: timeout, telemetry: :silent, tools: ExecOptionProbe] ++ opts

        assert {:ok, %{instance?: true, marker: :instance_context}, []} =
                 Turn.execute(ExecOptionProbe.name(), %{}, context, opts)

        assert_received {:instruction_timeout, ^expected}
        refute_received :exec_action_started
      end
    end

    test "execute_module emits duration_ms measurement on stop events" do
      test_pid = self()
      handler_id = "turn-stop-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_duration_1" do
              send(test_pid, {:stop_measurements, measurements})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, _result, _effects} =
               Turn.execute_module(
                 Calculator,
                 %{operation: "add", a: 1, b: 2},
                 %{observability: %{emit_telemetry?: true}, call_id: "tc_duration_1"}
               )

      assert_receive {:stop_measurements, measurements}
      assert is_integer(measurements.duration_ms)
      assert measurements.duration_ms >= 0
      assert is_integer(measurements.duration)
    end

    test "execute_module telemetry metadata does not change action context" do
      test_pid = self()
      stop_handler_id = "turn-stop-metadata-id-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          stop_handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_meta_1" do
              send(test_pid, {:stop_metadata, metadata})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(stop_handler_id) end)

      context = %{observability: %{emit_telemetry?: true}, origin: :test}

      assert {:ok, %{origin: :test, has_call_id: false, has_tool_call_id: false}, _effects} =
               Turn.execute_module(
                 ContextEcho,
                 %{},
                 context,
                 telemetry_metadata: %{call_id: "tc_meta_1", tool_call_id: "tc_meta_1"}
               )

      assert_receive {:stop_metadata, stop_metadata}
      assert stop_metadata.tool_call_id == "tc_meta_1"
      assert stop_metadata.call_id == "tc_meta_1"
    end

    test "execute telemetry uses tool_call_id from context" do
      test_pid = self()
      start_handler_id = "turn-start-id-#{System.unique_integer([:positive])}"
      stop_handler_id = "turn-stop-id-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          start_handler_id,
          [:jido, :ai, :tool, :execute, :start],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_ctx_1" do
              send(test_pid, {:start_metadata, metadata})
            end
          end,
          nil
        )

      :ok =
        :telemetry.attach(
          stop_handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_ctx_1" do
              send(test_pid, {:stop_metadata, metadata})
            end
          end,
          nil
        )

      on_exit(fn ->
        :telemetry.detach(start_handler_id)
        :telemetry.detach(stop_handler_id)
      end)

      assert {:ok, _result, _effects} =
               Turn.execute_module(
                 Calculator,
                 %{operation: "add", a: 1, b: 2},
                 %{observability: %{emit_telemetry?: true}, tool_call_id: "tc_ctx_1"}
               )

      assert_receive {:start_metadata, start_metadata}
      assert_receive {:stop_metadata, stop_metadata}
      assert start_metadata.tool_call_id == "tc_ctx_1"
      assert stop_metadata.tool_call_id == "tc_ctx_1"
    end

    test "execute telemetry falls back to call_id when tool_call_id is missing" do
      test_pid = self()
      stop_handler_id = "turn-stop-fallback-id-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          stop_handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_legacy_1" do
              send(test_pid, {:stop_metadata, metadata})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(stop_handler_id) end)

      assert {:ok, _result, _effects} =
               Turn.execute_module(
                 Calculator,
                 %{operation: "add", a: 1, b: 2},
                 %{observability: %{emit_telemetry?: true}, call_id: "tc_legacy_1"}
               )

      assert_receive {:stop_metadata, stop_metadata}
      assert stop_metadata.tool_call_id == "tc_legacy_1"
    end

    test "execute telemetry preserves nested tool_result payload values" do
      test_pid = self()
      stop_handler_id = "turn-stop-tool-result-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          stop_handler_id,
          [:jido, :ai, :tool, :execute, :stop],
          fn _event, _measurements, metadata, _config ->
            if metadata[:tool_call_id] == "tc_payload_1" do
              send(test_pid, {:stop_metadata, metadata})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(stop_handler_id) end)

      assert {:ok, _result, _effects} =
               Turn.execute_module(
                 Calculator,
                 %{operation: "add", a: 1, b: 2},
                 %{observability: %{emit_telemetry?: true}, tool_call_id: "tc_payload_1"}
               )

      assert_receive {:stop_metadata, stop_metadata}
      assert stop_metadata.result.status == :ok
      assert stop_metadata.result.value.type == :map
      assert stop_metadata.tool_result.result == 3
    end
  end

  describe "log_level propagation" do
    # By default, Jido.Exec.run uses :info as its log_level threshold, which causes
    # :notice-level "Executing ..." lines to appear on every tool call. The fix in
    # execute_internal/6 injects the global Jido observability config so callers can
    # control verbosity without patching Logger module levels at startup.

    test "execute_module suppresses action execution logs when log_level: :warning is passed" do
      log =
        capture_log(fn ->
          assert {:ok, _result, _effects} =
                   Turn.execute_module(
                     Calculator,
                     %{operation: "add", a: 1, b: 2},
                     %{},
                     log_level: :warning
                   )
        end)

      refute log =~ "Executing"
    end

    test "execute suppresses action execution logs when log_level: :warning is passed" do
      tools = %{Calculator.name() => Calculator}

      log =
        capture_log(fn ->
          assert {:ok, _result, _effects} =
                   Turn.execute(
                     Calculator.name(),
                     %{"operation" => "add", "a" => 1, "b" => 2},
                     %{},
                     tools: tools,
                     log_level: :warning
                   )
        end)

      refute log =~ "Executing"
    end

    test "run_tools suppresses action execution logs when log_level: :warning is in opts" do
      turn = %Turn{
        type: :tool_calls,
        text: "",
        tool_calls: [
          %{id: "tc_1", name: "calculator", arguments: %{"operation" => "add", "a" => 2, "b" => 3}}
        ]
      }

      context = %{tools: %{Calculator.name() => Calculator}}

      log =
        capture_log(fn ->
          assert {:ok, updated_turn} = Turn.run_tools(turn, context, log_level: :warning)
          assert length(updated_turn.tool_results) == 1
        end)

      refute log =~ "Executing"
    end

    test "execute_module respects global :jido telemetry log_level config" do
      # Temporarily override the global config to :warning and verify no Executing logs.
      original = Application.get_env(:jido, :telemetry, [])

      on_exit(fn -> Application.put_env(:jido, :telemetry, original) end)

      Application.put_env(:jido, :telemetry, Keyword.put(original, :log_level, :warning))

      log =
        capture_log(fn ->
          assert {:ok, _result, _effects} =
                   Turn.execute_module(
                     Calculator,
                     %{operation: "add", a: 3, b: 4},
                     %{}
                   )
        end)

      refute log =~ "Executing"
    end

    test "explicit log_level opt takes precedence over global config" do
      Mimic.copy(Jido.Observe.Config)
      Mimic.stub(Jido.Observe.Config, :action_log_level, fn -> :debug end)

      baseline =
        capture_log([level: :debug], fn ->
          assert {:ok, _, []} = Turn.execute_module(Calculator, %{operation: "add", a: 1, b: 1}, %{})
        end)

      assert baseline =~ "Starting execution of #{inspect(Calculator)}"

      # Explicit :warning in opts should win
      log =
        capture_log([level: :debug], fn ->
          assert {:ok, _result, _effects} =
                   Turn.execute_module(
                     Calculator,
                     %{operation: "add", a: 1, b: 1},
                     %{},
                     log_level: :warning
                   )
        end)

      refute log =~ "Starting execution of #{inspect(Calculator)}"
    end
  end

  defp content_part_chunk(content_part) do
    ReqLLM.StreamChunk.meta(%{})
    |> Map.put(:type, :content_part)
    |> Map.put(:content_part, content_part)
  end
end
