defmodule Yach.Auth.StoreTest do
  use ExUnit.Case, async: true
  use Mimic

  import Bitwise, only: [band: 2]

  alias Yach.Auth.Store

  setup do
    name = "store_test_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(Store.path(name)) end)
    {:ok, name: name}
  end

  test "round trips a full credential record", %{name: name} do
    record = %{
      host_id: "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad",
      client_id: "client",
      email: "owner@example.com",
      id_token: "identity-token",
      credential: %Sycophant.OAuth.Credential{
        access_token: "access-token",
        refresh_token: "refresh-token",
        id_token: "identity-token",
        token_type: "Bearer",
        client_id: "client",
        issuer: "https://auth.openai.com",
        subject: "owner",
        email: "owner@example.com",
        scopes: ["openid", "offline_access"],
        expires_at: ~U[2026-10-14 16:00:00Z],
        obtained_at: ~U[2026-10-14 15:00:00Z]
      }
    }

    assert Store.write(name, record) == :ok
    assert Store.read(name) == {:ok, record}

    assert Store.path(name) ==
             Path.join(Application.fetch_env!(:yach, :auth_dir), name <> ".json")

    assert JSON.decode!(File.read!(Store.path(name)))["version"] == 1
  end

  test "round trips identity without a credential", %{name: name} do
    record = %{
      host_id: "host",
      client_id: "client",
      email: "owner@example.com",
      id_token: "identity-token",
      credential: nil
    }

    assert Store.write(name, record) == :ok
    assert Store.read(name) == {:ok, record}
  end

  test "writes owner-only file and tightens existing directory permissions", %{name: name} do
    dir = Path.dirname(Store.path(name))
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    record = %{host_id: "host", client_id: nil, email: nil, id_token: nil, credential: nil}

    assert Store.write(name, record) == :ok
    assert band(File.stat!(Store.path(name)).mode, 0o777) == 0o600
    assert band(File.stat!(dir).mode, 0o777) == 0o700
  end

  test "failed rename preserves previous content and removes temporary file", %{name: name} do
    record = %{
      host_id: "previous-host",
      client_id: nil,
      email: nil,
      id_token: nil,
      credential: nil
    }

    assert Store.write(name, record) == :ok
    previous = File.read!(Store.path(name))
    stub(File, :rename, fn _, _ -> {:error, :eacces} end)

    assert Store.write(name, %{record | host_id: "new-host"}) == {:error, :eacces}
    assert File.read!(Store.path(name)) == previous
    assert Path.wildcard(Store.path(name) <> ".*.tmp") == []
  end

  test "corrupt JSON returns an error without credential contents", %{name: name} do
    secret = "secret-access-token"
    File.mkdir_p!(Path.dirname(Store.path(name)))
    File.write!(Store.path(name), "{\"access_token\":\"" <> secret <> "\",broken}")

    assert {:error, reason} = Store.read(name)
    refute inspect(reason) =~ secret
    assert reason == :invalid_json
  end

  test "invalid records return safe errors instead of decoder exceptions", %{name: name} do
    dir = Path.dirname(Store.path(name))
    File.mkdir_p!(dir)
    base = %{"version" => 1, "host_id" => "host", "credential" => nil}

    for data <- [
          Map.put(base, "version", 2),
          Map.put(base, "host_id", nil),
          Map.put(base, "id_token", ["secret-token"]),
          Map.put(base, "credential", %{"__type__" => "secret-token"}),
          Map.put(base, "credential", %{
            "__type__" => "OAuthCredential",
            "access_token" => "secret-token"
          })
        ] do
      File.write!(Store.path(name), JSON.encode!(data))
      assert {:error, :invalid_record} = Store.read(name)
    end
  end

  test "absent file returns nil", %{name: name} do
    assert Store.read(name) == {:ok, nil}
  end
end
