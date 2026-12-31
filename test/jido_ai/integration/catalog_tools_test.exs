defmodule Jido.AI.Integration.CatalogToolsTest do
  use ExUnit.Case, async: false
  use Mimic

  import ExUnit.CaptureLog
  import Jido.AI.Test

  alias Jido.AI
  alias Jido.AI.Reasoning.ReAct
  alias Jido.AI.Reasoning.ReAct.{Config, State, Token}
  alias Jido.AI.{Checkpoint, Observe}
  alias Jido.Action.Catalog.Entry

  @inventory_id "private-routing:instance-42:inventory:1"
  @license_id "private-routing:instance-42:license:1"

  defmodule SharedAction do
    use Jido.Action, name: "shared_catalog_callback", description: "Dispatch a catalog tool", schema: []

    @impl true
    def run(_params, %{mode: :revoked, tool_entry_id: id, test_pid: test_pid}) do
      send(test_pid, {:revoked, id})
      {:error, %{type: :not_authorized, message: "Grant no longer active", retryable?: false}}
    end

    def run(params, context) do
      identity = Map.take(context, [:tool_entry_id, :tool_call_id, :request_id, :actor, :path])
      visible_context = Map.take(context, [:state, :tool_context, "tool_entry_id"])
      send(context.test_pid, {:dispatched, self(), params, identity, visible_context})

      if context[:report_budget?] do
        send(context.test_pid, {:catalog_budget, context.__jido_deadline_ms__ - System.monotonic_time(:millisecond)})
      end

      case context[:mode] do
        :hold ->
          receive do
            :release -> {:ok, %{"accepted" => true}}
          end

        :task_exit ->
          Process.exit(self(), :kill)

        :exception ->
          Map.fetch!(context, :unconfigured_setting)

        :returned_exception ->
          {:error, KeyError.exception(key: :unconfigured_setting, term: context)}

        :invalid_result ->
          {:invalid, context.tool_entry_id}

        :business_error ->
          {:error, Jido.Action.Error.execution_error("Task exited: request declined", %{retry: false})}

        _ ->
          {:ok, %{"accepted" => true}}
      end
    end
  end

  defmodule RetryableAfterHook do
    def after_tool_call(_call, _result, _context) do
      error = %{type: :timeout, message: "After hook result", details: %{}, retryable?: true}
      {:ok, {:error, error, [%Jido.Agent.StateOp.SetState{attrs: %{finished: true}}]}}
    end
  end

  defmodule NativeAction do
    use Jido.Action,
      name: "native_tool",
      description: "Accept a count",
      schema: [count: [type: :integer, required: true]]

    @impl true
    def run(params, context) do
      send(context.test_pid, {:native, params, Map.take(context, [:tool_entry_id, "tool_entry_id"])})

      case context[:native_attempts] do
        nil ->
          {:ok, %{"count" => params.count}}

        counter ->
          case Agent.get_and_update(counter, &{&1, &1 + 1}) do
            0 -> {:error, Jido.Action.Error.timeout_error("Retry the native tool")}
            _ -> {:ok, %{"count" => params.count}}
          end
      end
    end
  end

  defmodule CatalogAgent do
    use Jido.AI.Agent,
      name: "catalog_tools_test_agent",
      tools: [NativeAction],
      streaming: false,
      catalog_tool_timeout_cap_ms: 20_000,
      tool_max_retries: 0

    @impl true
    def before_tool_call(call, context) do
      case {call.name, context[:rewrite]} do
        {"inventory_lookup", :invalid_arguments} -> {:ok, %{call | arguments: %{"sku" => false}}}
        {"inventory_lookup", :change_callback} -> {:ok, %{call | action_module: NativeAction}}
        _ -> {:ok, call}
      end
    end
  end

  defmodule NoTools do
    def transform_request(_request, _state, _config, _context), do: {:ok, %{tools: %{}}}
  end

  defmodule AddNative do
    def transform_request(_request, _state, _config, _context), do: {:ok, %{tools: [NativeAction]}}
  end

  defmodule ReplaceEntry do
    def transform_request(%{tools: %{"inventory_lookup" => entry}}, _state, _config, _context) do
      {:ok, %{tools: %{"inventory_lookup" => %{entry | id: "replacement-id"}}}}
    end
  end

  setup :set_mimic_from_context

  setup do
    if is_nil(Process.whereis(Jido)), do: start_supervised!({Jido, name: Jido})

    inventory =
      entry(
        "inventory_lookup",
        @inventory_id,
        %{
          "sku" => %{"type" => "string"},
          "filters" => %{
            "type" => "object",
            "properties" => %{
              "include_reserved" => %{"type" => "boolean"},
              "minimum" => %{"type" => "integer"},
              "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
              "options" => %{"type" => "object", "properties" => %{}}
            }
          }
        },
        ["sku"]
      )

    license = entry("license_check", @license_id, %{"active" => %{"type" => "boolean"}}, ["active"])
    %{inventory: inventory, license: license}
  end

  test "live registration exposes independent calls through the real ReAct worker", ctx do
    {:ok, pid} = start_agent(ctx)

    script =
      expect_react do
        user("Check both")
        call("inventory_lookup", %{"sku" => "ABC"}, id: "inventory-call")
        call("license_check", %{"active" => false}, id: "license-call")
        call("native_tool", %{"count" => 0}, id: "native-call")
        answer("Both checked.")
      end

    tool_context = %{
      "tool_entry_id" => "spoofed-string",
      tool_entry_id: "spoofed-atom",
      test_pid: self(),
      actor: :verified,
      path: ["existing"]
    }

    opts = [tool_context: tool_context, stream_event_timeout_ms: 5_000] ++ react_opts(script)
    assert {:ok, %{request: request, events: events}} = CatalogAgent.ask_stream(pid, "Check both", opts)
    events = Enum.to_list(events)
    assert {:ok, "Both checked."} = CatalogAgent.await(request, timeout: 5_000)

    assert_received {:dispatched, _, %{"sku" => "ABC"},
                     %{
                       tool_entry_id: @inventory_id,
                       tool_call_id: "inventory-call",
                       actor: :verified,
                       path: ["existing"],
                       request_id: request_id
                     }, public_context}

    assert request_id == request.id
    refute inspect(public_context) =~ "private-routing"
    refute inspect(public_context) =~ "spoofed"

    assert_received {:dispatched, _, %{"active" => false}, %{tool_entry_id: @license_id, tool_call_id: "license-call"},
                     _}

    assert_received {:native, %{count: 0}, empty}
    assert empty == %{}
    refute inspect(events) =~ "private-routing"

    assert {:ok, _} = AI.unregister_tool(pid, "inventory_lookup")
    assert {:ok, [ctx.license, NativeAction]} == AI.list_tools(pid)
    assert {:ok, false} = AI.has_tool?(pid, "inventory_lookup")
  end

  test "parallel calls use distinct entry identities and project only public provider fields", ctx do
    owner = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      [Observe.tool_execute(:start), Observe.tool_execute(:stop), Observe.tool(:start), Observe.tool(:complete)],
      fn event, _, metadata, _ -> send(owner, {:tool_telemetry, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    filters = %{"include_reserved" => false, "minimum" => 0, "tags" => [], "options" => %{}}
    inventory_args = %{"sku" => "ABC", "filters" => filters}

    stub_model(owner, [
      ReqLLM.ToolCall.new("inventory-call", "inventory_lookup", Jason.encode!(inventory_args)),
      ReqLLM.ToolCall.new("license-call", "license_check", ~s({"active":false})),
      ReqLLM.ToolCall.new("native-call", "native_tool", ~s({"count":0}))
    ])

    logs =
      capture_log(fn ->
        config = Config.new(tools: [ctx.inventory, NativeAction, ctx.license], streaming: false, tool_max_retries: 0)
        result = ReAct.run("Parallel tools", config, context: %{test_pid: owner})
        assert result.result == "Finished"
        refute inspect(result.trace) =~ "private-routing"
      end)

    assert_received {:provider, first_messages, [inventory, license, native]}
    assert inventory.name == "inventory_lookup"
    assert inventory.parameter_schema["required"] == ["sku"]
    assert license.name == "license_check"
    assert license.parameter_schema["required"] == ["active"]
    assert native.name == "native_tool"
    refute inspect([first_messages, inventory, license, native]) =~ "private-routing"
    refute inspect([inventory, license, native]) =~ "internal-catalog-metadata"
    assert_received {:provider, continuation_messages, _tools}
    refute inspect(continuation_messages) =~ "private-routing"

    assert_received {:dispatched, _, ^inventory_args, %{tool_entry_id: @inventory_id, tool_call_id: "inventory-call"},
                     _}

    assert_received {:dispatched, _, %{"active" => false}, %{tool_entry_id: @license_id, tool_call_id: "license-call"},
                     _}

    assert_received {:native, %{count: 0}, _}
    refute logs =~ "private-routing"

    assert_received {:tool_telemetry, [:jido, :ai, :tool, :execute, :start],
                     %{tool_name: "inventory_lookup"} = metadata}

    refute inspect(metadata) =~ "private-routing"
  end

  test "an agent applies its host cap without treating the native default as a ceiling", ctx do
    entry = %{ctx.inventory | timeout: 65_000, metadata: %{single_attempt: true}}
    {:ok, pid} = start_agent(%{ctx | inventory: entry})

    assert {:ok, request} = ask_inventory(pid, "Use the catalog cap", test_pid: self(), report_budget?: true)
    assert {:ok, "Finished"} = CatalogAgent.await(request, timeout: 5_000)
    assert_receive {:catalog_budget, remaining}
    assert remaining in 19_000..20_000
    assert {:ok, server} = Jido.AgentServer.state(pid)

    assert %{tool_timeout_ms: 15_000, tool_max_retries: 0, catalog_tool_timeout_cap_ms: 20_000} =
             AI.get_strategy_config(server.agent)
  end

  test "a mixed batch gives each execution slot its own budget and preserves native retries", ctx do
    owner = self()
    native_attempts = start_supervised!({Agent, fn -> 0 end})
    long = %{ctx.inventory | timeout: 1_500, metadata: %{single_attempt: true}}

    short = %{ctx.license | timeout: 40, metadata: %{single_attempt: true}}

    stub_model(owner, [
      ReqLLM.ToolCall.new("long", long.name, ~s({"sku":"ABC"})),
      ReqLLM.ToolCall.new("short", short.name, ~s({"active":false})),
      ReqLLM.ToolCall.new("native", NativeAction.name(), ~s({"count":0}))
    ])

    config =
      Config.new(
        tools: [long, short, NativeAction],
        streaming: false,
        tool_timeout_ms: 100,
        tool_max_retries: 1,
        tool_retry_backoff_ms: 20,
        tool_concurrency: 2
      )

    runner =
      Task.async(fn ->
        ReAct.run("Mixed budgets", config, context: %{test_pid: owner, mode: :hold, native_attempts: native_attempts})
      end)

    assert_receive {:dispatched, action, %{"sku" => "ABC"}, %{tool_entry_id: @inventory_id}, _}, 1_000
    assert_receive {:dispatched, short_worker, %{"active" => false}, %{tool_entry_id: @license_id}, _}, 1_000
    short_monitor = Process.monitor(short_worker)
    assert_receive {:DOWN, ^short_monitor, :process, ^short_worker, _}, 450

    assert_receive {:native, %{count: 0}, identity}, 450
    assert identity == %{}
    assert_receive {:native, %{count: 0}, %{}}, 300
    # Release the long call after the old shared 320ms watchdog would have fired.
    refute_receive {:dispatched, _, _, _, _}, 350
    send(action, :release)

    assert %{result: "Finished", trace: trace} = Task.await(runner, 2_000)

    assert [
             %{tool_call_id: "long", data: %{attempts: 1, result: {:ok, _, []}}},
             %{tool_call_id: "short", data: %{attempts: 1, result: {:error, %{type: :timeout, retryable?: false}, []}}},
             %{tool_call_id: "native", data: %{attempts: 2, result: {:ok, _, []}}}
           ] = Enum.filter(trace, &(&1.kind == :tool_completed))
  end

  test "cancelling a tool round prevents queued calls and retries while Exec reaps the active callback", ctx do
    owner = self()
    first = %{ctx.inventory | timeout: 500}
    second = %{ctx.license | timeout: 5_000, metadata: %{single_attempt: true}}

    stub_model(owner, [
      ReqLLM.ToolCall.new("first", first.name, ~s({"sku":"ABC"})),
      ReqLLM.ToolCall.new("queued", second.name, ~s({"active":false}))
    ])

    config = Config.new(tools: [first, second], streaming: false, tool_concurrency: 1, tool_max_retries: 2)

    runner =
      Task.async(fn ->
        ReAct.stream("Cancel this batch", config, context: %{test_pid: owner, mode: :hold}) |> Enum.to_list()
      end)

    assert_receive {:dispatched, action, _, %{tool_entry_id: @inventory_id}, _}, 1_000
    monitor = Process.monitor(action)

    try do
      send(runner.pid, {:react_stream_cancel, :requested})
      assert %{kind: :request_cancelled} = List.last(Task.await(runner, 1_000))
      assert_receive {:DOWN, ^monitor, :process, ^action, _}, 1_000
      refute_receive {:dispatched, _, _, _, _}, 150
    after
      send(action, :release)
    end
  end

  test "a marked catalog task exit is not replayed or exposed in tool errors", ctx do
    entry = %{ctx.inventory | metadata: %{single_attempt: true}}
    stub_model(self(), [ReqLLM.ToolCall.new("exit", entry.name, ~s({"sku":"ABC"}))])
    config = Config.new(tools: entry, streaming: false, tool_max_retries: 2, tool_retry_backoff_ms: 50)
    run = ReAct.run("Run once", config, context: %{test_pid: self(), mode: :task_exit})

    assert_received {:dispatched, _, _, %{tool_entry_id: @inventory_id}, _}
    refute_received {:dispatched, _, _, _, _}

    assert [%{data: %{attempts: 1, result: {:error, error, []}}}] =
             Enum.filter(run.trace, &(&1.kind == :tool_completed))

    assert %{type: :execution_error, retryable?: false, details: %{tool_name: "inventory_lookup"}} = error
    refute inspect(error) =~ "private-routing"
    refute inspect(error) =~ inspect(SharedAction)
  end

  for mode <- [:exception, :returned_exception, :invalid_result] do
    test "catalog #{mode} stays private in events and checkpoint history", ctx do
      entry = %{ctx.inventory | metadata: %{single_attempt: true}}
      stub_model(self(), [ReqLLM.ToolCall.new("raise", entry.name, ~s({"sku":"ABC"}))])
      config = Config.new(tools: entry, streaming: false)
      context = %{test_pid: self(), mode: unquote(mode), internal_setting: "private-fixture-setting"}
      events = ReAct.stream("Run once", config, context: context) |> Enum.to_list()

      assert_received {:dispatched, _, _, %{tool_entry_id: @inventory_id}, _}
      refute_received {:dispatched, _, _, _, _}
      assert_received {:provider, _, _}
      assert_received {:provider, continuation_messages, _}
      token = Enum.find_value(events, &checkpoint_token(&1, :after_tools))
      assert {:ok, payload} = Token.decode(token, config)
      public = inspect({events, continuation_messages, payload}, limit: :infinity, printable_limit: :infinity)

      for private <- [
            entry.id,
            context.internal_setting,
            inspect(SharedAction),
            "original_exception",
            "unconfigured_setting"
          ] do
        refute public =~ private
      end
    end
  end

  test "a catalog business error with an exit-looking message does not replay", ctx do
    stub_model(self(), [ReqLLM.ToolCall.new("business", ctx.inventory.name, ~s({"sku":"ABC"}))])
    config = Config.new(tools: ctx.inventory, streaming: false, tool_max_retries: 2, tool_retry_backoff_ms: 0)
    run = ReAct.run("Run once", config, context: %{test_pid: self(), mode: :business_error})

    assert_received {:dispatched, _, _, _, _}
    refute_received {:dispatched, _, _, _, _}

    assert [%{data: %{attempts: 1, result: {:error, error, []}}}] =
             Enum.filter(run.trace, &(&1.kind == :tool_completed))

    assert %{message: "Task exited: request declined", retryable?: false} = error
  end

  test "a marked result stays non-retryable after interception and keeps its allowed effects", ctx do
    entry = %{ctx.inventory | metadata: %{single_attempt: true}}
    stub_model(self(), [ReqLLM.ToolCall.new("hook", entry.name, ~s({"sku":"ABC"}))])
    config = Config.new(tools: entry, streaming: false, tool_max_retries: 2)
    run = ReAct.run("Run once", config, context: %{test_pid: self(), agent_module: RetryableAfterHook})

    assert_received {:dispatched, _, _, _, _}
    refute_received {:dispatched, _, _, _, _}
    [completed] = Enum.filter(run.trace, &(&1.kind == :tool_completed))

    assert %{
             attempts: 1,
             result: {:error, %{retryable?: false}, [%Jido.Agent.StateOp.SetState{attrs: %{finished: true}}]}
           } =
             completed.data

    assert_received {:provider, _, _}
    assert_received {:provider, continuation_messages, _}
    tool_message = Enum.find(continuation_messages, &(&1.role == :tool))
    assert %{content: content} = tool_message
    assert %{"error" => %{"retryable?" => false}} = Jason.decode!(content)
  end

  test "in-flight replacement keeps the selected identity and budget, with per-agent isolation", ctx do
    {:ok, first} = start_agent(ctx)
    other = %{ctx.inventory | id: "private-routing:other:inventory:1"}
    {:ok, second} = start_agent(%{ctx | inventory: other})

    replacement = %{
      ctx.inventory
      | id: "private-routing:instance-42:inventory:2",
        timeout: 2_000,
        metadata: %{single_attempt: true}
    }

    assert {:error, {:tool_name_collision, "inventory_lookup"}} = AI.register_tool(first, replacement)
    assert {:ok, request} = ask_inventory(first, "old invocation", test_pid: self(), mode: :hold, report_budget?: true)
    assert_receive {:dispatched, action, %{"sku" => "ABC"}, %{tool_entry_id: @inventory_id}, _}, 2_000
    assert_receive {:catalog_budget, old_remaining}
    assert old_remaining in 14_000..15_000
    assert {:ok, _} = AI.register_tool(first, replacement, replace: true)

    assert {:ok, other_request} = ask_inventory(second, "other agent", test_pid: self())
    other_id = other.id
    assert_receive {:dispatched, _, _, %{tool_entry_id: ^other_id}, _}, 2_000
    assert {:ok, "Finished"} = CatalogAgent.await(other_request, timeout: 5_000)

    send(action, :release)
    assert {:ok, "Finished"} = CatalogAgent.await(request, timeout: 5_000)
    assert {:ok, later} = ask_inventory(first, "new invocation", test_pid: self(), report_budget?: true)
    replacement_id = replacement.id
    assert_receive {:dispatched, _, _, %{tool_entry_id: ^replacement_id}, _}, 2_000
    assert_receive {:catalog_budget, new_remaining}
    assert new_remaining in 1_000..2_000
    assert {:ok, "Finished"} = CatalogAgent.await(later, timeout: 5_000)
  end

  test "overrides, empty allowlists and empty turn selection fail closed", ctx do
    {:ok, pid} = start_agent(ctx)
    assert {:error, :invalid_allowed_tools} = CatalogAgent.ask(pid, "bad restriction", allowed_tools: false)

    for {prompt, options} <- [
          {"empty allowlist", [allowed_tools: []]},
          {"scoped override", [tools: [ctx.license], allowed_tools: ["license_check"]]},
          {"empty turn", [request_transformer: NoTools]}
        ] do
      assert {:ok, request} = ask_inventory(pid, prompt, [test_pid: self()], options)
      assert {:ok, "Finished"} = CatalogAgent.await(request, timeout: 5_000)
      refute_received {:dispatched, _, _, _, _}
    end

    assert {:ok, request} = ask_inventory(pid, "swap attempt", [test_pid: self()], request_transformer: ReplaceEntry)
    assert {:error, _} = CatalogAgent.await(request, timeout: 5_000)
    refute_received {:dispatched, _, _, _, _}
  end

  test "unrestricted native transformers can supply actions and resume their selections" do
    script =
      expect_react do
        user("Count")
        call("native_tool", %{"count" => 3})
        answer("Counted")
      end

    config = Config.new(tools: [], request_transformer: AddNative, llm_opts: react_llm_opts(script))
    result = ReAct.run("Count", config, context: %{test_pid: self()})
    assert result.result == "Counted"
    assert_received {:native, %{count: 3}, _}
    assert {:ok, restored, _} = Token.decode_state(result.final_token, config)
    assert restored.active_tools == %{"native_tool" => NativeAction}
  end

  test "a transformer cannot extend a catalog, an allowlist or a request override", ctx do
    config =
      Config.new(
        tools: [ctx.inventory],
        request_transformer: AddNative,
        llm_opts: react_llm_opts(inventory_script("Count"))
      )

    assert %{result: {:invalid_request_tools, :not_a_subset}} = ReAct.run("Count", config)

    {:ok, pid} = start_agent(ctx)

    for restriction <- [[allowed_tools: []], [tools: []]] do
      options = [request_transformer: AddNative] ++ restriction
      assert {:ok, request} = ask_inventory(pid, "restricted", [test_pid: self()], options)
      assert {:error, _} = CatalogAgent.await(request, timeout: 5_000)
      refute_received {:native, _, _}
    end
  end

  test "concurrent registration rejects a collision without overwriting the winner", ctx do
    {:ok, pid} = start_agent(ctx)
    first = %{ctx.inventory | name: "shared_name"}
    second = %{ctx.license | name: "shared_name"}

    results =
      [first, second]
      |> Task.async_stream(&AI.register_tool(pid, &1), ordered: false)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert [{:error, {:tool_name_collision, "shared_name"}}] = Enum.filter(results, &match?({:error, _}, &1))
    assert get_in(AI.get_strategy_config(winner), [:actions_by_name, "shared_name"]) in [first, second]
    assert {:ok, tools} = AI.list_tools(pid)
    assert tools == AI.list_tools(winner)
  end

  test "guardrails see rewritten arguments before validation and interceptors cannot change the callback", ctx do
    {:ok, pid} = start_agent(ctx)
    owner = self()

    context = [
      test_pid: owner,
      rewrite: :invalid_arguments,
      __tool_guardrail_callback__: fn call ->
        send(owner, {:guardrail, call.arguments})
        :ok
      end
    ]

    assert {:ok, request} = ask_inventory(pid, "rewrite arguments", context)
    assert {:ok, "Finished"} = CatalogAgent.await(request, timeout: 5_000)
    assert_received {:guardrail, %{"sku" => false}}
    refute_received {:dispatched, _, _, _, _}

    assert {:ok, request} = ask_inventory(pid, "replace callback", test_pid: owner, rewrite: :change_callback)
    assert {:error, _} = CatalogAgent.await(request, timeout: 5_000)
    refute_received {:dispatched, _, _, _, _}
    refute_received {:native, _, _}
  end

  test "malformed model JSON is not treated as an empty business object", ctx do
    empty = entry("no_input", ctx.inventory.id, %{}, [])
    stub_model(self(), [ReqLLM.ToolCall.new("invalid", "no_input", "not-json")])
    config = Config.new(tools: [empty], streaming: false, tool_max_retries: 0)
    result = ReAct.run("Malformed invocation", config, context: %{test_pid: self()})

    assert Enum.any?(
             result.trace,
             &match?(%{kind: :tool_completed, data: %{result: {:error, %{type: :validation}, []}}}, &1)
           )

    refute_received {:dispatched, _, _, _, _}
  end

  test "checkpoints remove grants and stale tokens cannot redirect pending calls", ctx do
    {:ok, pid} = start_agent(ctx)
    {:ok, server} = Jido.AgentServer.state(pid)
    durable = server.agent.state |> Checkpoint.sanitize_state() |> Checkpoint.rehydrate_state()
    assert AI.list_tools(%{server.agent | state: durable}) == [NativeAction]
    refute inspect(durable) =~ "private-routing"

    script =
      expect_react do
        user("Resume")
        answer("Resumed")
      end

    config = Config.new(tools: [ctx.inventory, ctx.license], tool_max_retries: 0, llm_opts: react_llm_opts(script))
    state = State.new("Resume", config.system_prompt)
    selected = Map.take(config.tools, ["inventory_lookup"])

    pending = %ReAct.PendingToolCall{
      name: "inventory_lookup",
      id: "pending",
      arguments: %{"sku" => "ABC"},
      action_module: NativeAction
    }

    token =
      Token.issue(%{state | active_tools: selected, status: :awaiting_tools, pending_tool_calls: [pending]}, config)

    assert {:ok, restored, payload} = Token.decode_state(token, config)
    refute inspect(payload) =~ "private-routing"
    assert restored.active_tools == selected
    assert [%{action_module: nil}] = restored.pending_tool_calls

    assert {:ok, resumed} = ReAct.continue(token, config, context: %{test_pid: self()})
    assert %{result: "Resumed", termination_reason: :final_answer} = ReAct.collect_stream(resumed.events)
    assert_received {:dispatched, _, %{"sku" => "ABC"}, %{tool_entry_id: @inventory_id, tool_call_id: "pending"}, _}
    refute_received {:native, _, _}

    replacement = %{ctx.inventory | id: "private-routing:different:inventory:2"}
    changed = %{config | tools: Map.put(config.tools, "inventory_lookup", replacement)}
    assert {:error, :token_config_mismatch} = ReAct.continue(token, changed)
    assert {:error, :token_config_mismatch} = ReAct.continue(token, %{config | tools: %{}})
  end

  test "a marked after-LLM or pending checkpoint cannot replay a mixed round", ctx do
    inventory = %{ctx.inventory | timeout: 2_000, metadata: %{single_attempt: true, private: fn -> self() end}}
    native = ReqLLM.ToolCall.new("native", NativeAction.name(), ~s({"count":0}))

    stub_model(self(), [ReqLLM.ToolCall.new("protected", inventory.name, ~s({"sku":"ABC"})), native])

    config = Config.new(tools: [inventory, NativeAction], streaming: false)
    events = ReAct.stream("Run once", config, context: %{test_pid: self()}) |> Enum.to_list()
    assert_received {:dispatched, _, _, %{tool_entry_id: @inventory_id}, _}
    assert_received {:native, _, %{}}

    before_tools = Enum.find_value(events, &checkpoint_token(&1, :after_llm))
    after_tools = Enum.find_value(events, &checkpoint_token(&1, :after_tools))
    assert {:ok, unresolved, payload} = Token.decode_state(before_tools, config)
    assert unresolved.pending_tool_calls == []
    assert unresolved.unresolved_single_attempt_round?
    refute inspect(payload) =~ "private-routing"
    refute inspect(payload) =~ "#Function"

    assert {:ok, _} = ReAct.collect(before_tools, config, run_until_terminal?: false)
    assert {:ok, _} = Token.mark_cancelled(before_tools, config, :requested)

    assert {:error, :single_attempt_reconciliation_required} =
             ReAct.continue(before_tools, config, query: "Try again", context: %{test_pid: self()})

    pending = %ReAct.PendingToolCall{name: inventory.name, id: "in-flight", arguments: %{"sku" => "ABC"}}

    state = %{
      unresolved
      | status: :awaiting_tools,
        pending_tool_calls: [pending],
        unresolved_single_attempt_round?: false
    }

    assert {:error, :single_attempt_reconciliation_required} = ReAct.continue(Token.issue(state, config), config)

    for saved <- [unresolved, state, %{state | status: :cancelled}] do
      events =
        ReAct.stream_from_state(saved, config, query: "Try again", context: %{test_pid: self()}) |> Enum.to_list()

      assert %{kind: :request_failed, data: %{error: :single_attempt_reconciliation_required}} = List.last(events)
    end

    for replacement <- [%{inventory | timeout: 2_001}, %{inventory | metadata: %{single_attempt: false}}] do
      assert {:error, :token_config_mismatch} =
               ReAct.continue(before_tools, %{config | tools: Map.put(config.tools, inventory.name, replacement)})
    end

    capped = put_in(config.tool_exec.catalog_tool_timeout_cap_ms, 500)
    assert {:error, :token_config_mismatch} = ReAct.continue(before_tools, capped)

    assert {:ok, resumed} = ReAct.continue(after_tools, config, context: %{test_pid: self()})
    assert %{result: "Finished"} = ReAct.collect_stream(resumed.events)
    refute_received {:dispatched, _, _, _, _}
    refute_received {:native, _, _}
  end

  defp checkpoint_token(%{kind: :checkpoint, data: %{reason: reason, token: token}}, reason), do: token
  defp checkpoint_token(_event, _reason), do: nil

  test "state maps preserve empty and partial selections and reject replaced entries", ctx do
    config = Config.new(tools: [ctx.inventory, ctx.license], max_iterations: 1, tool_max_retries: 0)
    pending = %ReAct.PendingToolCall{name: ctx.inventory.name, id: "stock", arguments: %{"sku" => "ABC"}}
    state = %{State.new("Stock", nil) | status: :awaiting_tools, pending_tool_calls: [pending]}

    for names <- [[], [ctx.license.name]] do
      checkpoint = State.minimal_checkpoint_map(%{state | active_tools: Map.take(config.tools, names)})
      assert {:ok, restored} = State.from_checkpoint_map(checkpoint)
      events = ReAct.stream_from_state(restored, config, context: %{test_pid: self()}) |> Enum.to_list()

      assert Enum.any?(
               events,
               &match?(%{kind: :tool_completed, data: %{result: {:error, %{type: :unknown_tool}, []}}}, &1)
             )

      refute_received {:dispatched, _, _, _, _}
    end

    checkpoint = State.minimal_checkpoint_map(%{state | active_tools: config.tools})
    refute inspect(checkpoint) =~ "private-routing"
    assert {:ok, restored} = State.from_checkpoint_map(checkpoint)
    assert State.minimal_checkpoint_map(restored) == checkpoint
    changed = put_in(config.tools[ctx.inventory.name], %{ctx.inventory | id: "replacement"})
    events = ReAct.stream_from_state(restored, changed, context: %{test_pid: self()}) |> Enum.to_list()
    assert Enum.any?(events, &match?(%{kind: :request_failed, data: %{error: :token_config_mismatch}}, &1))
    refute_received {:dispatched, _, _, _, _}

    ReAct.stream_from_state(restored, config, context: %{test_pid: self()}) |> Stream.run()
    assert_received {:dispatched, _, %{"sku" => "ABC"}, %{tool_entry_id: @inventory_id}, _}
  end

  test "timeout and cancellation do not replay a dispatched call with retries disabled", ctx do
    script = inventory_script("Timeout invocation")

    config =
      Config.new(
        tools: [ctx.inventory],
        tool_max_retries: 0,
        tool_timeout_ms: 1_000,
        llm_opts: react_llm_opts(script)
      )

    context = %{test_pid: self(), mode: :hold, __jido_deadline_ms__: System.monotonic_time(:millisecond) + 250}
    result = ReAct.run("Timeout invocation", config, context: context)

    assert_received {:dispatched, timed_out_worker, _, %{tool_entry_id: @inventory_id}, _}
    refute Process.alive?(timed_out_worker)
    refute_received {:dispatched, _, _, _, _}

    assert Enum.any?(
             result.trace,
             &match?(%{kind: :tool_completed, data: %{result: {:error, %{type: :timeout}, _}}}, &1)
           )

    {:ok, pid} = start_agent(ctx)
    assert {:ok, request} = ask_inventory(pid, "cancel invocation", test_pid: self(), mode: :hold)
    assert_receive {:dispatched, action, _, %{tool_entry_id: @inventory_id}, _}, 2_000
    monitor = Process.monitor(action)
    assert :ok = CatalogAgent.cancel(pid, request_id: request.id)
    assert {:error, _} = CatalogAgent.await(request, timeout: 5_000)
    # Cancellation stops the run, but cannot take back work already handed to
    # Jido.Exec's supervised task. Let that invocation finish after cancellation.
    send(action, :release)
    assert_receive {:DOWN, ^monitor, :process, ^action, _}, 2_000
    refute_received {:dispatched, _, _, _, _}
  end

  test "host revocation is terminal and does not retry", ctx do
    {:ok, pid} = start_agent(ctx)
    assert {:ok, request} = ask_inventory(pid, "revoked grant", test_pid: self(), mode: :revoked)
    assert {:ok, "Finished"} = CatalogAgent.await(request, timeout: 5_000)
    assert_received {:revoked, @inventory_id}
    refute_received {:dispatched, _, _, _, _}
    refute_received {:revoked, _}
  end

  defp start_agent(%{inventory: inventory, license: license}) do
    {:ok, pid} = Jido.AgentServer.start_link(agent: CatalogAgent)
    assert {:ok, _} = AI.register_tool(pid, inventory)
    assert {:ok, _} = AI.register_tool(pid, license)
    {:ok, pid}
  end

  defp ask_inventory(pid, prompt, context, opts \\ []) do
    reset =
      Jido.Signal.new!(
        "ai.react.context.modify",
        %{
          op_id: Jido.Util.generate_id(),
          operation: %{type: :replace, reason: :manual, result_context: Jido.AI.Context.new()}
        },
        source: "/test/catalog_tools"
      )

    assert {:ok, _} = Jido.AgentServer.call(pid, reset)
    script = inventory_script(prompt)
    CatalogAgent.ask(pid, prompt, opts ++ react_opts(script) ++ [tool_context: Map.new(context)])
  end

  defp inventory_script(prompt) do
    expect_react do
      user(prompt)
      call("inventory_lookup", %{"sku" => "ABC"}, id: "inventory-call")
      answer("Finished")
    end
  end

  defp entry(name, id, properties, required) do
    Entry.from_module!(SharedAction,
      id: id,
      name: name,
      description: "Use #{name}",
      source: :runtime,
      input_schema: %{"type" => "object", "properties" => properties, "required" => required},
      metadata: %{internal: "internal-catalog-metadata"}
    )
  end

  defp stub_model(owner, calls) do
    Mimic.stub(ReqLLM.Generation, :generate_text, fn _model, messages, opts ->
      send(owner, {:provider, messages, opts[:tools]})

      if Enum.any?(messages, &(&1.role == :tool)) do
        {:ok, %{message: %{content: "Finished"}, finish_reason: :stop}}
      else
        {:ok, %{message: %{tool_calls: calls}, finish_reason: :tool_calls}}
      end
    end)
  end
end
