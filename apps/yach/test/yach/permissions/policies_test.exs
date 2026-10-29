defmodule Yach.Permissions.PoliciesTest do
  use ExUnit.Case, async: true

  alias ExCedar.EntityUid
  alias ExCedar.Request
  alias Yach.Permissions.Policies

  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    {:ok, server} = start_supervised({Policies, name: nil, home: home})
    %{server: server, home: home}
  end

  test "baseline allows ordinary tools, asks for bash and forbids unresolved paths", ctx do
    assert {:allow, ["baseline#policy1"], []} = evaluate(ctx, "read")
    assert {:ask, [], []} = evaluate(ctx, "bash")
    assert {:allow, ["baseline#policy2"], []} = evaluate(ctx, "edit", %{"inside_project" => true})
    assert {:ask, [], []} = evaluate(ctx, "edit", %{"inside_project" => false})
    assert {:deny, ["baseline#policy0"], []} = evaluate(ctx, "edit", %{"path_error" => ":loop"})

    assert {:allow, ["baseline#policy3"], []} =
             evaluate(ctx, "remote", %{"kind" => "mcp", "mcp_pass" => true})

    assert {:ask, [], []} = evaluate(ctx, "remote", %{"kind" => "mcp", "mcp_pass" => false})
    assert {:allow, ["baseline#policy1"], []} = evaluate(ctx, "custom", %{"kind" => "plugin"})
  end

  test "global rules reload and broken rules degrade permits", ctx do
    path = Path.join([ctx.home, ".yach", "permissions.cedar"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      ~s|forbid(principal, action, resource == Yach::Tool::"bash") when { context has command && context.command like "git push --force*" };|
    )

    assert {:deny, ["global#policy0"], []} =
             evaluate(ctx, "bash", %{"command" => "git push --force origin"})

    File.write!(path, "permit(principal, action, resource);")
    assert {:allow, ["global#policy0"], []} = evaluate(ctx, "bash")
    File.write!(path, "broken syntax")
    assert {:ask, [], [error]} = evaluate(ctx, "bash")
    assert error =~ path
    assert {:ask, ["baseline#policy1"], [_]} = evaluate(ctx, "read")
    File.write!(path, "permit(principal, action, resource) when { context.nope };")
    assert {:ask, _, [error]} = evaluate(ctx, "read")
    assert error =~ path
  end

  test "validates schema attributes and fails closed when unavailable", ctx do
    assert :ok = Policies.validate(ctx.server, "permit(principal, action, resource);")

    assert {:error, [_ | _]} =
             Policies.validate(
               ctx.server,
               "permit(principal, action, resource) when { context.nope };"
             )

    assert {:ask, [], ["permission policies unavailable"]} =
             evaluate(%{ctx | server: :missing_permission_server}, "read")
  end

  test "forbids a tool for one agent", ctx do
    policy =
      ~s|forbid (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash") when { context has agent && context.agent == "reviewer" };|

    assert :ok = Policies.validate(ctx.server, policy)
    path = Path.join([ctx.home, ".yach", "permissions.cedar"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, policy)

    for {attrs, outcome, policies} <- [
          {%{agent: "reviewer"}, :deny, ["global#policy0"]},
          {%{agent: "engineer"}, :ask, []},
          {%{}, :ask, []}
        ] do
      request =
        Yach.Permissions.Request.build(
          "bash",
          %{"command" => "ls"},
          Map.merge(%{cwd: ctx.home, session_id: "s"}, attrs)
        )

      assert {^outcome, ^policies, []} =
               Policies.evaluate(ctx.server, Path.join(ctx.home, "project"), request)
    end
  end

  defp evaluate(ctx, tool, attrs \\ %{}) do
    request =
      struct!(Request,
        principal: EntityUid.new("Yach::Session", "s"),
        action: EntityUid.new("Yach::Action", "call"),
        resource: EntityUid.new("Yach::Tool", tool),
        context:
          Map.merge(%{"project" => ctx.home, "kind" => "builtin", "arguments" => "{}"}, attrs)
      )

    Policies.evaluate(ctx.server, Path.join(ctx.home, "project"), request)
  end
end
