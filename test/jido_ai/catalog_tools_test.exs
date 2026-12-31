defmodule Jido.AI.CatalogToolsTest do
  use ExUnit.Case, async: true

  alias Jido.AI.{Observe, ToolAdapter, ToolInvocation, ToolRegistry, Turn}
  alias Jido.AI.Actions.ToolCalling.{ExecuteTool, ListTools}
  alias Jido.AI.Reasoning.ReAct.Config
  alias Jido.Action.Catalog.Entry
  alias ReqLLM.{StreamChunk, StreamResponse}

  defmodule SharedAction do
    use Jido.Action, name: "shared_catalog_action", description: "Shared catalog callback", schema: []

    @impl true
    def on_before_validate_params(%{"sku" => "block_validation"} = params) do
      Process.sleep(200)
      {:ok, params}
    end

    def on_before_validate_params(%{"sku" => "invalid_compiled_arguments"}) do
      {:error, Jido.Action.Error.validation_error("Private diagnostics for #{inspect(__MODULE__)}")}
    end

    def on_before_validate_params(params), do: {:ok, params}

    @impl true
    def run(params, context) do
      send(context.test_pid, {:catalog_call, params, Map.take(context, [:tool_entry_id, :tool_call_id, :actor])})

      if context[:report_budget?] do
        send(context.test_pid, {:budget, context.__jido_deadline_ms__ - System.monotonic_time(:millisecond)})
      end

      cond do
        workers = context[:timeout_workers] ->
          worker = self()
          prior = Agent.get_and_update(workers, &{&1, [worker | &1]})
          send(context.test_pid, {:catalog_worker, worker, Enum.any?(prior, &Process.alive?/1)})

          receive do
            :release -> {:ok, %{}}
          end

        context[:raise?] ->
          Map.fetch!(context, :unconfigured_setting)

        context[:business_error] ->
          {:error, Jido.Action.Error.execution_error(context.business_error, %{retry: false})}

        context[:diagnostic_with_effects?] ->
          error =
            Jido.Action.Error.execution_error("Private exception", %{
              original_exception: %KeyError{key: :missing, term: context},
              action: __MODULE__,
              stacktrace: []
            })

          compensation_error =
            Jido.Action.Error.execution_error("Compensation repeats private diagnostics", %{
              compensated: false,
              original_error: error,
              compensation_error: inspect(context)
            })

          {:error, compensation_error, [%Jido.Agent.StateOp.SetState{attrs: %{finished: true}}]}

        context[:timeout_result?] ->
          {:error, Jido.Action.Error.timeout_error("Unknown outcome")}

        true ->
          {:ok, %{"accepted" => true}}
      end
    end
  end

  setup do
    entries =
      for {name, field, type} <- [{"inventory_lookup", "sku", "string"}, {"license_check", "active", "boolean"}] do
        Entry.from_module!(SharedAction,
          id: "local:instance-42:#{name}:1",
          name: name,
          description: "Run #{name}",
          input_schema: %{
            "type" => "object",
            "properties" => %{field => %{"type" => type}},
            "required" => [field]
          },
          output_schema: %{"type" => "object", "properties" => %{"accepted" => %{"type" => "boolean"}}},
          metadata: %{internal_value: "private-catalog-metadata"}
        )
      end

    %{entries: entries}
  end

  test "projects each catalog definition using its own public schema", %{entries: [inventory, license]} do
    assert [first, second] = ToolAdapter.from_actions([inventory, license])
    assert first.name == "inventory_lookup"
    assert first.description == "Run inventory_lookup"
    assert first.parameter_schema["required"] == ["sku"]
    assert second.name == "license_check"
    assert second.parameter_schema["required"] == ["active"]
    assert ToolAdapter.action_module(inventory) == SharedAction
    assert ToolAdapter.output_schema(license) == license.output_schema
    refute inspect([first, second]) =~ inventory.id
    refute inspect([first, second]) =~ "private-catalog-metadata"
  end

  test "rejects malformed entries without including private values in errors", %{entries: [entry | _]} do
    assert :ok = ToolAdapter.validate(entry)
    assert {:error, {:invalid_catalog_tool, :invalid_name}} = ToolAdapter.validate(%{entry | name: "invalid.tool"})
    assert {:error, {:invalid_catalog_tool, :missing_id}} = ToolAdapter.validate(%{entry | id: ""})

    assert {:error, {:invalid_catalog_tool, :invalid_input_schema}} =
             ToolAdapter.validate(%{entry | input_schema: %{"type" => "array"}})
  end

  test "registry separates entry names, validates selection, and fingerprints replacements", %{
    entries: [inventory, license]
  } do
    assert {:ok, registry} = ToolRegistry.new([SharedAction, inventory, license])
    assert {:ok, ^inventory} = ToolRegistry.fetch(registry, inventory.name)
    assert {:ok, ^registry} = ToolRegistry.register(registry, license)
    assert {:ok, %{}} = ToolRegistry.select(registry, [])
    assert {:error, {:unknown_allowed_tools, ["missing"]}} = ToolRegistry.select(registry, ["missing"])
    assert {:error, :tool_name_mismatch} = ToolRegistry.new(%{"another_name" => inventory})

    replacement = %{license | id: "local:instance-43:license_check:1"}

    assert {:error, {:tool_name_collision, "license_check"}} = ToolRegistry.register(registry, replacement)
    assert {:ok, updated} = ToolRegistry.register(registry, replacement, replace: true)
    assert ToolRegistry.fingerprint(registry) != ToolRegistry.fingerprint(updated)
    assert {:ok, reordered} = ToolRegistry.new([license, inventory, SharedAction])
    assert ToolRegistry.fingerprint(registry) == ToolRegistry.fingerprint(reordered)
  end

  test "direct registration preserves ordered compatibility projections", %{entries: [inventory, license]} do
    agent = %Jido.Agent{state: %{}}
    assert {:ok, agent} = Jido.AI.register_tool_direct(agent, SharedAction)
    assert {:ok, agent} = Jido.AI.register_tool_direct(agent, inventory)
    assert {:ok, agent} = Jido.AI.register_tool_direct(agent, license)
    assert Jido.AI.list_tools(agent) == [license, inventory, SharedAction]
    assert Jido.AI.has_tool?(agent, inventory.name)

    replacement = %{inventory | id: "local:instance-43:inventory_lookup:1"}
    assert {:error, {:tool_name_collision, "inventory_lookup"}} = Jido.AI.register_tool_direct(agent, replacement)
    assert {:ok, agent} = Jido.AI.register_tool_direct(agent, replacement, replace: true)
    assert {:ok, agent} = Jido.AI.unregister_tool_direct(agent, license.name)

    assert %{actions_by_name: %{"inventory_lookup" => ^replacement}, reqllm_tools: definitions} =
             Jido.AI.get_strategy_config(agent)

    assert Enum.map(definitions, & &1.name) == [inventory.name, SharedAction.name()]
    refute Jido.AI.has_tool?(agent, license.name)
  end

  test "direct calls validate business arguments and own their entry identity", %{entries: [inventory, license]} do
    context = %{"tool_entry_id" => "spoofed", tool_entry_id: "stale", test_pid: self(), actor: :trusted}
    tools = [inventory, license, SharedAction]
    license_id = license.id

    calls = [
      %{id: "one", name: license.name, arguments: %{"active" => false}},
      %{id: "two", name: SharedAction.name(), arguments: %{"value" => 0}}
    ]

    assert {:ok, [%{raw_result: {:ok, _, []}}, %{raw_result: {:ok, _, []}}]} =
             Turn.run_tool_calls(calls, context, tools: tools)

    assert_receive {:catalog_call, %{"active" => false},
                    %{tool_entry_id: ^license_id, tool_call_id: "one", actor: :trusted}}

    assert_receive {:catalog_call, %{"value" => 0}, native_context}
    assert native_context == %{tool_call_id: "two", actor: :trusted}

    assert {:error, %{type: :validation, retryable?: false, details: %{tool_name: "inventory_lookup"}}, []} =
             Turn.execute("inventory_lookup", %{"active" => false}, context, tools: tools)

    refute_receive {:catalog_call, _, _}
  end

  test "malformed arguments cannot invoke a tool with an empty-object schema", %{entries: [entry | _]} do
    entry = %{entry | input_schema: %{"type" => "object", "properties" => %{}}}
    calls = for raw <- ["not-json", "null", "[]"], do: ReqLLM.ToolCall.new("call", entry.name, raw)

    assert {:ok, results} = Turn.run_tool_calls(calls, %{test_pid: self()}, tools: entry)
    assert Enum.all?(results, &match?(%{raw_result: {:error, %{type: :validation}, []}}, &1))
    refute_receive {:catalog_call, _, _}

    assert {:ok, _, []} = Turn.execute(entry.name, %{}, %{test_pid: self()}, tools: entry)
    assert_receive {:catalog_call, %{}, _}
  end

  test "stream decoding preserves lost and invalid arguments separately from an empty object" do
    tool = Entry.from_module!(SharedAction)

    for fragment <- ["{", "null", "{}"] do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      {:ok, handle} = StreamResponse.MetadataHandle.start_link(fn -> %{finish_reason: :tool_calls} end)

      stream = %StreamResponse{
        stream: [
          StreamChunk.tool_call(tool.name, %{}, %{id: "tc1", index: 0}),
          StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: fragment}}),
          StreamChunk.meta(%{finish_reason: :tool_calls})
        ],
        metadata_handle: handle,
        cancel: fn -> :ok end,
        model: model,
        context: ReqLLM.Context.new([])
      }

      assert {:ok, response} = StreamResponse.process_stream(stream)
      turn = Turn.from_response(response)
      assert {:ok, [result]} = Turn.run_tool_calls(turn.tool_calls, %{test_pid: self()}, tools: [tool])

      if fragment == "{}" do
        assert {:ok, _, []} = result.raw_result
        assert_received {:catalog_call, %{}, _}
      else
        assert {:error, %{type: :validation}, []} = result.raw_result
        refute_received {:catalog_call, _, _}
      end
    end
  end

  test "named execution returns registry errors without calling the action", %{entries: [first, second]} do
    params = %{tool_name: first.name, params: %{"sku" => "ABC"}}
    context = %{tools: [first, %{second | name: first.name}], test_pid: self()}
    assert {:error, {:tool_name_collision, "inventory_lookup"}} = ExecuteTool.run(params, context)

    assert {:error, {:invalid_catalog_tool, :missing_id}} =
             ExecuteTool.run(params, %{context | tools: [%{first | id: ""}]})

    refute_received {:catalog_call, _, _}
  end

  test "tool listing and named execution share a catalog registry without exposing its metadata", %{entries: entries} do
    [inventory, _] = entries
    context = %{tools: entries, test_pid: self()}
    assert {:ok, listing} = ListTools.run(%{allowed_tools: [inventory.name]}, context)
    assert [%{name: "inventory_lookup", schema: schema}] = listing.tools
    assert schema == inventory.input_schema
    refute inspect(listing) =~ inventory.id

    assert {:ok, %{tool_name: "inventory_lookup"}} =
             ExecuteTool.run(%{tool_name: inventory.name, params: %{"sku" => "ABC"}}, context)

    id = inventory.id
    assert_receive {:catalog_call, %{"sku" => "ABC"}, %{tool_entry_id: ^id}}
  end

  test "a business field with a schema keyword in its name remains a string key", %{entries: [entry | _]} do
    schema = %{"type" => "object", "properties" => %{"$ref" => %{"type" => "string"}}}
    entry = %{entry | input_schema: schema}
    assert :ok = ToolAdapter.validate(entry)
    assert ToolAdapter.from_action(entry).parameter_schema == schema

    assert {:ok, _, []} = Turn.execute(entry.name, %{"$ref" => "record"}, %{test_pid: self()}, tools: entry)
    assert_receive {:catalog_call, %{"$ref" => "record"}, _}
  end

  test "a direct catalog execution does not inherit Exec retries", %{entries: [entry | _]} do
    context = %{test_pid: self(), timeout_result?: true}

    assert {:error, %{type: :timeout}, []} =
             Turn.execute(entry.name, %{"sku" => "A123"}, context, tools: entry, log_level: :debug)

    assert_received {:catalog_call, %{"sku" => "A123"}, _}
    refute_received {:catalog_call, _, _}
  end

  test "unmarked direct calls honor the retry predicate supported by Exec", %{entries: [entry | _]} do
    owner = self()
    params = %{"sku" => "ABC"}
    context = %{test_pid: owner, timeout_result?: true}

    opts = [
      max_retries: 1,
      backoff: 0,
      retryable?: fn _reason ->
        send(owner, :predicate_called)
        false
      end
    ]

    observe_attempts = fn ->
      assert_received {:catalog_call, ^params, _}
      {received_now?(:predicate_called), received_now?({:catalog_call, params})}
    end

    # The locked Exec supports the predicate; the downstream pin ignores it.
    assert {:error, _} = Jido.Exec.run(SharedAction, params, context, opts)
    expected_attempts = observe_attempts.()

    assert {:error, %{type: :timeout}, []} = Turn.execute_module(SharedAction, params, context, opts)
    assert observe_attempts.() == expected_attempts

    assert {:error, %{type: :timeout}, []} = Turn.execute(entry.name, params, context, [tools: entry] ++ opts)
    assert observe_attempts.() == expected_attempts
  end

  defp received_now?({:catalog_call, params}) do
    receive do
      {:catalog_call, ^params, _} -> true
    after
      0 -> false
    end
  end

  defp received_now?(message) do
    receive do
      ^message -> true
    after
      0 -> false
    end
  end

  test "catalog timeouts use declarations and remain bounded by explicit limits", %{entries: [entry | _]} do
    entry = %{entry | timeout: 65_000}
    params = %{"sku" => "ABC"}
    context = %{test_pid: self(), report_budget?: true}

    for {opts, expected} <- [
          {[], 65_000},
          {[timeout: 90_000], 65_000},
          {[timeout: 10_000], 10_000},
          {[catalog_tool_timeout_cap_ms: 20_000], 20_000}
        ] do
      assert {:ok, _, []} = Turn.execute(entry.name, params, context, [tools: entry] ++ opts)
      assert_receive {:budget, remaining}
      assert remaining in (expected - 1_000)..expected
    end

    deadline = System.monotonic_time(:millisecond) + 2_000

    assert {:ok, _, []} =
             Turn.execute(entry.name, params, Map.put(context, :__jido_deadline_ms__, deadline), tools: entry)

    assert_receive {:budget, remaining}
    assert remaining in 1..2_000

    expired = Map.put(context, :__jido_deadline_ms__, System.monotonic_time(:millisecond) - 1)
    assert {:error, %{type: :timeout}, []} = Turn.execute(entry.name, params, expired, tools: entry)
    refute_received {:budget, _}

    for timeout <- [nil, 0] do
      inherited = %{entry | timeout: timeout}
      assert {:ok, _, []} = Turn.execute(entry.name, params, context, tools: inherited)
      assert_receive {:budget, remaining}
      assert remaining in 29_000..30_000
    end
  end

  test "Exec checks an inherited deadline before callback dispatch after compiled validation", %{entries: [entry | _]} do
    entry = %{entry | timeout: 100, metadata: %{single_attempt: true}}
    params = %{"sku" => "block_validation"}
    context = %{test_pid: self()}
    deadline = System.monotonic_time(:millisecond) + 30

    assert {:error, %{type: :timeout, retryable?: false}, []} =
             Turn.execute(entry.name, params, Map.put(context, :__jido_deadline_ms__, deadline), tools: entry)

    refute_received {:catalog_call, ^params, _}
  end

  test "compiled validation errors keep the catalog alias and discard internal diagnostics", %{entries: [entry | _]} do
    params = %{"sku" => "invalid_compiled_arguments"}

    assert {:error, %{type: :validation, details: %{tool_name: name}, retryable?: false} = error, []} =
             Turn.execute(entry.name, params, %{test_pid: self()}, tools: entry)

    assert name == entry.name
    refute inspect(error) =~ "Private diagnostics"
    refute_received {:catalog_call, ^params, _}
  end

  test "a direct Exec retry does not dispatch after an inherited deadline", %{entries: [entry | _]} do
    deadline = System.monotonic_time(:millisecond) + 200
    context = %{test_pid: self(), timeout_result?: true, __jido_deadline_ms__: deadline}
    params = %{"sku" => "ABC"}

    assert {:error, %{type: :timeout}, []} =
             Turn.execute(entry.name, params, context, tools: entry, max_retries: 1, backoff: 250)

    assert_received {:catalog_call, ^params, _}
    refute_received {:catalog_call, ^params, _}
  end

  test "Exec reaps timed-out catalog callbacks before retrying or returning", %{entries: [entry | _]} do
    for {metadata, attempts} <- [{%{}, 2}, {%{single_attempt: true}, 1}] do
      workers = start_supervised!({Agent, fn -> [] end}, id: attempts)
      entry = %{entry | timeout: 100, metadata: metadata}
      context = %{test_pid: self(), timeout_workers: workers}

      try do
        assert {:error, %{type: :timeout}, []} =
                 Turn.execute(entry.name, %{"sku" => "ABC"}, context, tools: entry, max_retries: 1, backoff: 0)

        for _ <- 1..attempts do
          assert_received {:catalog_worker, worker, false}
          refute Process.alive?(worker)
        end

        refute_received {:catalog_worker, _, _}
      after
        for worker <- Agent.get(workers, & &1), do: send(worker, :release)
      end
    end
  end

  test "catalog exception diagnostics stay private and allowed effects survive", %{entries: [entry | _]} do
    entry = %{entry | metadata: %{single_attempt: true}}
    owner = self()
    id = make_ref()
    call_id = "catalog-exception-privacy-probe"

    :telemetry.attach_many(
      id,
      [Observe.tool_execute(:stop), [:jido, :action, :start], [:jido, :action, :stop]],
      fn event, _, metadata, _ ->
        if metadata[:tool_call_id] == call_id or metadata[:action] == SharedAction do
          send(owner, {:privacy_probe, event, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    context = %{test_pid: owner, tool_call_id: call_id, internal_setting: "private-fixture-setting"}
    params = %{"sku" => "ABC"}

    assert {:error, %{retryable?: false}, []} =
             result = Turn.execute(entry.name, params, Map.put(context, :raise?, true), tools: entry)

    assert_receive {:privacy_probe, [:jido, :ai, :tool, :execute, :stop], metadata}

    assert {:error, %{retryable?: false}, [%Jido.Agent.StateOp.SetState{attrs: %{finished: true}}]} =
             with_effects =
             Turn.execute(entry.name, params, Map.put(context, :diagnostic_with_effects?, true), tools: entry)

    assert_receive {:privacy_probe, [:jido, :ai, :tool, :execute, :stop], effects_metadata}
    refute_received {:privacy_probe, [:jido, :action, _], _}

    public = inspect([result, with_effects, metadata, effects_metadata, Turn.format_tool_result_content(result)])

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

  test "the text of a public business error does not change its retry policy", %{entries: [entry | _]} do
    params = %{"sku" => "ABC"}

    for message <- ["Request declined", "Task exited: request declined"] do
      context = %{test_pid: self(), business_error: message}

      assert {:error, %{message: ^message, retryable?: false}, []} =
               Turn.execute(entry.name, params, context, tools: entry, max_retries: 1, backoff: 0)

      assert_received {:catalog_call, ^params, _}
      refute_received {:catalog_call, ^params, _}
    end
  end

  test "catalog policy validates trusted declarations and fingerprints only safe data", %{entries: [entry | _]} do
    opts = [default_timeout_ms: 15_000, max_retries: 1, retry_backoff_ms: 200]
    assert %{timeout_ms: 15_000, max_retries: 1, single_attempt?: false} = ToolInvocation.policy(entry, opts)
    assert %{timeout_ms: 15_000} = ToolInvocation.policy(%{entry | timeout: 0}, opts)

    for invalid <- [
          %{entry | timeout: -1},
          %{entry | timeout: "65000"},
          %{entry | metadata: %{single_attempt: "true"}},
          %{entry | metadata: %{"single_attempt" => true}}
        ] do
      assert {:error, {:invalid_catalog_tool, :invalid_execution_policy}} = ToolRegistry.new(invalid)
    end

    assert {:ok, base} = ToolRegistry.new(entry)
    digest = ToolRegistry.fingerprint(base)
    same = %{entry | timeout: 0, metadata: %{single_attempt: false, private: fn -> self() end}}
    assert ToolRegistry.fingerprint(%{entry.name => same}) == digest

    for change <- [%{entry | timeout: 5}, %{entry | metadata: %{single_attempt: true}}] do
      assert {:error, {:tool_name_collision, _}} = ToolRegistry.register(base, change)
      assert {:ok, updated} = ToolRegistry.register(base, change, replace: true)
      assert ToolRegistry.fingerprint(updated) != digest
    end

    opaque = %{entry | output_schema: %{callback: fn -> :private end}}
    same_opaque = %{entry | output_schema: %{callback: fn -> :different end}}
    assert ToolRegistry.fingerprint(%{entry.name => opaque}) == ToolRegistry.fingerprint(%{entry.name => same_opaque})
  end

  test "automatic idle windows include catalog budgets without changing explicit windows or native defaults", %{
    entries: [entry | _]
  } do
    entry = %{entry | timeout: 65_000, metadata: %{single_attempt: true}}

    assert Config.stream_timeout(Config.new(tools: entry)) == 125_050
    assert Config.stream_timeout(Config.new(tools: entry, catalog_tool_timeout_cap_ms: 20_000)) == 80_050
    assert Config.stream_timeout(Config.new(tools: entry, stream_timeout_ms: 100)) == 100
    assert Config.stream_timeout(Config.new(tools: SharedAction, catalog_tool_timeout_cap_ms: 20_000)) == 75_000
    assert Config.tool_heartbeat_ms(Config.new(tools: entry)) == 0

    assert_raise ArgumentError, ~r/catalog_tool_timeout_cap_ms/, fn ->
      Config.new(tools: entry, catalog_tool_timeout_cap_ms: 0)
    end
  end

  test "execution timeouts, retry backoff, idle windows and heartbeats fit BEAM timers", %{entries: [entry | _]} do
    max_timer = 4_294_967_295
    assert ToolInvocation.valid_timer?(max_timer)
    refute ToolInvocation.valid_timer?(max_timer + 1)

    assert_raise ArgumentError, ~r/tool_timeout_ms/, fn ->
      Config.new(tools: %{entry | timeout: max_timer + 1}, stream_timeout_ms: 100)
    end

    assert_raise ArgumentError, ~r/tool_retry_backoff_ms/, fn ->
      Config.new(tools: entry, tool_max_retries: 1, tool_retry_backoff_ms: max_timer + 1)
    end

    assert_raise ArgumentError, ~r/tool_task_budget_ms/, fn ->
      Config.new(tools: entry, tool_max_retries: 1, tool_retry_backoff_ms: max_timer, stream_timeout_ms: 100)
    end

    entry = %{entry | timeout: max_timer - 50, metadata: %{single_attempt: true}}

    assert_raise ArgumentError, ~r/stream_timeout_ms/, fn -> Config.new(tools: entry) end
    assert Config.stream_timeout(Config.new(tools: entry, stream_timeout_ms: max_timer)) == max_timer

    assert_raise ArgumentError, ~r/stream_timeout_ms/, fn ->
      Config.new(tools: entry, stream_timeout_ms: max_timer + 1)
    end

    assert_raise ArgumentError, ~r/tool_heartbeat_ms/, fn ->
      Config.new(tools: entry, stream_timeout_ms: 100, tool_heartbeat_ms: max_timer + 1)
    end

    assert Config.stream_timeout(Config.new(tools: entry, catalog_tool_timeout_cap_ms: 100)) == 75_000
  end

  test "single-attempt entries override explicit Exec retries, including through ExecuteTool", %{entries: [entry | _]} do
    params = %{"sku" => "ABC"}
    context = %{test_pid: self(), timeout_result?: true}

    assert {:error, %{type: :timeout, retryable?: true}, []} =
             Turn.execute(entry.name, params, context, tools: entry, max_retries: 1, backoff: 0)

    assert_received {:catalog_call, ^params, _}
    assert_received {:catalog_call, ^params, _}
    refute_received {:catalog_call, _, _}

    marked = %{entry | metadata: %{single_attempt: true}, timeout: 65_000}

    assert {:error, %{type: :timeout, retryable?: false}, []} =
             Turn.execute(entry.name, params, context, tools: marked, max_retries: 3, retryable?: fn _ -> true end)

    assert_received {:catalog_call, ^params, _}
    refute_received {:catalog_call, _, _}

    assert {:error, reason} =
             Jido.Exec.run(
               ExecuteTool,
               %{tool_name: entry.name, params: params},
               Map.merge(context, %{tools: marked, report_budget?: true}),
               timeout: 0,
               max_retries: 2,
               backoff: 0
             )

    refute Jido.Action.Error.retryable?(reason)
    assert_received {:catalog_call, ^params, _}
    assert_received {:budget, remaining}
    assert remaining in 29_000..30_000
    refute_received {:catalog_call, _, _}
  end
end
