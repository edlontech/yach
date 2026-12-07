defmodule Yach.Permissions.RuleTest do
  use ExUnit.Case, async: true
  alias Yach.Permissions.Policies
  alias Yach.Permissions.Request
  alias Yach.Permissions.Rule
  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    {:ok, policies} = start_supervised({Policies, name: nil, home: home})

    %{
      policies: policies,
      home: home,
      context: %{cwd: Path.join(home, "project"), session_id: "s"}
    }
  end

  test "appended shell rules match only the exact command in the exact project", ctx do
    request = Request.build("bash", %{"command" => "mix test"}, ctx.context)
    assert {:ok, rule} = Rule.for_request(request)
    assert :ok = Rule.append(rule, home: ctx.home, policies: ctx.policies)
    assert {:allow, _, []} = Policies.evaluate(ctx.policies, ctx.context.cwd, request)

    for command <- ["mix test; rm x", "mix test && rm x", "mix test2"] do
      request = Request.build("bash", %{"command" => command}, ctx.context)
      assert {:ask, [], []} = Policies.evaluate(ctx.policies, ctx.context.cwd, request)
    end

    elsewhere =
      Request.build("bash", %{"command" => "mix test"}, %{ctx.context | cwd: "/elsewhere"})

    assert {:ask, [], []} = Policies.evaluate(ctx.policies, "/elsewhere", elsewhere)
    quoted = Request.build("bash", %{"command" => ~s|mix test "a\\b.ex"|}, ctx.context)
    {:ok, other_rule} = Rule.for_request(quoted)
    assert :ok = Rule.append(other_rule, home: ctx.home, policies: ctx.policies)
    assert {:allow, _, []} = Policies.evaluate(ctx.policies, ctx.context.cwd, quoted)
    path = Path.join([ctx.home, ".yach", "permissions.cedar"])
    text = File.read!(path)
    assert :ok = Policies.validate(ctx.policies, text)
    assert {:error, _} = Rule.append("not a rule", home: ctx.home, policies: ctx.policies)
    assert File.read!(path) == text
  end

  test "outside paths and MCP tools are narrow; protected or compound calls have no rule", ctx do
    outside = Request.build("edit", %{"path" => Path.join(ctx.home, "outside")}, ctx.context)
    {:ok, rule} = Rule.for_request(outside)
    :ok = Rule.append(rule, home: ctx.home, policies: ctx.policies)
    assert {:allow, _, []} = Policies.evaluate(ctx.policies, ctx.context.cwd, outside)
    other = Request.build("edit", %{"path" => Path.join(ctx.home, "different")}, ctx.context)
    assert {:ask, [], []} = Policies.evaluate(ctx.policies, ctx.context.cwd, other)
    Mimic.stub(Yach.MCP.Catalog, :policy, fn _, _ -> :confirm end)
    mcp = Request.build("remote__destroy", %{}, ctx.context)
    {:ok, rule} = Rule.for_request(mcp)
    :ok = Rule.append(rule, home: ctx.home, policies: ctx.policies)
    assert {:allow, _, []} = Policies.evaluate(ctx.policies, ctx.context.cwd, mcp)
    Mimic.stub(Yach.A2A.Directory, :policy, fn _, _ -> :confirm end)
    a2a = Request.build("a2a__research", %{"action" => "send"}, ctx.context)
    assert a2a.context["kind"] == "a2a"
    assert {:ask, [], []} = Policies.evaluate(ctx.policies, ctx.context.cwd, a2a)
    {:ok, rule} = Rule.for_request(a2a)
    :ok = Rule.append(rule, home: ctx.home, policies: ctx.policies)
    assert {:allow, _, []} = Policies.evaluate(ctx.policies, ctx.context.cwd, a2a)

    for request <- [
          %{outside | context: Map.put(outside.context, "protected", true)},
          %{outside | context: Map.put(outside.context, "path_error", ":loop")},
          Request.build("bash", %{"command" => "a; b"}, ctx.context),
          %{
            outside
            | resource: ExCedar.EntityUid.new("Yach::Tool", "read"),
              context: Map.put(outside.context, "kind", "builtin")
          }
        ],
        do: assert(Rule.for_request(request) == :none)
  end
end
