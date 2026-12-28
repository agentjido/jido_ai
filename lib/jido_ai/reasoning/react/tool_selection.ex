defmodule Jido.AI.Reasoning.ReAct.ToolSelection do
  @moduledoc """
  Helpers for resolving request-scoped tool registries in ReAct.

  This keeps tool selection deterministic across:

  - base strategy/runtime config
  - request-scoped `tools` overrides
  - request-scoped `allowed_tools` allowlists
  """

  alias Jido.AI.ToolRegistry

  @type tools_input :: ToolRegistry.input()
  @type tools_map :: ToolRegistry.t()

  @doc """
  Resolve an effective tool registry from a base registry plus optional overrides.

  `override_tools` replaces the base registry for the current request/run when present.
  `allowed_tools` filters the selected registry by tool name.
  """
  @spec resolve(tools_map(), tools_input(), [String.t()] | nil) ::
          {:ok, tools_map()} | {:error, term()}
  def resolve(base_tools, override_tools \\ nil, allowed_tools \\ nil) when is_map(base_tools) do
    with {:ok, selected_tools} <- select_base_or_override(base_tools, override_tools) do
      filter_allowed(selected_tools, allowed_tools)
    end
  end

  @doc """
  Normalize arbitrary tool input into a validated action map.
  """
  @spec normalize_input(tools_input()) :: {:ok, tools_map()} | {:error, term()}
  def normalize_input(tools), do: ToolRegistry.new(tools)

  @doc false
  def permitted?(selected, config) do
    # A native transformer can supply Actions on an unrestricted run as in v2.5.
    # A catalog or an explicit request restriction fixes the available bindings.
    subset?(selected, config.tools) or
      (not config.restrict_tools? and not is_nil(config.request_transformer) and
         not ToolRegistry.catalog_tools?(config.tools) and not ToolRegistry.catalog_tools?(selected))
  end

  defp subset?(selected, available) do
    Enum.all?(selected, fn {name, tool} -> ToolRegistry.fetch(available, name) === {:ok, tool} end)
  end

  @doc """
  Filter a tool registry by allowed tool names.
  """
  @spec filter_allowed(tools_map(), [String.t()] | nil) :: {:ok, tools_map()} | {:error, term()}
  def filter_allowed(tools, nil) when is_map(tools), do: {:ok, tools}

  def filter_allowed(tools, allowed_tools), do: ToolRegistry.select(tools, allowed_tools)

  defp select_base_or_override(base_tools, nil), do: {:ok, base_tools}
  defp select_base_or_override(_base_tools, override_tools), do: normalize_input(override_tools)
end
