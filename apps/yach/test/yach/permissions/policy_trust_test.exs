defmodule Yach.Permissions.PolicyTrustTest do
  use Yach.DataCase
  alias ExCedar.EntityUid
  alias ExCedar.Request
  alias Yach.Permissions.Policies
  @moduletag :tmp_dir

  test "untrusted project rules are ignored and trusted forbids beat global permits", %{
    tmp_dir: home
  } do
    project = Path.join(home, "project")
    File.mkdir_p!(Path.join(project, ".yach"))
    File.mkdir_p!(Path.join(home, ".yach"))

    File.write!(
      Path.join([home, ".yach", "permissions.cedar"]),
      "permit(principal, action, resource);"
    )

    File.write!(
      Path.join([project, ".yach", "permissions.cedar"]),
      "forbid(principal, action, resource);"
    )

    {:ok, server} = start_supervised({Policies, name: nil, home: home})

    request =
      struct!(Request,
        principal: EntityUid.new("Yach::Session", "s"),
        action: EntityUid.new("Yach::Action", "call"),
        resource: EntityUid.new("Yach::Tool", "bash"),
        context: %{"project" => project, "kind" => "builtin", "arguments" => "{}"}
      )

    assert {:allow, ["global#policy0"], []} = Policies.evaluate(server, project, request)
    :ok = Yach.ProjectTrust.grant(project)
    assert {:deny, ["project#policy0"], []} = Policies.evaluate(server, project, request)
    File.write!(Path.join([home, ".yach", "permissions.cedar"]), "broken")
    assert {:deny, ["project#policy0"], [_]} = Policies.evaluate(server, project, request)
  end
end
