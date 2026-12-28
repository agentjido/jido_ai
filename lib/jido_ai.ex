defmodule Jido.AI do
  @moduledoc """
  AI integration layer for the Jido ecosystem.

  Jido.AI provides a unified interface for AI interactions, built on ReqLLM and
  integrated with the Jido action framework.

  ## Features

  - Model aliases for semantic model references
  - Lightweight app-configured LLM defaults
  - Thin ReqLLM generation facades
  - Action-based AI workflows
  - Splode-based error handling

  ## Model Aliases

  Use semantic model aliases instead of hardcoded model strings:

      Jido.AI.resolve_model(:fast)      # => "provider:fast-model"
      Jido.AI.resolve_model(:capable)   # => "provider:capable-model"

  Configure custom aliases in your config:

      config :jido_ai,
        model_aliases: %{
          fast: "provider:your-fast-model",
          capable: "provider:your-capable-model"
        }

  Aliases can also point at full direct model specs when you need richer
  ReqLLM metadata, such as a custom OpenAI-compatible `base_url`:

      config :jido_ai,
        model_aliases: %{
          capable: %{
            provider: :openai,
            id: "moonshotai.kimi-k2.5",
            base_url: "https://proxy.example.com/v1"
          }
        }

  A broad list of provider/model IDs is available at: https://llmcatalog.dev

  ## LLM Defaults

  Configure small, role-based defaults for top-level generation helpers:

      config :jido_ai,
        llm_defaults: %{
          text: %{model: :fast, temperature: 0.2, max_tokens: 1024},
          object: %{model: :thinking, temperature: 0.0, max_tokens: 1024},
          stream: %{model: :fast, temperature: 0.2, max_tokens: 1024}
        }

  Then call the facade directly:

      {:ok, response} = Jido.AI.generate_text("Summarize this in one sentence.")
      {:ok, json} = Jido.AI.generate_object("Extract fields", schema)
      {:ok, stream} = Jido.AI.stream_text("Stream this response")

  ## Runtime Tool Management

  Register and unregister tools dynamically with running agents:

      # Register a new tool
      {:ok, agent} = Jido.AI.register_tool(agent_pid, MyApp.Tools.Calculator)

      # Unregister a tool by name
      {:ok, agent} = Jido.AI.unregister_tool(agent_pid, "calculator")

      # List registered tools
      {:ok, tools} = Jido.AI.list_tools(agent_pid)

      # Check if a tool is registered
      {:ok, true} = Jido.AI.has_tool?(agent_pid, "calculator")

  Tools must implement the `Jido.Action` behaviour (`name/0`, `schema/0`, `run/2`).

  """

  alias Jido.Agent.Strategy.State, as: StratState
  alias Jido.AI.ModelAliases
  alias Jido.AI.Reasoning.ReAct
  alias Jido.AI.ToolAdapter
  alias Jido.AI.ToolRegistry
  alias Jido.AI.Turn
  alias Jido.Action.Catalog.Entry
  alias ReqLLM.Context

  @type model_alias ::
          :fast | :capable | :thinking | :reasoning | :planning | :image | :embedding | atom()
  @type model_spec :: String.t()
  @type model_input :: model_alias() | ReqLLM.model_input()
  @type llm_kind :: :text | :object | :stream
  @type llm_generation_opts :: %{
          optional(:model) => model_input(),
          optional(:system_prompt) => String.t(),
          optional(:max_tokens) => non_neg_integer(),
          optional(:temperature) => number(),
          optional(:timeout) => pos_integer()
        }

  @default_llm_defaults %{
    text: %{
      model: :fast,
      temperature: 0.2,
      max_tokens: 1024,
      timeout: 30_000
    },
    object: %{
      model: :thinking,
      temperature: 0.0,
      max_tokens: 1024,
      timeout: 30_000
    },
    stream: %{
      model: :fast,
      temperature: 0.2,
      max_tokens: 1024,
      timeout: 30_000
    }
  }

  @doc """
  Returns all configured model aliases merged with defaults.

  User overrides from `config :jido_ai, :model_aliases` are merged on top of built-in defaults.

  ## Examples

      iex> aliases = Jido.AI.model_aliases()
      iex> is_binary(aliases[:fast])
      true
  """
  @spec model_aliases() :: %{model_alias() => ReqLLM.model_input()}
  def model_aliases, do: ModelAliases.model_aliases()

  @doc """
  Returns configured LLM generation defaults merged with built-in defaults.

  Configure under `config :jido_ai, :llm_defaults`.
  """
  @spec llm_defaults() :: %{llm_kind() => llm_generation_opts()}
  def llm_defaults do
    configured = Application.get_env(:jido_ai, :llm_defaults, %{})

    Map.merge(@default_llm_defaults, configured, fn _kind, default_opts, configured_opts ->
      if is_map(configured_opts) do
        Map.merge(default_opts, configured_opts)
      else
        default_opts
      end
    end)
  end

  @doc """
  Returns defaults for a specific generation kind: `:text`, `:object`, or `:stream`.
  """
  @spec llm_defaults(llm_kind()) :: llm_generation_opts()
  def llm_defaults(kind) when kind in [:text, :object, :stream] do
    Map.fetch!(llm_defaults(), kind)
  end

  def llm_defaults(kind) do
    raise ArgumentError,
          "Unknown LLM defaults kind: #{inspect(kind)}. " <>
            "Expected one of: :text, :object, :stream"
  end

  @doc """
  Resolves a model alias or passes through a direct ReqLLM model input.

  Model aliases are atoms like `:fast`, `:capable`, `:reasoning` that map
  to full ReqLLM model specifications. Both alias values and direct model
  inputs may be strings, ReqLLM tuples, inline maps, or `%LLMDB.Model{}`
  structs.

  ## Arguments

    * `model` - Either a model alias atom or a direct ReqLLM model input

  ## Returns

    A resolved ReqLLM model input.

  ## Examples

      iex> String.contains?(Jido.AI.resolve_model(:fast), ":")
      true

      iex> Jido.AI.resolve_model("openai:gpt-4")
      "openai:gpt-4"

      iex> Jido.AI.resolve_model({:openai, "gpt-4.1", []})
      {:openai, "gpt-4.1", []}

      Jido.AI.resolve_model(:unknown_alias)
      # raises ArgumentError with unknown alias message
  """
  @spec resolve_model(model_input()) :: ReqLLM.model_input()
  def resolve_model(model) when is_atom(model), do: ModelAliases.resolve_model(model)
  def resolve_model(model) when is_binary(model), do: model
  def resolve_model(%LLMDB.Model{} = model), do: model
  def resolve_model(model) when is_map(model) and not is_struct(model), do: model

  def resolve_model({provider, model_id, provider_opts} = model)
      when is_atom(provider) and is_binary(model_id) and is_list(provider_opts),
      do: model

  def resolve_model({provider, provider_opts} = model)
      when is_atom(provider) and is_list(provider_opts),
      do: model

  def resolve_model(model) do
    raise ArgumentError,
          "invalid model input #{inspect(model)}. " <>
            "Expected a model alias, string spec, ReqLLM tuple spec, inline model map, or %LLMDB.Model{}."
  end

  @doc """
  Returns a stable human-readable label for a model input.
  """
  @spec model_label(model_input()) :: String.t()
  def model_label(model) when is_atom(model), do: model |> resolve_model() |> model_label()
  def model_label(model) when is_binary(model), do: model

  def model_label(model) do
    case ReqLLM.model(model) do
      {:ok, %LLMDB.Model{} = normalized} -> format_model_label(normalized)
      _ -> inspect(model)
    end
  end

  @doc false
  @spec model_fingerprint_segment(model_input()) :: String.t()
  def model_fingerprint_segment(model) when is_atom(model),
    do: model |> resolve_model() |> model_fingerprint_segment()

  def model_fingerprint_segment(model) when is_binary(model), do: model

  def model_fingerprint_segment(model) do
    model
    |> fingerprint_model_term()
    |> :erlang.term_to_binary([:deterministic])
    |> Base.url_encode64(padding: false)
  end

  @doc false
  @spec provider_opt_keys(model_input()) :: %{optional(String.t()) => atom()}
  def provider_opt_keys(model) do
    with {:ok, %LLMDB.Model{} = normalized} <- ReqLLM.model(resolve_model(model)),
         provider when is_atom(provider) <- Map.get(normalized, :provider),
         {:ok, provider_mod} <- ReqLLM.provider(provider),
         true <- function_exported?(provider_mod, :provider_schema, 0) do
      provider_mod.provider_schema().schema
      |> Keyword.keys()
      |> Enum.map(&{Atom.to_string(&1), &1})
      |> Map.new()
    else
      _ -> %{}
    end
  end

  @doc """
  Thin facade for `ReqLLM.Generation.generate_text/3`.

  `opts` supports:

  - `:model` - model alias or direct model spec
  - `:system_prompt` - optional system prompt
  - `:max_tokens`, `:temperature`, `:timeout`
  - Any other ReqLLM options (e.g. `:tools`, `:tool_choice`) as pass-through options
  """
  @spec generate_text(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def generate_text(input, opts \\ []) when is_list(opts) do
    defaults = llm_defaults(:text)
    model = resolve_generation_model(opts, defaults)
    system_prompt = Keyword.get(opts, :system_prompt, defaults[:system_prompt])

    with {:ok, req_context} <- normalize_context(input, system_prompt) do
      ReqLLM.Generation.generate_text(model, req_context.messages, build_reqllm_opts(opts, defaults))
    end
  end

  @doc """
  Thin facade for `ReqLLM.Generation.generate_object/4`.

  `opts` has the same behavior as `generate_text/2`.
  """
  @spec generate_object(term(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def generate_object(input, object_schema, opts \\ []) when is_list(opts) do
    defaults = llm_defaults(:object)
    model = resolve_generation_model(opts, defaults)
    system_prompt = Keyword.get(opts, :system_prompt, defaults[:system_prompt])

    with {:ok, req_context} <- normalize_context(input, system_prompt) do
      ReqLLM.Generation.generate_object(
        model,
        req_context.messages,
        object_schema,
        build_reqllm_opts(opts, defaults)
      )
    end
  end

  @doc """
  Thin facade for `ReqLLM.stream_text/3`.

  Returns ReqLLM stream response directly.
  """
  @spec stream_text(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def stream_text(input, opts \\ []) when is_list(opts) do
    defaults = llm_defaults(:stream)
    model = resolve_generation_model(opts, defaults)
    system_prompt = Keyword.get(opts, :system_prompt, defaults[:system_prompt])

    with {:ok, req_context} <- normalize_context(input, system_prompt) do
      ReqLLM.stream_text(model, req_context.messages, build_reqllm_opts(opts, defaults))
    end
  end

  @doc """
  Convenience helper that returns extracted response text.
  """
  @spec ask(term(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def ask(input, opts \\ []) when is_list(opts) do
    with {:ok, response} <- generate_text(input, opts) do
      {:ok, Turn.extract_text(response)}
    end
  end

  # ============================================================================
  # Tool Management API
  # ============================================================================

  @doc """
  Registers a tool module with a running agent.

  Pass a compiled Action module or a trusted `Jido.Action.Catalog.Entry`.
  Catalog entries keep their model-facing names even when they share an Action
  module. The Action receives the selected entry's ID as `context.tool_entry_id`.

  ## Options

    * `:timeout` - Call timeout in milliseconds (default: 5000)
    * `:validate` - Validate native modules before sending the signal (default: true).
      Catalog entries are always validated.
    * `:replace` - Replace a different tool with the same name (default: false).

  ## Examples

      {:ok, agent} = Jido.AI.register_tool(agent_pid, MyApp.Tools.Calculator)
      {:error, :not_a_tool} = Jido.AI.register_tool(agent_pid, NotATool)

  """
  @spec register_tool(GenServer.server(), ToolAdapter.tool(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def register_tool(agent_server, tool, opts \\ []) do
    with :ok <- validate_registration(tool, opts) do
      do_register_tool(agent_server, tool, opts)
    end
  end

  @doc """
  Unregisters a tool from a running agent by name.

  ## Options

    * `:timeout` - Call timeout in milliseconds (default: 5000)

  ## Examples

      {:ok, agent} = Jido.AI.unregister_tool(agent_pid, "calculator")

  """
  @spec unregister_tool(GenServer.server(), String.t(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def unregister_tool(agent_server, tool_name, opts \\ []) when is_binary(tool_name) do
    timeout = Keyword.get(opts, :timeout, 5000)

    signal =
      Jido.Signal.new!("ai.react.unregister_tool", %{tool_name: tool_name}, source: "/jido/ai")

    case Jido.AgentServer.call(agent_server, signal, timeout) do
      {:ok, agent} -> {:ok, agent}
      {:error, _} = error -> error
    end
  end

  @doc """
  Updates the base ReAct system prompt for a running agent.

  ## Options

    * `:timeout` - Call timeout in milliseconds (default: 5000)

  """
  @spec set_system_prompt(GenServer.server(), String.t(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def set_system_prompt(agent_server, prompt, opts \\ []) when is_binary(prompt) do
    timeout = Keyword.get(opts, :timeout, 5000)

    signal =
      Jido.Signal.new!("ai.react.set_system_prompt", %{system_prompt: prompt}, source: "/jido/ai")

    case Jido.AgentServer.call(agent_server, signal, timeout) do
      {:ok, agent} -> {:ok, agent}
      {:error, _} = error -> error
    end
  end

  @doc """
  Compatibility wrapper for `Jido.AI.Reasoning.ReAct.steer/3`.
  """
  @spec steer(GenServer.server(), String.t(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def steer(agent_server, content, opts \\ []) when is_binary(content) do
    ReAct.steer(agent_server, content, Keyword.put_new(opts, :source, "/jido/ai"))
  end

  @doc """
  Compatibility wrapper for `Jido.AI.Reasoning.ReAct.inject/3`.
  """
  @spec inject(GenServer.server(), String.t(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def inject(agent_server, content, opts \\ []) when is_binary(content) do
    ReAct.inject(agent_server, content, Keyword.put_new(opts, :source, "/jido/ai"))
  end

  @doc """
  Lists all currently registered tools for an agent.

  Returns native Action modules and catalog entries, with new registrations
  prepended to the list.
  `Jido.AI.ToolAdapter.name/1` accepts either representation.

  Can be called with either an agent struct or an agent server (PID/name).

  ## Examples

      # With agent struct
      tools = Jido.AI.list_tools(agent)

      # With agent server
      {:ok, tools} = Jido.AI.list_tools(agent_pid)

  """
  @spec list_tools(Jido.Agent.t() | GenServer.server()) ::
          [ToolAdapter.tool()] | {:ok, [ToolAdapter.tool()]} | {:error, term()}
  def list_tools(%Jido.Agent{} = agent) do
    list_tools_from_agent(agent)
  end

  def list_tools(agent_server) do
    case Jido.AgentServer.state(agent_server) do
      {:ok, state} -> {:ok, list_tools(state.agent)}
      {:error, _} = error -> error
    end
  end

  @doc """
  Checks if a specific tool is registered with an agent.

  Can be called with either an agent struct or an agent server (PID/name).

  ## Examples

      # With agent struct
      true = Jido.AI.has_tool?(agent, "calculator")

      # With agent server
      {:ok, true} = Jido.AI.has_tool?(agent_pid, "calculator")

  """
  @spec has_tool?(Jido.Agent.t() | GenServer.server(), String.t()) ::
          boolean() | {:ok, boolean()} | {:error, term()}
  def has_tool?(%Jido.Agent{} = agent, tool_name) when is_binary(tool_name) do
    tools = list_tools(agent)
    Enum.any?(tools, &(ToolAdapter.name(&1) == tool_name))
  end

  def has_tool?(agent_server, tool_name) when is_binary(tool_name) do
    case list_tools(agent_server) do
      {:ok, tools} -> {:ok, Enum.any?(tools, &(ToolAdapter.name(&1) == tool_name))}
      {:error, _} = error -> error
    end
  end

  # ============================================================================
  # Pure-Function (Struct-Level) API
  #
  # These functions operate directly on a %Jido.Agent{} struct without going
  # through GenServer signals. Use these from within the agent process (e.g.,
  # in on_before_cmd / on_after_cmd hooks) where a GenServer.call to self()
  # would deadlock.
  # ============================================================================

  @doc """
  Registers a tool module directly on an agent struct.

  This is the struct-level equivalent of `register_tool/3` — safe to call from
  within the agent process or an action already executing inside the agent. It
  updates the ReAct strategy tool config without sending an `AgentServer` signal.

  ## Options

    * `:validate` - Validate native modules before registration (default: true).
      Catalog entries are always validated.
    * `:replace` - Replace a different tool with the same name (default: false).
  """
  @spec register_tool_direct(Jido.Agent.t(), ToolAdapter.tool(), keyword()) ::
          {:ok, Jido.Agent.t()} | {:error, term()}
  def register_tool_direct(%Jido.Agent{} = agent, tool, opts \\ []) do
    with :ok <- validate_registration(tool, opts),
         :ok <- validate_tool_strategy(agent, tool),
         {:ok, config} <- ToolRegistry.register_config(get_strategy_config(agent), tool, opts) do
      {:ok, put_tool_config(agent, config)}
    end
  end

  @doc """
  Unregisters a tool directly from an agent struct by tool name.

  This is the struct-level equivalent of `unregister_tool/3` — safe to call from
  within the agent process or an action already executing inside the agent.
  """
  @spec unregister_tool_direct(Jido.Agent.t(), String.t()) :: {:ok, Jido.Agent.t()}
  def unregister_tool_direct(%Jido.Agent{} = agent, tool_name) when is_binary(tool_name) do
    config = ToolRegistry.unregister_config(get_strategy_config(agent), tool_name)
    {:ok, put_tool_config(agent, config)}
  end

  @doc """
  Sets the system prompt directly on the agent's strategy config.

  This is the struct-level equivalent of `set_system_prompt/3` — safe to call
  from within the agent process (e.g., `on_before_cmd`).

  Also updates the system prompt in `:context` and `:run_context` if they
  exist, so resumed conversations pick up the new prompt.
  """
  @spec set_system_prompt_direct(Jido.Agent.t(), String.t()) :: Jido.Agent.t()
  def set_system_prompt_direct(%Jido.Agent{} = agent, prompt) when is_binary(prompt) do
    StratState.update(agent, fn strat_state ->
      config = Map.get(strat_state, :config, %{})
      updated = Map.put(config, :system_prompt, prompt)

      strat_state
      |> Map.put(:config, updated)
      |> update_context_system_prompt(:context, prompt)
      |> update_context_system_prompt(:run_context, prompt)
    end)
  end

  @doc """
  Returns the strategy config from an agent struct.

  Convenience for reading strategy config without reaching into internal state.
  """
  @spec get_strategy_config(Jido.Agent.t()) :: map()
  def get_strategy_config(%Jido.Agent{} = agent) do
    strat_state = StratState.get(agent, %{})
    Map.get(strat_state, :config, %{})
  end

  @doc """
  Returns the active context (conversation history) from the strategy state.

  Prefers `:run_context` while a request is in flight, otherwise falls back to
  materialized `:context`. Returns nil if neither exists.
  """
  @spec get_strategy_context(Jido.Agent.t()) :: map() | nil
  def get_strategy_context(%Jido.Agent{} = agent) do
    strat_state = StratState.get(agent, %{})

    case active_context_key(strat_state) do
      nil -> nil
      key -> Map.get(strat_state, key)
    end
  end

  @doc """
  Updates the active context entries (conversation messages) in the strategy state.

  If `:run_context` exists, it is treated as authoritative for the in-flight
  turn and updated in isolation. Otherwise, updates materialized `:context`.
  """
  @spec update_context_entries(Jido.Agent.t(), list()) :: Jido.Agent.t()
  def update_context_entries(%Jido.Agent{} = agent, entries) when is_list(entries) do
    StratState.update(agent, fn strat_state ->
      case active_context_key(strat_state) do
        nil -> strat_state
        ctx_key -> update_context_field(strat_state, ctx_key, :entries, entries)
      end
    end)
  end

  defp active_context_key(strat_state) when is_map(strat_state) do
    cond do
      is_map(Map.get(strat_state, :run_context)) -> :run_context
      is_map(Map.get(strat_state, :context)) -> :context
      true -> nil
    end
  end

  defp active_context_key(_), do: nil

  # Private: update system_prompt in a context struct if it exists
  defp update_context_system_prompt(strat_state, key, prompt) do
    case Map.get(strat_state, key) do
      %{system_prompt: _} = context ->
        Map.put(strat_state, key, %{context | system_prompt: prompt})

      _ ->
        strat_state
    end
  end

  # Private: update a field in a context struct if the context key exists
  defp update_context_field(strat_state, ctx_key, field, value) do
    case Map.get(strat_state, ctx_key) do
      ctx when is_map(ctx) ->
        Map.put(strat_state, ctx_key, Map.put(ctx, field, value))

      _ ->
        strat_state
    end
  end

  defp put_tool_config(agent, config), do: StratState.update(agent, &Map.put(&1, :config, config))

  # Private helpers for tool management
  defp do_register_tool(agent_server, tool, opts) do
    timeout = Keyword.get(opts, :timeout, 5000)
    payload = if is_atom(tool), do: %{tool_module: tool}, else: %{tool_entry: tool}
    payload = if Keyword.get(opts, :replace) == true, do: Map.put(payload, :replace, true), else: payload

    signal = Jido.Signal.new!("ai.react.register_tool", payload, source: "/jido/ai")

    case Jido.AgentServer.call(agent_server, signal, timeout) do
      {:ok, %Jido.Agent{} = agent} -> verify_registered_tool(agent, tool)
      {:ok, agent} -> {:ok, agent}
      {:error, _} = error -> error
    end
  end

  defp verify_registered_tool(agent, tool) do
    name = ToolAdapter.name(tool)

    case agent |> get_strategy_config() |> ToolRegistry.from_config() |> ToolRegistry.fetch(name) do
      {:ok, ^tool} -> {:ok, agent}
      {:ok, _} -> {:error, {:tool_name_collision, name}}
      :error -> {:error, :tool_not_registered}
    end
  end

  defp validate_registration(module, opts) when is_atom(module) do
    if Keyword.get(opts, :validate, true), do: validate_tool_module(module), else: :ok
  end

  defp validate_registration(tool, _opts), do: ToolAdapter.validate(tool)

  defp validate_tool_strategy(%Jido.Agent{agent_module: module}, %Entry{}) when not is_nil(module) do
    if function_exported?(module, :strategy, 0) and module.strategy() != ReAct.Strategy do
      {:error, :catalog_tools_unsupported}
    else
      :ok
    end
  end

  defp validate_tool_strategy(_agent, _tool), do: :ok

  defp validate_tool_module(module) do
    cond do
      not Code.ensure_loaded?(module) ->
        {:error, {:not_loaded, module}}

      not function_exported?(module, :name, 0) ->
        {:error, :not_a_tool}

      not function_exported?(module, :schema, 0) ->
        {:error, :not_a_tool}

      not function_exported?(module, :run, 2) ->
        {:error, :not_a_tool}

      true ->
        :ok
    end
  end

  # Private helpers for top-level LLM facades

  defp resolve_generation_model(opts, defaults) do
    opts
    |> Keyword.get(:model, defaults[:model] || :fast)
    |> resolve_model()
  end

  defp list_tools_from_agent(%Jido.Agent{} = agent) do
    state = StratState.get(agent, %{})
    config = state[:config] || %{}
    config[:tools] || []
  end

  defp normalize_context(input, system_prompt) when system_prompt in [nil, ""] do
    Context.normalize(input)
  end

  defp normalize_context(input, system_prompt) when is_binary(system_prompt) do
    Context.normalize(input, system_prompt: system_prompt)
  end

  defp build_reqllm_opts(opts, defaults) do
    req_opts =
      []
      |> put_opt(:max_tokens, Keyword.get(opts, :max_tokens, defaults[:max_tokens]))
      |> put_opt(:temperature, Keyword.get(opts, :temperature, defaults[:temperature]))
      |> put_timeout_opt(Keyword.get(opts, :timeout, defaults[:timeout]))

    passthrough_opts = Keyword.drop(opts, [:model, :system_prompt, :max_tokens, :temperature, :timeout, :opts])
    extra_opts = Keyword.get(opts, :opts, [])

    req_opts
    |> Keyword.merge(passthrough_opts)
    |> merge_extra_opts(extra_opts)
  end

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp put_timeout_opt(opts, nil), do: opts
  defp put_timeout_opt(opts, timeout), do: Keyword.put(opts, :receive_timeout, timeout)

  defp merge_extra_opts(opts, extra_opts) when is_list(extra_opts), do: Keyword.merge(opts, extra_opts)
  defp merge_extra_opts(opts, _), do: opts

  defp format_model_label(%LLMDB.Model{} = model) do
    provider = Map.get(model, :provider)
    model_id = Map.get(model, :model) || Map.get(model, :id)

    cond do
      is_atom(provider) and is_binary(model_id) -> "#{provider}:#{model_id}"
      is_binary(provider) and is_binary(model_id) -> "#{provider}:#{model_id}"
      true -> inspect(model)
    end
  end

  defp fingerprint_model_term(model) do
    case ReqLLM.model(model) do
      {:ok, %LLMDB.Model{} = normalized} ->
        normalized
        |> Map.from_struct()
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()

      _ ->
        model
    end
  end
end
