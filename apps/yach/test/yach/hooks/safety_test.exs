defmodule Yach.Hooks.SafetyTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.Hooks.Safety

  defmodule StubServer do
    @moduledoc "Answers confirm calls with a fixed decision and reports the prompt."
    use GenServer

    def start_link({owner, reply}), do: GenServer.start_link(__MODULE__, {owner, reply})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:ui, :confirm, _source, prompt, _timeout}, _from, {owner, reply} = state) do
      send(owner, {:confirm, prompt})
      {:reply, reply, state}
    end
  end

  setup %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, "inside"))
    outside = Path.join(Path.dirname(cwd), "outside_#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    %{cwd: cwd, outside: outside}
  end

  defp context(cwd, reply) do
    {:ok, server} = StubServer.start_link({self(), reply})
    %{cwd: cwd, server: server, session_id: "s"}
  end

  defp payload(tool, arguments), do: %{"tool" => tool, "call_id" => "c", "arguments" => arguments}

  test "every bash call is confirmed", %{cwd: cwd} do
    assert Safety.call(
             "before_tool_call",
             payload("bash", %{"command" => "ls"}),
             context(cwd, {:ok, true})
           ) == :ok

    assert_received {:confirm, "Run command?\nls"}

    assert Safety.call(
             "before_tool_call",
             payload("bash", %{"command" => "rm -rf"}),
             context(cwd, {:ok, false})
           ) ==
             {:deny, "user declined"}

    assert Safety.call(
             "before_tool_call",
             payload("bash", %{"command" => "ls"}),
             context(cwd, {:error, :no_client})
           ) ==
             {:error, :no_client}
  end

  test "a malformed bash call is still confirmed", %{cwd: cwd} do
    assert Safety.call(
             "before_tool_call",
             payload("bash", %{"command" => ["rm"]}),
             context(cwd, {:ok, false})
           ) ==
             {:deny, "user declined"}

    assert_received {:confirm, "Run command?\n" <> _}
  end

  test "writes inside the project pass without a prompt", %{cwd: cwd} do
    assert Safety.call(
             "before_tool_call",
             payload("write", %{"path" => "inside/a.txt"}),
             context(cwd, {:ok, false})
           ) == :ok

    assert Safety.call(
             "before_tool_call",
             payload("edit", %{"path" => "new/dir/b.txt"}),
             context(cwd, {:ok, false})
           ) == :ok

    refute_received {:confirm, _}
  end

  test "writes through a symlink that escapes the project are confirmed with the real target",
       %{cwd: cwd, outside: outside} do
    File.ln_s!(outside, Path.join(cwd, "link"))
    ctx = context(cwd, {:ok, true})

    assert Safety.call("before_tool_call", payload("write", %{"path" => "link/x.txt"}), ctx) ==
             :ok

    assert_received {:confirm, "Write outside project?\n" <> target}
    assert target == Path.join(outside, "x.txt")
  end

  test "an unresolvable path is denied, other tools and events pass", %{cwd: cwd} do
    File.ln_s!("b", Path.join(cwd, "a"))
    File.ln_s!("a", Path.join(cwd, "b"))

    assert {:deny, "cannot resolve path: :loop"} =
             Safety.call(
               "before_tool_call",
               payload("write", %{"path" => "a/x"}),
               context(cwd, {:ok, true})
             )

    assert Safety.call(
             "before_tool_call",
             payload("read", %{"path" => "/etc/passwd"}),
             context(cwd, {:ok, false})
           ) == :ok

    assert Safety.call("before_model_request", %{}, context(cwd, {:ok, false})) == :ok
    refute_received {:confirm, _}
  end

  describe "MCP tools" do
    test "a tool the policy flags is confirmed with its name and JSON arguments", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn ^cwd, "fake__destroy" -> :confirm end)
      call = payload("fake__destroy", %{"id" => 1})

      assert Safety.call("before_tool_call", call, context(cwd, {:ok, true})) == :ok
      assert_received {:confirm, ~s|Run MCP tool?\nfake__destroy\n{"id":1}|}

      assert {:deny, _} = Safety.call("before_tool_call", call, context(cwd, {:ok, false}))
    end

    test "a tool the policy passes runs without a prompt", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn _cwd, _name -> :pass end)

      assert Safety.call(
               "before_tool_call",
               payload("fake__echo", %{}),
               context(cwd, {:ok, false})
             ) ==
               :ok

      refute_received {:confirm, _}
    end

    test "non-MCP tools keep their own rules", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn _cwd, _name -> :not_mcp end)

      assert Safety.call(
               "before_tool_call",
               payload("bash", %{"command" => "ls"}),
               context(cwd, {:ok, true})
             ) ==
               :ok

      assert_received {:confirm, "Run command?\nls"}

      assert Safety.call(
               "before_tool_call",
               payload("read", %{"path" => "x"}),
               context(cwd, {:ok, false})
             ) ==
               :ok
    end
  end
end
