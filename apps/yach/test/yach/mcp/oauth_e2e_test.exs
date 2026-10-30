defmodule Yach.MCP.OAuthE2ETest do
  use Yach.DataCase, async: false
  use Yach.MCPCase
  use Mimic

  @moduletag :tmp_dir

  alias Yach.Error.Tool.Failed
  alias Yach.MCP.Catalog
  alias Yach.MCP.OAuth
  alias Yach.MCP.OAuth.Store
  alias Yach.MCP.Server
  alias Yach.Test.OAuthMCP

  setup :set_mimic_global

  setup %{tmp_dir: tmp} do
    {:ok, keychain} = Agent.start_link(fn -> %{} end)

    stub(HushOsKeychain, :fetch, fn service ->
      case Agent.get(keychain, &Map.get(&1, service)) do
        nil -> {:error, :not_found}
        secret -> {:ok, secret}
      end
    end)

    stub(HushOsKeychain, :put, fn service, secret ->
      Agent.update(keychain, &Map.put(&1, service, secret))
    end)

    stub(HushOsKeychain, :delete, fn service ->
      Agent.update(keychain, &Map.delete(&1, service))
    end)

    url = OAuthMCP.start!()
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    start_catalog!(home)
    write_mcp_exs(home, ~s|remote: [transport: {:http, url: "#{url}"}]|)
    :ok = Catalog.reload(tmp)
    on_exit(fn -> OAuth.cancel_login(url) end)

    %{url: url, cwd: tmp}
  end

  defp echo,
    do: Yach.MCP.call_tool("global", "remote", "echo", %{"text" => "hi"}, %{deadline_ms: nil})

  defp row, do: Enum.find(Catalog.servers(["global"]), &(&1.id == "remote"))

  defp follow(url) do
    {:ok, response} = Finch.build(:get, url) |> Finch.request(Anubis.Finch)
    response
  end

  defp sign_in(cwd) do
    test = self()
    {:ok, target} = Catalog.auth_target(cwd, "remote")
    {:ok, authorize} = OAuth.start_login(target, &send(test, {:outcome, &1}))

    %{status: 302, headers: headers} = follow(authorize)
    {_name, callback} = List.keyfind(headers, "location", 0)
    %{status: 200} = follow(callback)
    assert_receive {:outcome, {:signed_in, "remote"}}, 5_000
  end

  test "sign-in, proactive refresh and one retry against a real OAuth MCP server", %{
    url: url,
    cwd: cwd
  } do
    assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} = echo()
    assert %{status: :needs_auth, auth: :signed_out} = row()

    sign_in(cwd)
    assert echo() == {:ok, "echo: hi"}
    assert %{status: :ready, auth: :signed_in} = row()

    :ok = Server.stop(Server.name("global", "remote"), :test)
    {:ok, record} = Store.fetch(url)
    :ok = Store.put(%{record | expires_at: DateTime.add(DateTime.utc_now(), -10)})
    assert echo() == {:ok, "echo: hi"}
    assert OAuthMCP.refreshes() == 1

    OAuthMCP.fail_next_calls(1)
    assert echo() == {:ok, "echo: hi"}
    assert OAuthMCP.refreshes() == 2

    OAuthMCP.fail_next_calls(2)
    assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} = echo()
    flush_catalog()
  end
end
