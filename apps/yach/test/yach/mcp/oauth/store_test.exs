defmodule Yach.MCP.OAuth.StoreTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Yach.MCP.OAuth.Store

  @resource "https://mcp.example.com/mcp"

  setup do
    stub(HushOsKeychain, :put, fn service, secret ->
      Process.put({:keychain, service}, secret)
      :ok
    end)

    stub(HushOsKeychain, :fetch, fn service ->
      case Process.get({:keychain, service}) do
        nil -> {:error, :not_found}
        secret -> {:ok, secret}
      end
    end)

    stub(HushOsKeychain, :delete, fn service ->
      case Process.delete({:keychain, service}) do
        nil -> {:error, :not_found}
        _secret -> :ok
      end
    end)

    :ok
  end

  defp record(overrides) do
    Map.merge(
      %{
        resource: @resource,
        resource_indicator: nil,
        issuer: "https://auth.example.com",
        token_endpoint: "https://auth.example.com/token",
        client_id: "client-1",
        client_secret: nil,
        auth_method: nil,
        access_token: "access-1",
        refresh_token: nil,
        expires_at: nil,
        scope: nil
      },
      overrides
    )
  end

  test "full and minimal records round-trip through the keychain" do
    full =
      record(%{
        client_secret: "shh",
        auth_method: :client_secret_basic,
        refresh_token: "refresh-1",
        expires_at: ~U[2026-10-26 12:00:00Z],
        scope: "read write"
      })

    assert :ok = Store.put(full)
    assert Store.fetch(@resource) == {:ok, full}

    minimal = record(%{})
    assert :ok = Store.put(minimal)
    assert Store.fetch(@resource) == {:ok, minimal}

    assert :ok = Store.delete(@resource)
    assert Store.fetch(@resource) == :not_found
    assert :ok = Store.delete(@resource)
  end

  test "the resource indicator round-trips, nil included" do
    for indicator <- [nil, "https://other/indicator"] do
      record = record(%{resource_indicator: indicator})
      assert :ok = Store.put(record)
      assert Store.fetch(@resource) == {:ok, record}
    end
  end

  test "an unavailable keychain is reported as such" do
    stub(HushOsKeychain, :fetch, fn _service -> {:error, {:unavailable, "no secret service"}} end)
    assert Store.fetch(@resource) == {:error, {:unavailable, "no secret service"}}
  end

  test "unreadable contents give a fixed reason that leaks nothing" do
    service = Store.service(@resource)

    for contents <- [
          "not json secret-token",
          JSON.encode!(%{version: 2, resource: @resource, access_token: "secret-token"}),
          JSON.encode!(%{
            version: 1,
            resource: @resource,
            issuer: "i",
            token_endpoint: "t",
            client_id: "c"
          }),
          JSON.encode!(
            Map.merge(record(%{access_token: "secret-token"}), %{
              version: 1,
              resource: "https://other/mcp"
            })
          )
        ] do
      Process.put({:keychain, service}, contents)
      assert Store.fetch(@resource) == {:error, "invalid stored OAuth record"}
    end
  end

  test "service names are stable, prefixed and fixed-length" do
    assert Store.service(@resource) == Store.service(@resource)
    refute Store.service(@resource) == Store.service("https://other/mcp")
    assert "yach.mcp_oauth." <> _ = Store.service(@resource)
    assert String.length(Store.service(@resource)) == 47
  end
end
