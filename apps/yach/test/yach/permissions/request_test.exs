defmodule Yach.Permissions.RequestTest do
  use ExUnit.Case, async: true
  alias Yach.Permissions.Notes
  alias Yach.Permissions.Policies
  alias Yach.Permissions.Request
  @moduletag :tmp_dir

  test "agent attributes are carried from the tool context", %{tmp_dir: cwd} do
    {:ok, server} = start_supervised({Policies, name: nil, home: cwd})
    {sets, [], schema, entities} = GenServer.call(server, {:sets, cwd})

    for isolated <- [true, false] do
      request =
        Request.build("bash", %{"command" => "ls"}, %{
          cwd: cwd,
          session_id: "s",
          agent: "reviewer",
          handle: "reviewer-1",
          parent_agent: "engineer",
          isolated: isolated
        })

      assert request.context["agent"] == "reviewer"
      assert request.context["handle"] == "reviewer-1"
      assert request.context["parent_agent"] == "engineer"
      assert request.context["isolated"] == isolated

      for {_, set} <- sets do
        assert {:ok, _} = ExCedar.Authorizer.authorize(set, entities, request, schema: schema)
      end
    end
  end

  test "absent or nil agent attributes and non-boolean isolation are omitted", %{tmp_dir: cwd} do
    ctx = %{cwd: cwd, session_id: "s"}

    for attrs <- [
          %{},
          %{agent: nil, handle: nil, parent_agent: nil, isolated: nil},
          %{isolated: "false"},
          %{isolated: 0}
        ] do
      request = Request.build("read", %{}, Map.merge(ctx, attrs))

      for key <- ["agent", "handle", "parent_agent", "isolated"] do
        refute Map.has_key?(request.context, key)
      end
    end
  end

  test "compound commands are conservatively identified" do
    for command <- ["a; b", "a && b", "a | b", "a > f", "a `b`", "a $(b)", "a\nb"],
        do: assert(Request.compound?(command))

    for command <- ["mix test", "git status --short"], do: refute(Request.compound?(command))
  end

  test "resolved paths govern boundaries, symlinks and protected control files", %{tmp_dir: cwd} do
    ctx = %{cwd: cwd, session_id: "s"}
    outside = Path.dirname(cwd)
    File.ln_s!(outside, Path.join(cwd, "escape"))
    request = Request.build("edit", %{"path" => "escape/a"}, ctx)
    assert request.context["path"] == Path.join(outside, "a")
    refute request.context["inside_project"]
    File.ln_s!("b", Path.join(cwd, "a"))
    File.ln_s!("a", Path.join(cwd, "b"))
    request = Request.build("edit", %{"path" => "a"}, ctx)
    assert request.context["path_error"] == ":loop"
    refute Map.has_key?(request.context, "path")
    {:ok, server} = start_supervised({Policies, name: nil, home: cwd})
    assert {:deny, ["baseline#policy0"], []} = Policies.evaluate(server, cwd, request)
    {sets, _, schema, entities} = GenServer.call(server, {:sets, cwd})

    for {_, set} <- sets,
        do:
          assert({:ok, _} = ExCedar.Authorizer.authorize(set, entities, request, schema: schema))

    for path <- [
          ".yach/permissions.cedar",
          ".yach/a2a.exs",
          ".mcp.json",
          ".YACH/PERMISSIONS.CEDAR",
          Path.join([Application.fetch_env!(:yach, :plugins_home), ".yach", "plugins.exs"])
        ] do
      assert Request.protected?(Request.build("write", %{"path" => path}, ctx))
    end

    request = Request.build("write", %{"path" => "lib/a.ex"}, ctx)
    refute Request.protected?(request)
    assert request.context["inside_project"]
  end

  test "review notes are protected control files", %{tmp_dir: cwd} do
    path = Notes.path("/elsewhere/project")

    assert Request.protected?(
             Request.build("write", %{"path" => path}, %{cwd: cwd, session_id: "s"})
           )
  end

  test "classification and generated contexts validate against the shipped schema", %{
    tmp_dir: cwd
  } do
    Mimic.stub(Yach.MCP.Catalog, :policy, fn _, tool ->
      case tool do
        "remote__pass" -> :pass
        "remote__confirm" -> :confirm
        _ -> :not_mcp
      end
    end)

    Mimic.stub(Yach.A2A.Directory, :policy, fn _, tool ->
      case tool do
        "a2a__quiet" -> :pass
        "a2a__" <> _ -> :confirm
        _ -> :not_a2a
      end
    end)

    ctx = %{cwd: cwd, session_id: "s"}
    {:ok, server} = start_supervised({Policies, name: nil, home: cwd})

    for {tool, args, kind, outcome} <- [
          {"read", %{}, "builtin", :allow},
          {"bash", %{"command" => "ls"}, "builtin", :ask},
          {"edit", %{"path" => "new"}, "builtin", :allow},
          {"custom", %{}, "plugin", :allow},
          {"remote__pass", %{}, "mcp", :allow},
          {"remote__confirm", %{}, "mcp", :ask},
          {"a2a", %{"action" => "list"}, "plugin", :allow},
          {"a2a__quiet", %{"action" => "send"}, "a2a", :allow},
          {"a2a__loud", %{"action" => "send"}, "a2a", :ask}
        ] do
      request = Request.build(tool, args, ctx)
      assert request.context["kind"] == kind
      if kind == "mcp", do: assert(request.context["mcp_pass"] == (outcome == :allow))
      if kind == "a2a", do: assert(request.context["a2a_pass"] == (outcome == :allow))
      assert {^outcome, _, []} = Policies.evaluate(server, cwd, request)
      {sets, _, schema, entities} = GenServer.call(server, {:sets, cwd})

      for {_, set} <- sets,
          do:
            assert(
              {:ok, _} = ExCedar.Authorizer.authorize(set, entities, request, schema: schema)
            )
    end
  end
end
