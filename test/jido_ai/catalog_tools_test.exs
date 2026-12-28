defmodule Jido.AI.CatalogToolsTest do
  use ExUnit.Case, async: true

  alias Jido.AI.{ToolAdapter, ToolRegistry, Turn}
  alias Jido.AI.Actions.ToolCalling.{ExecuteTool, ListTools}
  alias Jido.Action.Catalog.Entry
  alias ReqLLM.{StreamChunk, StreamResponse}

  defmodule SharedAction do
    use Jido.Action, name: "shared_catalog_action", description: "Shared catalog callback", schema: []

    @impl true
    def run(params, context) do
      send(context.test_pid, {:catalog_call, params, Map.take(context, [:tool_entry_id, :tool_call_id, :actor])})

      if context[:timeout_result?],
        do: {:error, Jido.Action.Error.timeout_error("Unknown outcome")},
        else: {:ok, %{"accepted" => true}}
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
end
