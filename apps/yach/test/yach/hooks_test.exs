defmodule Yach.HooksTest do
  use ExUnit.Case, async: true

  alias Yach.Error.Hook.Denied
  alias Yach.Error.Hook.Failed
  alias Yach.Error.Hook.Timeout
  alias Yach.Hooks

  defmodule Upcase do
    @behaviour Yach.Hook
    def call(_e, %{"arguments" => %{"text" => t}} = p, _c),
      do: {:continue, put_in(p, ["arguments", "text"], String.upcase(t))}
  end

  defmodule Bang do
    @behaviour Yach.Hook
    def call(_e, %{"arguments" => %{"text" => t}} = p, _c),
      do: {:continue, put_in(p, ["arguments", "text"], t <> "!")}
  end

  defmodule Deny do
    @behaviour Yach.Hook
    def call(_e, _p, _c), do: {:deny, "no"}
  end

  defmodule Recorder do
    @behaviour Yach.Hook
    def call(_e, _p, %{owner: owner}) do
      send(owner, :recorder_called)
      :ok
    end
  end

  defmodule Immutable do
    @behaviour Yach.Hook
    def call(_e, p, _c), do: {:continue, Map.put(p, "tool", "other")}
  end

  defmodule BadArgs do
    @behaviour Yach.Hook
    def call(_e, p, _c), do: {:continue, Map.put(p, "arguments", %{"text" => 1})}
  end

  defmodule Slow do
    @behaviour Yach.Hook
    def call(_e, _p, _c), do: Process.sleep(:infinity)
  end

  defmodule DenyMap do
    @behaviour Yach.Hook
    def call(_e, _p, _c), do: {:deny, %{"why" => 1}}
  end

  defmodule Boom do
    @behaviour Yach.Hook
    def call(_e, _p, _c), do: raise("boom")
  end

  defmodule Context do
    @behaviour Yach.Hook
    def call(_e, p, _c), do: {:continue, Map.update!(p, "context", &(&1 ++ ["EXTRA"]))}
  end

  defmodule History do
    @behaviour Yach.Hook
    def call(_e, p, _c), do: {:continue, Map.put(p, "history", [])}
  end

  @tool %Yach.Tool.Entry{
    spec: %{
      name: "echo",
      description: "d",
      parameters: %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string"}},
        "required" => ["text"]
      }
    },
    dispatch: {Kernel, :+, []}
  }

  defp local(id, module, opts \\ []) do
    %{
      plugin_id: "test",
      hook_id: id,
      event: Keyword.get(opts, :event, "before_tool_call"),
      timeout: Keyword.get(opts, :timeout, 1_000),
      node: :local,
      module: module
    }
  end

  defp snapshot(hooks, safety \\ false),
    do: %{scope_keys: ["global"], safety: safety, hooks: hooks, tools: [@tool], commands: []}

  @call %{id: "c1", name: "echo", arguments: %{"text" => "hi"}}

  test "hooks run in order and the last transforming hook is reported" do
    snapshot = snapshot([local("up", Upcase), local("bang", Bang)])
    assert Hooks.before_tool(snapshot, @call, %{}) == {:ok, %{"text" => "HI!"}, "bang"}
    assert Hooks.before_tool(snapshot([]), @call, %{}) == {:ok, %{"text" => "hi"}, nil}
  end

  test "a denial stops the chain" do
    snapshot = snapshot([local("first", Deny), local("rec", Recorder)])

    assert {:error, %Denied{hook_id: "first", reason: "no"}} =
             Hooks.before_tool(snapshot, @call, %{owner: self()})

    refute_received :recorder_called
  end

  test "immutable fields, schema violations, timeouts and crashes fail closed" do
    assert {:error, %Failed{hook_id: "imm", reason: "changed immutable field"}} =
             Hooks.before_tool(snapshot([local("imm", Immutable)]), @call, %{})

    assert {:error, %Failed{hook_id: "bad", reason: "arguments do not satisfy schema: " <> _}} =
             Hooks.before_tool(snapshot([local("bad", BadArgs)]), @call, %{})

    assert {:error, %Timeout{hook_id: "slow", timeout: 50}} =
             Hooks.before_tool(snapshot([local("slow", Slow, timeout: 50)]), @call, %{})

    assert {:error, %Failed{hook_id: "boom"}} =
             Hooks.before_tool(snapshot([local("boom", Boom)]), @call, %{})

    assert {:error, %Failed{hook_id: "deny_map", reason: "bad return" <> _}} =
             Hooks.before_tool(snapshot([local("deny_map", DenyMap)]), @call, %{})

    assert {:error, %Yach.Error.Tool.UnknownTool{name: "nope"}} =
             Hooks.before_tool(snapshot([]), %{@call | name: "nope"}, %{})
  end

  test "model hooks may append context but not rewrite history" do
    payload = %{
      "system_prompt" => "base",
      "context" => [],
      "history" => [%{"role" => "user"}],
      "model" => "m",
      "tools" => []
    }

    ctx = local("ctx", Context, event: "before_model_request")
    hist = local("hist", History, event: "before_model_request")

    assert Hooks.before_model(snapshot([ctx]), payload, %{}) ==
             {:ok, %{system_prompt: "base", context: ["EXTRA"]}}

    assert {:error, %Failed{hook_id: "hist"}} = Hooks.before_model(snapshot([hist]), payload, %{})

    assert Hooks.before_model(snapshot([local("tool_only", Deny)]), payload, %{}) ==
             {:ok, %{system_prompt: "base", context: []}}
  end

  test "budget sums the chain and safety adds its own timeout" do
    assert Hooks.budget(
             snapshot([local("a", Upcase, timeout: 10), local("b", Bang, timeout: 20)]),
             "before_tool_call"
           ) == 30

    assert Hooks.budget(snapshot([local("a", Upcase, timeout: 10)], true), "before_tool_call") ==
             120_010

    assert Hooks.budget(snapshot([local("a", Upcase, timeout: 10)], true), "before_model_request") ==
             0
  end
end
