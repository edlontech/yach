defmodule Yach.Store.McpCatalogTest do
  use Yach.DataCase, async: false

  alias Yach.Store

  defp attrs(scope, id, tools) do
    %{
      scope_key: scope,
      server_id: id,
      config_digest: "d",
      yach_version: "0",
      server_info: %{},
      tools: tools
    }
  end

  test "upsert replaces, list filters by scope key and delete removes" do
    {:ok, _} = Store.upsert_mcp_catalog(attrs("global", "a", [%{"name" => "x"}]))
    {:ok, _} = Store.upsert_mcp_catalog(attrs("global", "a", [%{"name" => "y"}]))
    {:ok, _} = Store.upsert_mcp_catalog(attrs("project:/p", "b", []))

    assert [%{server_id: "a", tools: [%{"name" => "y"}]}] = Store.list_mcp_catalogs(["global"])
    assert length(Store.list_mcp_catalogs(["global", "project:/p"])) == 2

    assert Store.delete_mcp_catalog("global", "a") == :ok
    assert Store.list_mcp_catalogs(["global"]) == []
  end
end
