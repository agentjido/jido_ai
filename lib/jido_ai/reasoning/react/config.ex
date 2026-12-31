defmodule Jido.AI.Reasoning.ReAct.Config do
  @moduledoc """
  Canonical configuration for the Task-based ReAct runtime.
  """

  alias Jido.AI.Output
  alias Jido.AI.Reasoning.ReAct.RequestTransformer
  alias Jido.AI.{ToolInvocation, ToolRegistry}
  require Logger

  @default_model :fast
  @default_max_iterations 10
  @default_max_tokens 4_096
  @tool_attempt_grace_ms 50
  @legacy_insecure_token_secret "jido_ai_react_default_secret_change_me"
  @ephemeral_secret_key {:jido_ai, __MODULE__, :ephemeral_token_secret}
  @ephemeral_secret_warned_key {:jido_ai, __MODULE__, :ephemeral_token_secret_warned}
  @reqllm_generation_opt_keys_by_string ReqLLM.Provider.Options.all_generation_keys()
                                        |> Enum.map(&{Atom.to_string(&1), &1})
                                        |> Map.new()

  @llm_schema Zoi.object(%{
                max_tokens: Zoi.integer() |> Zoi.default(@default_max_tokens),
                temperature: Zoi.number() |> Zoi.default(0.2),
                timeout_ms: Zoi.integer() |> Zoi.nullish(),
                tool_choice: Zoi.any() |> Zoi.default(:auto),
                req_http_options: Zoi.list(Zoi.any()) |> Zoi.default([]),
                llm_opts: Zoi.any() |> Zoi.default([])
              })

  @tool_exec_schema Zoi.object(%{
                      timeout_ms: Zoi.integer() |> Zoi.default(15_000),
                      catalog_tool_timeout_cap_ms: Zoi.integer() |> Zoi.min(1) |> Zoi.nullish(),
                      max_retries: Zoi.integer() |> Zoi.default(1),
                      retry_backoff_ms: Zoi.integer() |> Zoi.default(200),
                      concurrency: Zoi.integer() |> Zoi.default(4)
                    })

  @observability_schema Zoi.object(%{
                          emit_signals?: Zoi.boolean() |> Zoi.default(true),
                          emit_telemetry?: Zoi.boolean() |> Zoi.default(true),
                          redact_tool_args?: Zoi.boolean() |> Zoi.default(true)
                        })

  @trace_schema Zoi.object(%{
                  capture_deltas?: Zoi.boolean() |> Zoi.default(true),
                  capture_thinking?: Zoi.boolean() |> Zoi.default(true),
                  capture_messages?: Zoi.boolean() |> Zoi.default(true)
                })

  @token_schema Zoi.object(%{
                  secret: Zoi.string(),
                  ttl_ms: Zoi.integer() |> Zoi.nullish(),
                  compress?: Zoi.boolean() |> Zoi.default(false)
                })

  @schema Zoi.struct(
            __MODULE__,
            %{
              version: Zoi.integer() |> Zoi.default(1),
              model: Zoi.any(description: "Resolved ReqLLM model input"),
              system_prompt: Zoi.string() |> Zoi.nullish(),
              tools: Zoi.map() |> Zoi.default(%{}),
              restrict_tools?: Zoi.boolean() |> Zoi.default(false),
              request_transformer: Zoi.atom() |> Zoi.nullish(),
              pending_input_server: Zoi.any() |> Zoi.nullish(),
              max_iterations: Zoi.integer() |> Zoi.default(@default_max_iterations),
              streaming: Zoi.boolean() |> Zoi.default(true),
              stream_timeout_ms: Zoi.integer() |> Zoi.default(0),
              tool_heartbeat_ms: Zoi.integer() |> Zoi.default(0),
              effect_policy: Zoi.any() |> Zoi.default(%{}),
              output: Zoi.any() |> Zoi.nullish(),
              llm: @llm_schema,
              tool_exec: @tool_exec_schema,
              observability: @observability_schema,
              trace: @trace_schema,
              token: @token_schema
            },
            coerce: true
          )

  @type t :: unquote(Zoi.type_spec(@schema))

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @doc false
  def schema, do: @schema

  @doc """
  Build a runtime config from options.
  """
  @spec new(map() | keyword()) :: t()
  def new(opts \\ %{}) do
    opts_map = normalize_opts(opts)
    resolved_model = opts_map |> get_opt(:model, @default_model) |> Jido.AI.resolve_model()
    provider_opt_keys_by_string = provider_opt_keys_by_string(resolved_model)

    tools =
      case ToolRegistry.new(get_opt(opts_map, :tools, %{})) do
        {:ok, registry} -> registry
        {:error, reason} -> raise ArgumentError, "invalid ReAct tool registry: #{inspect(reason)}"
      end

    output =
      opts_map
      |> get_opt(:output, nil)
      |> Output.new!()

    llm_timeout = get_opt(opts_map, :llm_timeout_ms, get_opt(opts_map, :timeout_ms, nil))

    llm = %{
      max_tokens: normalize_pos_integer(get_opt(opts_map, :max_tokens, @default_max_tokens), @default_max_tokens),
      temperature: normalize_float(get_opt(opts_map, :temperature, 0.2), 0.2),
      timeout_ms: normalize_optional_pos_integer(llm_timeout),
      tool_choice: get_opt(opts_map, :tool_choice, :auto),
      req_http_options: normalize_req_http_options(get_opt(opts_map, :req_http_options, [])),
      llm_opts: normalize_llm_opts(get_opt(opts_map, :llm_opts, []), provider_opt_keys_by_string)
    }

    tool_exec = %{
      timeout_ms: normalize_pos_integer(get_opt(opts_map, :tool_timeout_ms, 15_000), 15_000),
      catalog_tool_timeout_cap_ms:
        opts_map |> get_opt(:catalog_tool_timeout_cap_ms, nil) |> ToolInvocation.catalog_timeout_cap!(),
      max_retries: normalize_non_neg_integer(get_opt(opts_map, :tool_max_retries, 1), 1),
      retry_backoff_ms: normalize_non_neg_integer(get_opt(opts_map, :tool_retry_backoff_ms, 200), 200),
      concurrency: normalize_pos_integer(get_opt(opts_map, :tool_concurrency, 4), 4)
    }

    observability = %{
      emit_signals?: normalize_boolean(get_opt(opts_map, :emit_signals?, true), true),
      emit_telemetry?: normalize_boolean(get_opt(opts_map, :emit_telemetry?, true), true),
      redact_tool_args?: normalize_boolean(get_opt(opts_map, :redact_tool_args?, true), true)
    }

    trace = %{
      capture_deltas?: normalize_boolean(get_opt(opts_map, :capture_deltas?, true), true),
      capture_thinking?: normalize_boolean(get_opt(opts_map, :capture_thinking?, true), true),
      capture_messages?: normalize_boolean(get_opt(opts_map, :capture_messages?, true), true)
    }

    token_secret =
      opts_map
      |> get_opt(:token_secret, Application.get_env(:jido_ai, :react_token_secret))
      |> normalize_token_secret()

    token = %{
      secret: token_secret,
      ttl_ms: normalize_optional_pos_integer(get_opt(opts_map, :token_ttl_ms, nil)),
      compress?: normalize_boolean(get_opt(opts_map, :token_compress?, false), false)
    }

    attrs = %{
      version: 1,
      model: resolved_model,
      system_prompt: normalize_optional_binary(get_opt(opts_map, :system_prompt, nil)),
      tools: tools,
      restrict_tools?: get_opt(opts_map, :restrict_tools?, false),
      request_transformer: normalize_request_transformer(get_opt(opts_map, :request_transformer, nil)),
      pending_input_server: get_opt(opts_map, :pending_input_server, nil),
      max_iterations:
        normalize_pos_integer(get_opt(opts_map, :max_iterations, @default_max_iterations), @default_max_iterations),
      streaming: normalize_boolean(get_opt(opts_map, :streaming, true), true),
      stream_timeout_ms: normalize_non_neg_integer(resolve_stream_timeout_ms(opts_map), 0),
      tool_heartbeat_ms: normalize_non_neg_integer(get_opt(opts_map, :tool_heartbeat_ms, 0), 0),
      effect_policy: get_opt(opts_map, :effect_policy, %{}),
      output: output,
      llm: llm,
      tool_exec: tool_exec,
      observability: observability,
      trace: trace,
      token: token
    }

    case Zoi.parse(@schema, attrs) do
      {:ok, config} -> validate_tool_timers!(config)
      {:error, errors} -> raise ArgumentError, "invalid ReAct config: #{inspect(errors)}"
    end
  end

  @doc """
  Returns a stable config fingerprint used by checkpoint tokens.
  """
  @spec fingerprint(t()) :: String.t()
  def fingerprint(%__MODULE__{} = config) do
    tool_names = config.tools |> Map.keys() |> Enum.sort()

    parts = [
      "v#{config.version}",
      Jido.AI.model_fingerprint_segment(config.model),
      config.system_prompt || "",
      Integer.to_string(config.max_iterations),
      to_string(config.streaming),
      Integer.to_string(config.tool_exec.timeout_ms),
      Integer.to_string(config.tool_exec.max_retries),
      Integer.to_string(config.tool_exec.retry_backoff_ms),
      Integer.to_string(config.tool_exec.concurrency),
      Enum.join(tool_names, ","),
      RequestTransformer.fingerprint(config.request_transformer),
      Output.fingerprint(config.output)
    ]

    parts =
      if ToolRegistry.catalog_tools?(config.tools),
        do:
          parts ++ [ToolRegistry.fingerprint(config.tools), to_string(config.tool_exec[:catalog_tool_timeout_cap_ms])],
        else: parts

    parts = if config.restrict_tools?, do: parts ++ ["restricted"], else: parts

    :crypto.hash(:sha256, Enum.join(parts, "|"))
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Convert runtime tools to ReqLLM tool definitions.
  """
  @spec reqllm_tools(t()) :: [ReqLLM.Tool.t()]
  def reqllm_tools(%__MODULE__{tools: tools}), do: ToolRegistry.definitions(tools)

  @doc """
  Returns the effective runtime event-stream idle timeout.

  When `stream_timeout_ms` is 0 (default), auto-derives from
  the native tool timeout plus 60 seconds. With catalog tools, the
  calculation also accounts for the longest tool budget including retries.

  Expiry emits `:request_failed` with `error: :stream_timeout` and closes
  the active runtime. This timeout is separate from ReqLLM's HTTP
  `receive_timeout` and a caller's `stream_event_timeout_ms`.
  """
  @spec stream_timeout(t()) :: pos_integer()
  def stream_timeout(%__MODULE__{} = config) do
    ms = if config.stream_timeout_ms == 0, do: automatic_stream_timeout(config), else: config.stream_timeout_ms
    ToolInvocation.validate_timer!(ms, :stream_timeout_ms)
  end

  defp automatic_stream_timeout(%__MODULE__{tools: tools, tool_exec: tool_exec}) do
    default = tool_exec.timeout_ms

    budget =
      if ToolRegistry.catalog_tools?(tools) do
        Enum.reduce(tools, default, fn {_name, tool}, longest ->
          max(longest, tool_budget_ms(tool_policy(tool, tool_exec)))
        end)
      else
        default
      end

    max(default, budget) + 60_000
  end

  @doc false
  def tool_policy(tool, tool_exec) do
    ToolInvocation.policy(tool,
      default_timeout_ms: tool_exec.timeout_ms,
      catalog_tool_timeout_cap_ms: tool_exec[:catalog_tool_timeout_cap_ms],
      max_retries: tool_exec.max_retries,
      retry_backoff_ms: tool_exec.retry_backoff_ms
    )
  end

  @doc false
  def tool_budget_ms(policy) do
    budget =
      (policy.timeout_ms + @tool_attempt_grace_ms) * (policy.max_retries + 1) +
        policy.retry_backoff_ms * policy.max_retries

    ToolInvocation.validate_timer!(budget, :tool_task_budget_ms)
  end

  defp validate_tool_timers!(config) do
    Enum.each(config.tools, fn {_name, tool} ->
      policy = tool_policy(tool, config.tool_exec)
      ToolInvocation.validate_timer!(policy.timeout_ms, :tool_timeout_ms)

      if policy.max_retries > 0, do: ToolInvocation.validate_timer!(policy.retry_backoff_ms, :tool_retry_backoff_ms)

      tool_budget_ms(policy)
    end)

    stream_timeout(config)
    tool_heartbeat_ms(config)
    config
  end

  @doc """
  Returns the tool-execution heartbeat interval in milliseconds.

  When `> 0`, the ReAct runner emits a `:keepalive` event every interval while
  tools are executing, so a consumer that sets a short
  `stream_event_timeout_ms` on `Jido.AI.Request.Stream.events/2` does not time
  out during a long-running tool call. `0` (default) disables heartbeats.
  """
  @spec tool_heartbeat_ms(t()) :: non_neg_integer()
  def tool_heartbeat_ms(%__MODULE__{tool_heartbeat_ms: ms}) when is_integer(ms) and ms >= 0,
    do: ToolInvocation.validate_timer!(ms, :tool_heartbeat_ms)

  def tool_heartbeat_ms(%__MODULE__{}), do: 0

  @doc """
  Convert config to generation options for `ReqLLM.Generation.stream_text/3`
  and `ReqLLM.Generation.generate_text/3`.
  """
  @spec llm_opts(t()) :: keyword()
  def llm_opts(%__MODULE__{} = config) do
    opts = [
      max_tokens: config.llm.max_tokens,
      temperature: config.llm.temperature,
      tool_choice: config.llm.tool_choice,
      tools: reqllm_tools(config)
    ]

    opts = maybe_merge_llm_opts(opts, config.llm.llm_opts)
    opts = maybe_put_req_http_options(opts, config.llm.req_http_options)

    if is_integer(config.llm.timeout_ms) do
      Keyword.put(opts, :receive_timeout, config.llm.timeout_ms)
    else
      opts
    end
  end

  @doc """
  Merge request-scoped LLM option overrides into an existing normalized option list.

  The 3-arg form validates `provider_options` overrides against the compile-time
  `config.model`'s schema. The 4-arg form takes an explicit `model_override` so
  per-turn provider swaps (via a `request_transformer` returning `:model`) can
  validate against the *runtime* provider's schema instead.
  """
  @spec merge_llm_opts(t(), keyword(), keyword() | map() | nil) :: keyword()
  def merge_llm_opts(%__MODULE__{} = config, base_opts, overrides) when is_list(base_opts),
    do: merge_llm_opts(config, base_opts, overrides, nil)

  @spec merge_llm_opts(t(), keyword(), keyword() | map() | nil, term() | nil) :: keyword()
  def merge_llm_opts(%__MODULE__{} = _config, base_opts, nil, _model) when is_list(base_opts), do: base_opts

  def merge_llm_opts(%__MODULE__{} = config, base_opts, overrides, model_override) when is_list(base_opts) do
    model = model_override || config.model
    provider_opt_keys_by_string = provider_opt_keys_by_string(model)
    normalized_overrides = normalize_llm_opts(overrides, provider_opt_keys_by_string)
    maybe_merge_llm_opts(base_opts, normalized_overrides)
  end

  defp normalize_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_opts(opts) when is_map(opts), do: opts
  defp normalize_opts(_), do: %{}

  defp get_opt(map, key, default) when is_map(map) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp resolve_stream_timeout_ms(opts_map) when is_map(opts_map) do
    get_opt(opts_map, :stream_timeout_ms, get_opt(opts_map, :stream_receive_timeout_ms, 0))
  end

  defp normalize_boolean(value, _default) when is_boolean(value), do: value
  defp normalize_boolean(_value, default), do: default

  defp normalize_pos_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp normalize_pos_integer(_value, default), do: default

  defp normalize_non_neg_integer(value, _default) when is_integer(value) and value >= 0, do: value
  defp normalize_non_neg_integer(_value, default), do: default

  defp normalize_optional_pos_integer(value) when is_integer(value) and value > 0, do: value
  defp normalize_optional_pos_integer(_), do: nil

  defp normalize_float(value, _default) when is_float(value), do: value
  defp normalize_float(value, _default) when is_integer(value), do: value / 1.0
  defp normalize_float(_value, default), do: default

  defp normalize_token_secret(secret) when is_binary(secret) and secret != "" do
    if secret == @legacy_insecure_token_secret do
      raise ArgumentError,
            "insecure ReAct token secret rejected; configure :jido_ai, :react_token_secret or pass :token_secret explicitly"
    else
      secret
    end
  end

  defp normalize_token_secret(_), do: ephemeral_token_secret()

  defp ephemeral_token_secret do
    case :persistent_term.get(@ephemeral_secret_key, nil) do
      secret when is_binary(secret) and secret != "" ->
        secret

      _ ->
        secret = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        :persistent_term.put(@ephemeral_secret_key, secret)
        maybe_warn_ephemeral_secret()
        secret
    end
  end

  defp maybe_warn_ephemeral_secret do
    unless :persistent_term.get(@ephemeral_secret_warned_key, false) do
      :persistent_term.put(@ephemeral_secret_warned_key, true)

      Logger.warning(
        "Jido.AI.Reasoning.ReAct using ephemeral token secret (no configured :react_token_secret); checkpoint tokens expire on VM restart"
      )
    end
  end

  defp normalize_optional_binary(value) when is_binary(value) and value != "", do: value
  defp normalize_optional_binary(_), do: nil

  defp normalize_request_transformer(request_transformer) do
    case RequestTransformer.validate(request_transformer) do
      {:ok, module} ->
        module

      {:error, {:request_transformer_not_loaded, module}} ->
        raise ArgumentError, "invalid ReAct request_transformer: module #{inspect(module)} is not loaded"

      {:error, {:request_transformer_missing_callback, module}} ->
        raise ArgumentError,
              "invalid ReAct request_transformer #{inspect(module)}: expected transform_request/4 callback"

      {:error, :invalid_request_transformer} ->
        raise ArgumentError, "invalid ReAct request_transformer: expected a module implementing transform_request/4"
    end
  end

  defp normalize_req_http_options(value) when is_list(value), do: value
  defp normalize_req_http_options(_), do: []

  defp normalize_llm_opts(value, provider_opt_keys_by_string) when is_list(value) do
    normalize_llm_opt_pairs(value, provider_opt_keys_by_string)
  end

  defp normalize_llm_opts(value, provider_opt_keys_by_string) when is_map(value) do
    value
    |> Enum.map(fn {key, entry_value} ->
      normalized_key = normalize_llm_opt_key(key)
      normalized_value = normalize_llm_opt_value(normalized_key, entry_value, provider_opt_keys_by_string)
      {normalized_key, normalized_value}
    end)
    |> normalize_llm_opt_pairs(provider_opt_keys_by_string)
  end

  defp normalize_llm_opts(_value, _provider_opt_keys_by_string), do: []

  defp normalize_llm_opt_pairs(pairs, provider_opt_keys_by_string) when is_list(pairs) do
    pairs
    |> Enum.reduce([], fn
      {key, entry_value}, acc when is_atom(key) and not is_nil(key) ->
        normalized_value = normalize_llm_opt_value(key, entry_value, provider_opt_keys_by_string)
        [{key, normalized_value} | acc]

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp normalize_llm_opt_key(key) when is_atom(key), do: key

  defp normalize_llm_opt_key(key) when is_binary(key) do
    Map.get(@reqllm_generation_opt_keys_by_string, key) || maybe_to_existing_atom(key)
  end

  defp normalize_llm_opt_key(_), do: nil

  defp normalize_llm_opt_value(:provider_options, value, provider_opt_keys_by_string) do
    normalize_provider_options(value, provider_opt_keys_by_string)
  end

  defp normalize_llm_opt_value(_key, value, _provider_opt_keys_by_string), do: value

  defp normalize_provider_options(value, provider_opt_keys_by_string) when is_list(value) do
    normalize_provider_option_pairs(value, provider_opt_keys_by_string)
  end

  defp normalize_provider_options(value, provider_opt_keys_by_string) when is_map(value) do
    value
    |> Enum.map(fn {key, entry_value} ->
      {normalize_provider_opt_key(key, provider_opt_keys_by_string), entry_value}
    end)
    |> normalize_provider_option_pairs(provider_opt_keys_by_string)
  end

  defp normalize_provider_options(value, _provider_opt_keys_by_string), do: value

  defp normalize_provider_option_pairs(pairs, _provider_opt_keys_by_string) do
    pairs
    |> Enum.reduce([], fn
      {key, value}, acc when is_atom(key) and not is_nil(key) ->
        [{key, value} | acc]

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp normalize_provider_opt_key(key, _provider_opt_keys_by_string) when is_atom(key), do: key

  defp normalize_provider_opt_key(key, provider_opt_keys_by_string) when is_binary(key) do
    Map.get(provider_opt_keys_by_string, key) || maybe_to_existing_atom(key)
  end

  defp normalize_provider_opt_key(_key, _provider_opt_keys_by_string), do: nil

  defp maybe_to_existing_atom(key) when is_binary(key) do
    try do
      String.to_existing_atom(key)
    rescue
      ArgumentError -> nil
    end
  end

  defp provider_opt_keys_by_string(model_spec), do: Jido.AI.provider_opt_keys(model_spec)

  defp maybe_merge_llm_opts(opts, llm_opts) when is_list(llm_opts) do
    if llm_opts == [] do
      opts
    else
      Keyword.merge(opts, llm_opts)
    end
  end

  defp maybe_merge_llm_opts(opts, _), do: opts

  defp maybe_put_req_http_options(opts, req_http_options) when is_list(req_http_options) do
    if req_http_options == [] do
      opts
    else
      Keyword.put(opts, :req_http_options, req_http_options)
    end
  end
end
