defmodule Yach.PermissionsTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Yach.Permissions

  defmodule StubServer do
    @moduledoc "Answers select calls with a fixed decision and reports the prompt."
    use GenServer
    def start_link({owner, reply}), do: GenServer.start_link(__MODULE__, {owner, reply})
    @impl true
    def init(state), do: {:ok, state}
    @impl true
    def handle_call(
          {:ui, :select, _source, prompt, _timeout, options},
          _from,
          {owner, reply} = state
        ) do
      send(owner, {:select, prompt, options})
      {:reply, reply, state}
    end

    def handle_call({:ui, :segment, _, _, _}, _from, state), do: {:reply, :ok, state}
    @impl true
    def handle_cast(_, state), do: {:noreply, state}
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
    assert Permissions.call(
             "before_tool_call",
             payload("bash", %{"command" => "ls"}),
             context(cwd, {:ok, ["Allow once"]})
           ) == :ok

    assert_received {:select, "Run command?\nls", _}

    assert Permissions.call(
             "before_tool_call",
             payload("bash", %{"command" => "rm -rf"}),
             context(cwd, {:ok, ["Deny"]})
           ) == {:deny, "user declined"}

    assert Permissions.call(
             "before_tool_call",
             payload("bash", %{"command" => "ls"}),
             context(cwd, {:error, :no_client})
           ) == {:error, :no_client}
  end

  test "a malformed bash call is still confirmed", %{cwd: cwd} do
    assert Permissions.call(
             "before_tool_call",
             payload("bash", %{"command" => ["rm"]}),
             context(cwd, {:ok, ["Deny"]})
           ) == {:deny, "user declined"}

    assert_received {:select, "Run command?\n" <> _, _}
  end

  test "writes inside the project pass without a prompt", %{cwd: cwd} do
    for {tool, path} <- [{"write", "inside/a.txt"}, {"edit", "new/dir/b.txt"}] do
      assert Permissions.call(
               "before_tool_call",
               payload(tool, %{"path" => path}),
               context(cwd, {:ok, ["Deny"]})
             ) == :ok
    end

    refute_received {:select, _, _}
  end

  test "writes through a symlink that escapes the project are confirmed with the real target", %{
    cwd: cwd,
    outside: outside
  } do
    File.ln_s!(outside, Path.join(cwd, "link"))

    assert Permissions.call(
             "before_tool_call",
             payload("write", %{"path" => "link/x.txt"}),
             context(cwd, {:ok, ["Allow once"]})
           ) == :ok

    assert_received {:select, "Write outside project?\n" <> target, _}
    assert target == Path.join(outside, "x.txt")
  end

  test "an unresolvable path is denied, other tools and events pass", %{cwd: cwd} do
    File.ln_s!("b", Path.join(cwd, "a"))
    File.ln_s!("a", Path.join(cwd, "b"))

    assert {:deny, "cannot resolve path: :loop"} =
             Permissions.call(
               "before_tool_call",
               payload("write", %{"path" => "a/x"}),
               context(cwd, {:ok, ["Allow once"]})
             )

    assert Permissions.call(
             "before_tool_call",
             payload("read", %{"path" => "/etc/passwd"}),
             context(cwd, {:ok, ["Deny"]})
           ) == :ok

    assert Permissions.call("before_model_request", %{}, context(cwd, {:ok, ["Deny"]})) == :ok
    refute_received {:select, _, _}
  end

  describe "MCP tools" do
    test "a tool the policy flags is confirmed with its name and JSON arguments", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn ^cwd, "fake__destroy" -> :confirm end)
      call = payload("fake__destroy", %{"id" => 1})

      assert Permissions.call("before_tool_call", call, context(cwd, {:ok, ["Allow once"]})) ==
               :ok

      assert_received {:select, ~s|Run MCP tool?\nfake__destroy\n{"id":1}|, _}

      assert {:deny, _} =
               Permissions.call("before_tool_call", call, context(cwd, {:ok, ["Deny"]}))
    end

    test "a tool the policy passes runs without a prompt", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn _, _ -> :pass end)

      assert Permissions.call(
               "before_tool_call",
               payload("fake__echo", %{}),
               context(cwd, {:ok, ["Deny"]})
             ) == :ok

      refute_received {:select, _, _}
    end

    test "non-MCP tools keep their own rules", %{cwd: cwd} do
      Mimic.stub(Yach.MCP.Catalog, :policy, fn _, _ -> :not_mcp end)

      assert Permissions.call(
               "before_tool_call",
               payload("bash", %{"command" => "ls"}),
               context(cwd, {:ok, ["Allow once"]})
             ) == :ok

      assert_received {:select, "Run command?\nls", _}

      assert Permissions.call(
               "before_tool_call",
               payload("read", %{"path" => "x"}),
               context(cwd, {:ok, ["Deny"]})
             ) == :ok
    end
  end
end
