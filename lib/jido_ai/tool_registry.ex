defmodule Jido.AI.ToolRegistry do
  @moduledoc """
  A name-keyed execution registry for native Actions and Action catalog entries.

  Catalog IDs identify executions; registry keys identify the tools offered to
  the model. All operations return values and leave the caller's registry intact.
  """

  alias Jido.AI.ToolAdapter

  @type t :: %{String.t() => ToolAdapter.tool()}
  @type input :: nil | ToolAdapter.tool() | [ToolAdapter.tool()] | t()

  @doc "Normalizes a tool or collection of tools into an execution registry."
  @spec new(input()) :: {:ok, t()} | {:error, term()}
  def new(nil), do: {:ok, %{}}
  def new(module) when is_atom(module), do: new([module])
  def new(%Jido.Action.Catalog.Entry{} = entry), do: register(%{}, entry)

  def new(tools) when is_list(tools) do
    # Existing native-only list inputs use last-write-wins normalization.
    if Enum.all?(tools, &is_atom/1) do
      with :ok <- ToolAdapter.validate_actions(tools), do: {:ok, ToolAdapter.to_action_map(tools)}
    else
      build(tools)
    end
  end

  def new(tools) when is_map(tools) and not is_struct(tools) do
    if Enum.all?(Map.values(tools), &is_atom/1) and not Enum.all?(Map.keys(tools), &is_binary/1) do
      new(Map.values(tools))
    else
      Enum.reduce_while(tools, {:ok, %{}}, fn {name, tool}, {:ok, registry} ->
        case validate_mapping(name, tool) do
          :ok -> {:cont, {:ok, Map.put(registry, name, tool)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  def new(_), do: {:error, :invalid_tools}

  @doc "Registers a tool by its name. Replacing a different tool requires `replace: true`."
  @spec register(t(), ToolAdapter.tool(), keyword()) :: {:ok, t()} | {:error, term()}
  def register(registry, tool, opts \\ []) do
    with :ok <- ToolAdapter.validate(tool) do
      name = ToolAdapter.name(tool)

      case fetch(registry, name) do
        {:ok, ^tool} ->
          {:ok, registry}

        {:ok, _existing} ->
          if Keyword.get(opts, :replace) == true do
            {:ok, Map.put(registry, name, tool)}
          else
            {:error, {:tool_name_collision, name}}
          end

        :error ->
          {:ok, Map.put(registry, name, tool)}
      end
    end
  end

  @doc "Removes the tool with the given name."
  @spec unregister(t(), String.t()) :: t()
  def unregister(registry, name), do: Map.delete(registry, name)

  @doc "Fetches a tool by model-facing name."
  @spec fetch(t(), String.t()) :: {:ok, ToolAdapter.tool()} | :error
  def fetch(registry, name), do: Map.fetch(registry, name)

  @doc "Selects only the requested names, rejecting malformed or unknown names."
  @spec select(t(), [String.t()]) :: {:ok, t()} | {:error, term()}
  def select(registry, names) when is_list(names) do
    if Enum.all?(names, &is_binary/1) do
      case Enum.sort(Enum.uniq(names) -- Map.keys(registry)) do
        [] -> {:ok, Map.take(registry, names)}
        unknown -> {:error, {:unknown_allowed_tools, unknown}}
      end
    else
      {:error, :invalid_allowed_tools}
    end
  end

  def select(_registry, _names), do: {:error, :invalid_allowed_tools}

  @doc "Projects model-facing definitions using the registry keys as names."
  @spec definitions(t()) :: [ReqLLM.Tool.t()]
  def definitions(registry) do
    registry
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&definition/1)
  end

  @doc "Returns a stable digest of the names and execution definitions in a registry."
  @spec fingerprint(t()) :: String.t()
  def fingerprint(registry) do
    payload =
      registry
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn
        {name, module} when is_atom(module) ->
          {name, module}

        {name, entry} ->
          {:catalog_v2, name, ToolAdapter.entry_id(entry), ToolAdapter.action_module(entry), entry.version,
           ToolAdapter.description(entry), ToolAdapter.input_schema(entry),
           ToolAdapter.fingerprint_output_schema(entry), ToolAdapter.execution_timeout(entry),
           ToolAdapter.single_attempt?(entry)}
      end)

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(payload, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  @doc false
  def catalog_tools?(registry), do: Enum.any?(registry, fn {_name, tool} -> not is_atom(tool) end)

  @doc false
  def from_config(%{actions_by_name: registry}) when is_map(registry), do: registry
  def from_config(config), do: Map.new(List.wrap(config[:tools]), &{ToolAdapter.name(&1), &1})

  @doc false
  def initialize(tools) do
    with {:ok, registry} <- build(tools) do
      {:ok, project(registry, Enum.map(tools, &ToolAdapter.name/1))}
    end
  end

  @doc false
  def register_config(config, tool, opts) do
    registry = from_config(config)

    with {:ok, updated} <- register(registry, tool, opts) do
      names = ordered_names(config)
      name = ToolAdapter.name(tool)
      names = if is_atom(tool) or not Map.has_key?(registry, name), do: [name | names], else: names
      {:ok, Map.merge(config, project(updated, names))}
    end
  end

  @doc false
  def unregister_config(config, name) do
    registry = config |> from_config() |> unregister(name)
    Map.merge(config, project(registry, ordered_names(config)))
  end

  @doc false
  def project(registry, ordered_names) do
    names = Enum.uniq(ordered_names ++ Enum.sort(Map.keys(registry)))
    entries = for name <- names, {:ok, tool} <- [fetch(registry, name)], do: {name, tool}

    %{
      tools: Enum.map(entries, &elem(&1, 1)),
      actions_by_name: registry,
      reqllm_tools: Enum.map(entries, &definition/1)
    }
  end

  @doc false
  def ordered_names(config), do: Enum.map(List.wrap(config[:tools]), &ToolAdapter.name/1)

  defp definition({name, tool}), do: ToolAdapter.from_action(tool, name: name)

  defp build(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn tool, {:ok, registry} ->
      case register(registry, tool) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_mapping(name, tool) when is_binary(name) do
    with :ok <- ToolAdapter.validate(tool) do
      if is_atom(tool) or name == ToolAdapter.name(tool), do: :ok, else: {:error, :tool_name_mismatch}
    end
  end

  defp validate_mapping(_name, _tool), do: {:error, :invalid_tools}
end
