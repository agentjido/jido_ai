defmodule Jido.AI.CatalogToolsTest do
  use ExUnit.Case, async: true

  alias Jido.AI.ToolAdapter
  alias Jido.Action.Catalog.Entry

  defmodule SharedAction do
    use Jido.Action, name: "shared_catalog_action", description: "Shared catalog callback", schema: []

    @impl true
    def run(params, context) do
      send(context.test_pid, {:catalog_call, params, Map.take(context, [:tool_entry_id, :tool_call_id, :actor])})
      {:ok, %{"accepted" => true}}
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
end
