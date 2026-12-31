defmodule Jido.AI.ToolAdapter do
  @moduledoc """
  Adapts Jido Action modules and catalog entries into ReqLLM.Tool structs.

  This module bridges Jido domain concepts (actions with schemas) to ReqLLM's
  tool representation.

  ## Design

  - **Schema-focused**: Tools use a noop callback; `Jido.AI.Turn` owns execution
  - **Adapter pattern**: Projects Action metadata into a `ReqLLM.Tool` struct
  - **Single source of truth**: All action→tool conversion goes through this module

  ## Usage

      # Convert action modules to ReqLLM tools
      tools = Jido.AI.ToolAdapter.from_actions([
        MyApp.Actions.Calculator,
        MyApp.Actions.Search
      ])

      # With options
      tools = Jido.AI.ToolAdapter.from_actions(actions,
        prefix: "myapp_",
        filter: fn mod -> mod.category() == :search end
      )

      # Use in LLM call
      ReqLLM.stream_text(model, messages, tools: tools)
  """

  alias Jido.Action.Catalog.Entry
  alias Jido.Action.Schema, as: ActionSchema

  @type tool :: module() | Entry.t()

  @schema_maps ~w($defs definitions dependencies dependentSchemas patternProperties properties)
  @schema_data ~w(const default enum examples)

  @doc "Returns the tool's model-facing name."
  @spec name(tool()) :: String.t()
  def name(%Entry{name: name}), do: name
  def name(module) when is_atom(module), do: module.name()

  @doc "Returns the local Action module that implements the tool."
  @spec action_module(tool()) :: module()
  def action_module(%Entry{module: module}), do: module
  def action_module(module) when is_atom(module), do: module

  @doc "Returns the public tool description."
  @spec description(tool()) :: String.t() | nil
  def description(%Entry{description: description}), do: description
  def description(module) when is_atom(module), do: module.description()

  @doc "Returns the tool's business input schema."
  @spec input_schema(tool()) :: term()
  def input_schema(%Entry{input_schema: schema}), do: schema
  def input_schema(module) when is_atom(module), do: module.schema()

  @doc "Returns the tool's output schema, when available."
  @spec output_schema(tool()) :: term()
  def output_schema(%Entry{output_schema: schema}), do: schema

  def output_schema(module) when is_atom(module) do
    if function_exported?(module, :output_schema, 0), do: module.output_schema()
  end

  @doc "Returns the catalog execution identity, or nil for a native Action."
  @spec entry_id(tool()) :: String.t() | nil
  def entry_id(%Entry{id: id}), do: id
  def entry_id(module) when is_atom(module), do: nil

  @doc "Returns the entry's per-attempt timeout in milliseconds, if declared."
  @spec execution_timeout(tool()) :: pos_integer() | nil
  def execution_timeout(%Entry{timeout: timeout}) when is_integer(timeout) and timeout > 0, do: timeout
  def execution_timeout(_tool), do: nil

  @doc "Whether the trusted entry prohibits automatic attempts after the first."
  @spec single_attempt?(tool() | nil) :: boolean()
  def single_attempt?(%Entry{metadata: %{single_attempt: true}}), do: true
  def single_attempt?(_tool), do: false

  @doc false
  def fingerprint_output_schema(tool) do
    schema = output_schema(tool)
    if json_data?(schema), do: schema, else: :opaque_output_schema
  end

  @doc "Validates an Action module or a trusted catalog entry for use as a tool."
  @spec validate(term()) :: :ok | {:error, term()}
  def validate(%Entry{} = entry) do
    cond do
      not non_blank_string?(entry.id) ->
        {:error, {:invalid_catalog_tool, :missing_id}}

      not ReqLLM.Tool.valid_name?(entry.name) ->
        {:error, {:invalid_catalog_tool, :invalid_name}}

      not non_blank_string?(entry.description) ->
        {:error, {:invalid_catalog_tool, :missing_description}}

      not executable_action?(entry.module) ->
        {:error, {:invalid_catalog_tool, :invalid_module}}

      not (is_nil(entry.version) or is_binary(entry.version)) ->
        {:error, {:invalid_catalog_tool, :invalid_version}}

      not valid_catalog_schema?(entry.input_schema) ->
        {:error, {:invalid_catalog_tool, :invalid_input_schema}}

      not valid_execution_policy?(entry) ->
        {:error, {:invalid_catalog_tool, :invalid_execution_policy}}

      true ->
        :ok
    end
  end

  def validate(module) when is_atom(module), do: validate_actions([module])
  def validate(_), do: {:error, :invalid_tools}

  defp valid_execution_policy?(%Entry{timeout: timeout, metadata: metadata}) do
    (is_nil(timeout) or (is_integer(timeout) and timeout >= 0)) and
      is_map(metadata) and not Map.has_key?(metadata, "single_attempt") and
      is_boolean(Map.get(metadata, :single_attempt, false))
  end

  defp non_blank_string?(value), do: is_binary(value) and String.valid?(value) and String.trim(value) != ""

  defp executable_action?(module) do
    is_atom(module) and validate_action_module(module) == :ok and
      function_exported?(module, :run, 2) and
      function_exported?(module, :validate_params, 1) and
      function_exported?(module, :__action_metadata__, 0)
  end

  defp valid_catalog_schema?(%{"type" => "object", "properties" => properties} = schema)
       when is_map(properties) do
    if json_data?(schema) and local_schema?(schema) do
      case ReqLLM.Schema.validate(%{}, schema) do
        {:ok, _} -> true
        {:error, %{tag: :json_schema_validation_failed}} -> true
        _ -> false
      end
    else
      false
    end
  end

  defp valid_catalog_schema?(_), do: false

  # Catalog schemas describe local data. Disallow foreign references and JSV
  # extensions that could invoke casts when validating a tool call.
  defp local_schema?(schema) when is_map(schema) do
    Enum.all?(schema, fn
      {"$ref", "#" <> _} ->
        true

      {"$ref", _} ->
        false

      {"$dynamicRef", _} ->
        false

      {"$recursiveRef", _} ->
        false

      {"x-jsv-" <> _, _} ->
        false

      {key, definitions} when key in @schema_maps and is_map(definitions) ->
        Enum.all?(Map.values(definitions), &local_schema?/1)

      {key, _} when key in @schema_data ->
        true

      {_key, child} ->
        local_schema?(child)
    end)
  end

  defp local_schema?(children) when is_list(children), do: Enum.all?(children, &local_schema?/1)
  defp local_schema?(_), do: true

  defp json_data?(map) when is_map(map) and not is_struct(map) do
    Enum.all?(map, fn {key, value} -> is_binary(key) and String.valid?(key) and json_data?(value) end)
  end

  defp json_data?(list) when is_list(list), do: Enum.all?(list, &json_data?/1)
  defp json_data?(string) when is_binary(string), do: String.valid?(string)
  defp json_data?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  # ============================================================================
  # Action Conversion
  # ============================================================================

  @doc """
  Converts Action modules and catalog entries into ReqLLM.Tool structs.

  The returned tools use a noop callback—they're purely for describing available
  actions to the LLM. Actual execution happens through `Jido.AI.Turn`.

  ## Arguments

    * `action_modules` - List of modules implementing the `Jido.Action` behaviour
    * `opts` - Optional keyword list of options

  ## Options

    * `:prefix` - String prefix to add to all tool names (e.g., `"myapp_"`)
    * `:filter` - Function `(module -> boolean)` to filter which actions to include
    * `:strict` - Whether to enable strict mode on the tools. When not set,
      auto-detects based on each action's `strict?/0` callback (defaults to `false`).

  ## Returns

    A list of `ReqLLM.Tool` structs

  ## Examples

      # Basic usage
      tools = Jido.AI.ToolAdapter.from_actions([MyApp.Actions.Add, MyApp.Actions.Search])

      # With prefix
      tools = Jido.AI.ToolAdapter.from_actions(actions, prefix: "calc_")
      # Tool names become "calc_add", "calc_search", etc.

      # With filter
      tools = Jido.AI.ToolAdapter.from_actions(actions,
        filter: fn mod -> mod.category() == :math end
      )
  """
  @spec from_actions([tool()], keyword()) :: [ReqLLM.Tool.t()]
  def from_actions(action_modules, opts \\ [])

  def from_actions(action_modules, opts) when is_list(action_modules) do
    filter_fn = Keyword.get(opts, :filter)

    tools =
      action_modules
      |> maybe_filter(filter_fn)
      |> Enum.map(&from_action(&1, Keyword.drop(opts, [:name, :filter])))

    # Check for duplicate tool names
    names = Enum.map(tools, & &1.name)
    duplicates = names -- Enum.uniq(names)

    if duplicates != [] do
      raise ArgumentError,
            "Duplicate tool names detected: #{inspect(Enum.uniq(duplicates))}. " <>
              "Each action must have a unique name."
    end

    tools
  end

  @doc """
  Converts an Action module or catalog entry into a ReqLLM.Tool struct.

  ## Arguments

    * `action_module` - A module implementing the `Jido.Action` behaviour
    * `opts` - Optional keyword list of options

  ## Options

    * `:prefix` - String prefix to add to the tool name (e.g., `"myapp_"`)
    * `:strict` - Whether to enable strict mode on the tool. When not set,
      auto-detects based on the action's `strict?/0` callback (defaults to `false`).

  ## Returns

    A `ReqLLM.Tool` struct

  ## Example

      tool = Jido.AI.ToolAdapter.from_action(MyApp.Actions.Calculator, prefix: "v2_")
      # => %ReqLLM.Tool{name: "v2_calculator", ...}
  """
  @spec from_action(tool(), keyword()) :: ReqLLM.Tool.t()
  def from_action(tool, opts \\ []) do
    prefix = Keyword.get(opts, :prefix)
    tool_name = Keyword.get_lazy(opts, :name, fn -> name(tool) end)
    strict = Keyword.get_lazy(opts, :strict, fn -> infer_strict?(tool) end)

    ReqLLM.Tool.new!(
      name: apply_prefix(tool_name, prefix),
      description: description(tool),
      parameter_schema: parameter_schema(tool, strict),
      callback: {__MODULE__, :noop_callback},
      strict: strict
    )
  end

  @doc false
  def parameter_schema(tool, strict \\ false)
  def parameter_schema(%Entry{input_schema: schema}, false), do: schema
  def parameter_schema(tool, strict), do: build_json_schema(input_schema(tool), strict)

  @doc """
  Normalizes tool input into an action lookup map (`%{name => module}`).

  Accepts any of the common tool container shapes used by actions/skills:

  - `nil` -> `%{}`
  - `%{"tool_name" => MyAction}` -> unchanged
  - `%{tool_name: MyAction}` -> `%{"tool_name" => MyAction}` when values are modules
  - `[MyAction, OtherAction]` -> `%{"my_action" => MyAction, "other_action" => OtherAction}`
  - `MyAction` -> `%{"my_action" => MyAction}`
  """
  @spec to_action_map(nil | map() | [module()] | module()) :: %{String.t() => module()}
  def to_action_map(nil), do: %{}

  def to_action_map(%{} = tools) do
    cond do
      Enum.all?(tools, fn {name, mod} -> is_binary(name) and valid_action_module?(mod) end) ->
        tools

      true ->
        tools
        |> Map.values()
        |> to_action_map()
    end
  end

  def to_action_map(modules) when is_list(modules) do
    modules
    |> Enum.filter(&valid_action_module?/1)
    |> Map.new(fn module -> {module.name(), module} end)
  end

  def to_action_map(module) when is_atom(module) do
    if valid_action_module?(module) do
      %{module.name() => module}
    else
      %{}
    end
  end

  def to_action_map(_), do: %{}

  @doc """
  Looks up an action module by tool name from a list of action modules.

  Useful for finding which action module corresponds to a tool name returned
  by an LLM.

  ## Arguments

    * `tool_name` - The name of the tool to look up
    * `action_modules` - List of action modules to search

  ## Returns

    * `{:ok, module}` - If found
    * `{:error, :not_found}` - If no action module has that tool name

  ## Example

      {:ok, module} = ToolAdapter.lookup_action("calculator", [Calculator, Search])
      # => {:ok, Calculator}

      {:error, :not_found} = ToolAdapter.lookup_action("unknown", [Calculator])
      # => {:error, :not_found}
  """
  @spec lookup_action(String.t(), [module()], keyword()) :: {:ok, module()} | {:error, :not_found}
  def lookup_action(tool_name, action_modules, opts \\ [])

  def lookup_action(tool_name, action_modules, opts) when is_binary(tool_name) and is_list(action_modules) do
    prefix = Keyword.get(opts, :prefix)

    case Enum.find(action_modules, fn mod -> apply_prefix(mod.name(), prefix) == tool_name end) do
      nil -> {:error, :not_found}
      module -> {:ok, module}
    end
  end

  @doc """
  Validates that all modules in the list implement the Jido.Action behaviour.

  Returns `:ok` if all modules are valid, or `{:error, {:invalid_action, module, reason}}`
  for the first invalid module found.

  ## Example

      :ok = ToolAdapter.validate_actions([Calculator, Search])
      {:error, {:invalid_action, BadModule, :missing_name}} = ToolAdapter.validate_actions([BadModule])
  """
  @spec validate_actions([module()]) :: :ok | {:error, {:invalid_action, module(), atom()}}
  def validate_actions(action_modules) when is_list(action_modules) do
    Enum.reduce_while(action_modules, :ok, fn module, :ok ->
      case validate_action_module(module) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_action, module, reason}}}
      end
    end)
  end

  defp validate_action_module(module) do
    cond do
      not Code.ensure_loaded?(module) -> {:error, :not_loaded}
      not function_exported?(module, :name, 0) -> {:error, :missing_name}
      not function_exported?(module, :description, 0) -> {:error, :missing_description}
      not function_exported?(module, :schema, 0) -> {:error, :missing_schema}
      true -> :ok
    end
  end

  defp valid_action_module?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :name, 0)
  end

  defp valid_action_module?(_), do: false

  # ============================================================================
  # Private Functions - Schema and Filtering
  # ============================================================================

  defp maybe_filter(modules, nil), do: modules

  defp maybe_filter(modules, filter_fn) when is_function(filter_fn, 1) do
    Enum.filter(modules, filter_fn)
  end

  defp build_json_schema(schema, strict?) do
    case schema |> action_schema_to_json_schema(strict?) |> enforce_no_additional_properties() do
      empty when empty == %{} ->
        %{"type" => "object", "properties" => %{}, "required" => [], "additionalProperties" => false}

      json_schema ->
        json_schema
    end
  end

  # Prefer the converter that accepts strictness. Keep the arity-one fallback
  # for compatible jido_action versions that do not accept options.
  defp action_schema_to_json_schema(schema, strict?) do
    Code.ensure_loaded!(ActionSchema)

    cond do
      function_exported?(ActionSchema, :to_json_schema, 2) ->
        apply(ActionSchema, :to_json_schema, [schema, [strict: strict?]])

      function_exported?(ActionSchema, :to_json_schema, 1) ->
        ActionSchema.to_json_schema(schema)

      true ->
        raise ArgumentError, "Jido.Action.Schema does not expose to_json_schema/1 or to_json_schema/2"
    end
  end

  defp enforce_no_additional_properties(schema) when is_map(schema) do
    schema
    |> Enum.map(fn {key, value} -> {key, enforce_no_additional_properties(value)} end)
    |> Map.new()
    |> maybe_put_additional_properties_false()
  end

  defp enforce_no_additional_properties(schema) when is_list(schema) do
    Enum.map(schema, &enforce_no_additional_properties/1)
  end

  defp enforce_no_additional_properties(schema), do: schema

  defp maybe_put_additional_properties_false(%{"type" => "object"} = schema) do
    Map.put_new(schema, "additionalProperties", false)
  end

  defp maybe_put_additional_properties_false(%{"properties" => _properties} = schema) do
    Map.put_new(schema, "additionalProperties", false)
  end

  defp maybe_put_additional_properties_false(schema), do: schema

  # Infers whether an action should use strict mode for LLM tool calling.
  #
  # Checks for a `strict?/0` callback on the action module, defaulting to false.
  # This callback is not part of the Jido.Action behaviour; it is detected via
  # `function_exported?/3` to keep this adapter decoupled from the action library.
  defp infer_strict?(%Entry{}), do: false

  defp infer_strict?(module) do
    if function_exported?(module, :strict?, 0), do: module.strict?(), else: false
  end

  @doc false
  @spec noop_callback(map()) :: {:ok, map()}
  def noop_callback(_args), do: {:ok, %{}}

  defp apply_prefix(name, nil), do: name
  defp apply_prefix(name, prefix) when is_binary(prefix), do: prefix <> name
end
