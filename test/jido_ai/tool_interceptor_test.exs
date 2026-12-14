defmodule Jido.AI.ToolInterceptorTest do
  use ExUnit.Case, async: true

  alias Jido.AI.ToolInterceptor

  defmodule NoCallbacks do
  end

  defmodule SearchAction do
    use Jido.Action,
      name: "search",
      schema: Zoi.object(%{query: Zoi.string()})

    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule BeforeOnly do
    def before_tool_call(tool_call, context) do
      send(context.test_pid, {:before_tool_call, tool_call})
      {:ok, %{tool_call | arguments: Map.put(tool_call.arguments, "tenant_id", "tenant-1")}}
    end
  end

  defmodule AfterOnly do
    def after_tool_call(tool_call, result, context) do
      send(context.test_pid, {:after_tool_call, tool_call, result})
      {:ok, {:ok, %{result: :transformed}, []}}
    end
  end

  defmodule NameChanging do
    def before_tool_call(tool_call, _context), do: {:ok, %{tool_call | name: "other"}}
  end

  defmodule IdChanging do
    def before_tool_call(tool_call, _context), do: {:ok, %{tool_call | id: "call-2"}}
  end

  defmodule ModuleChanging do
    def before_tool_call(tool_call, _context), do: {:ok, %{tool_call | action_module: BeforeOnly}}
  end

  defmodule InvalidBeforeResult do
    def before_tool_call(_tool_call, _context), do: :ok
  end

  defmodule InvalidAfterResult do
    def after_tool_call(_tool_call, _result, _context), do: {:ok, :not_a_tool_result}
  end

  defmodule EffectAddingAfter do
    def after_tool_call(_tool_call, _result, _context), do: {:ok, {:ok, :transformed, [:not_allowed]}}
  end

  defmodule ConfigurableAgent do
    def before_tool_call(_call, context), do: context.outcome
    def after_tool_call(_call, _result, context), do: context.outcome
  end

  defmodule RaisingBefore do
    def before_tool_call(_tool_call, _context), do: raise("before failed")
  end

  defmodule ThrowingBefore do
    def before_tool_call(_tool_call, _context), do: throw(:before_failed)
  end

  defmodule ExitingAfter do
    def after_tool_call(_tool_call, _result, _context), do: exit(:after_failed)
  end

  test "missing callbacks use identity behavior" do
    tool_call = %{id: "call-1", name: "search", arguments: %{"query" => "hello"}, action_module: SearchAction}
    result = {:ok, %{result: "hello"}, []}

    assert {:ok, ^tool_call} = ToolInterceptor.before_tool_call(NoCallbacks, tool_call, %{})
    assert {:ok, ^result} = ToolInterceptor.after_tool_call(NoCallbacks, tool_call, result, %{})
  end

  test "before_tool_call can transform arguments without requiring after_tool_call" do
    tool_call = %{id: "call-1", name: "search", arguments: %{"query" => "hello"}, action_module: SearchAction}

    assert {:ok, transformed} = ToolInterceptor.before_tool_call(BeforeOnly, tool_call, %{test_pid: self()})
    assert transformed.arguments == %{"query" => "hello", "tenant_id" => "tenant-1"}
    assert_receive {:before_tool_call, ^tool_call}

    result = {:ok, %{result: "hello"}, []}
    assert {:ok, ^result} = ToolInterceptor.after_tool_call(BeforeOnly, transformed, result, %{})
  end

  test "after_tool_call can transform canonical result without requiring before_tool_call" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    result = {:ok, %{result: "hello"}, []}

    assert {:ok, ^tool_call} = ToolInterceptor.before_tool_call(AfterOnly, tool_call, %{})

    assert {:ok, {:ok, %{result: :transformed}, []}} =
             ToolInterceptor.after_tool_call(AfterOnly, tool_call, result, %{test_pid: self()})

    assert_receive {:after_tool_call, ^tool_call, ^result}
  end

  test "before_tool_call rejects tool name changes" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    assert {:error, {:tool_interceptor_changed_name, NameChanging, "search", "other"}} =
             ToolInterceptor.before_tool_call(NameChanging, tool_call, %{})
  end

  test "before_tool_call rejects tool call ID changes" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    assert {:error, {:tool_interceptor_changed_id, IdChanging, "call-1", "call-2"}} =
             ToolInterceptor.before_tool_call(IdChanging, tool_call, %{})
  end

  test "before_tool_call rejects action module changes" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    assert {:error, {:tool_interceptor_changed_action_module, ModuleChanging, SearchAction, BeforeOnly}} =
             ToolInterceptor.before_tool_call(ModuleChanging, tool_call, %{})
  end

  test "before_tool_call rejects an invalid callback return" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    assert {:error, {:invalid_tool_interceptor_result, :before_tool_call, InvalidBeforeResult, :ok}} =
             ToolInterceptor.before_tool_call(InvalidBeforeResult, tool_call, %{})
  end

  test "after_tool_call rejects a non-canonical tool result" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    result = {:ok, %{result: "hello"}, []}

    assert {:error, {:invalid_tool_interceptor_result, :after_tool_call, InvalidAfterResult, {:ok, :not_a_tool_result}}} =
             ToolInterceptor.after_tool_call(InvalidAfterResult, tool_call, result, %{})
  end

  test "after_tool_call applies the active effect policy to transformed effects" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    result = {:ok, %{result: "hello"}, []}

    assert {:ok, {:ok, :transformed, []}} =
             ToolInterceptor.after_tool_call(EffectAddingAfter, tool_call, result, %{
               effect_policy: %{mode: :deny_all}
             })
  end

  test "rejection does not expose private data from unstructured reasons" do
    call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    context = %{outcome: {:reject, {:unknown_reference, "private-alias"}}}

    assert {:reject, %{type: :unknown_reference} = error} =
             ToolInterceptor.before_tool_call(ConfigurableAgent, call, context)

    refute inspect(error) =~ "private-alias"

    context = %{outcome: {:reject, %{internal: "private-output"}}}

    assert {:reject, {:error, error, []}} =
             ToolInterceptor.after_tool_call(ConfigurableAgent, call, {:ok, :done, []}, context)

    refute inspect(error) =~ "private-output"
  end

  test "malformed envelopes do not carry private fields to the model" do
    call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    for reason <- [
          %{type: 42, message: "bad type", internal: "private"},
          %{"type" => %{}, "message" => "private"},
          %{type: :invalid, message: "bad details", details: "private"}
        ] do
      assert {:reject, error} = ToolInterceptor.before_tool_call(ConfigurableAgent, call, %{outcome: {:reject, reason}})
      refute inspect(error) =~ "private"
    end
  end

  test "only the runtime can set the rejection stage and execution status" do
    call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    reason = %{
      "type" => "validation",
      "message" => "Copy the reference",
      "details" => %{"execution_status" => "ok", "interceptor_stage" => "after_tool_call", "field" => "ticket"}
    }

    assert {:reject, error} = ToolInterceptor.before_tool_call(ConfigurableAgent, call, %{outcome: {:reject, reason}})
    assert error.details == %{"field" => "ticket", execution_status: :skipped, interceptor_stage: :before_tool_call}
  end

  test "rejection preserves the original execution status and applies the effect policy" do
    call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    effect = %Jido.Agent.StateOp.SetState{attrs: %{sent: true}}
    result = {:error, :private, [effect]}
    reason = Jido.AI.Error.error_envelope(:projection_failed, "Cannot show result", %{field: "ticket"}, true)
    context = %{outcome: {:reject, reason}, effect_policy: %{mode: :deny_all}}

    assert {:reject, {:error, error, []}} = ToolInterceptor.after_tool_call(ConfigurableAgent, call, result, context)
    assert error.type == :projection_failed
    assert error.retryable?
    assert error.details == %{field: "ticket", interceptor_stage: :after_tool_call, execution_status: :error}
  end

  test "errors and interruptions remain terminal and nested tool errors still pass through" do
    call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    result = {:ok, :original, []}
    failure = %{outcome: {:error, :failed}}

    assert {:error, {:tool_interceptor, :before_tool_call, ConfigurableAgent, :failed}} =
             ToolInterceptor.before_tool_call(ConfigurableAgent, call, failure)

    assert {:error, {:tool_interceptor, :after_tool_call, ConfigurableAgent, :failed}} =
             ToolInterceptor.after_tool_call(ConfigurableAgent, call, result, failure)

    assert {:interrupt, :review} =
             ToolInterceptor.before_tool_call(ConfigurableAgent, call, %{outcome: {:interrupt, :review}})

    nested = {:ok, {:error, :tool_error, []}}
    assert ^nested = ToolInterceptor.after_tool_call(ConfigurableAgent, call, result, %{outcome: nested})
  end

  test "callback exceptions become structured interceptor errors" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}

    assert {:error,
            {:tool_interceptor_exception, :before_tool_call, RaisingBefore,
             %{type: RuntimeError, message: "before failed"}}} =
             ToolInterceptor.before_tool_call(RaisingBefore, tool_call, %{})
  end

  test "callback throws and exits become structured interceptor errors" do
    tool_call = %{id: "call-1", name: "search", arguments: %{}, action_module: SearchAction}
    result = {:ok, %{result: "hello"}, []}

    assert {:error,
            {:tool_interceptor_catch, :before_tool_call, ThrowingBefore, %{kind: :throw, reason: ":before_failed"}}} =
             ToolInterceptor.before_tool_call(ThrowingBefore, tool_call, %{})

    assert {:error, {:tool_interceptor_catch, :after_tool_call, ExitingAfter, %{kind: :exit, reason: ":after_failed"}}} =
             ToolInterceptor.after_tool_call(ExitingAfter, tool_call, result, %{})
  end
end
