defmodule Yach.Auth.ApiKeyTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Yach.Auth.ApiKey

  setup do
    providers = Application.get_env(:sycophant, :providers)
    env = System.get_env("ANTHROPIC_API_KEY")
    System.delete_env("ANTHROPIC_API_KEY")

    on_exit(fn ->
      if providers,
        do: Application.put_env(:sycophant, :providers, providers),
        else: Application.delete_env(:sycophant, :providers)

      if env,
        do: System.put_env("ANTHROPIC_API_KEY", env),
        else: System.delete_env("ANTHROPIC_API_KEY")
    end)
  end

  test "providers/0 lists single API key providers and skips multi-credential ones" do
    ids = Enum.map(ApiKey.providers(), & &1.id)

    assert %{name: "Anthropic", env: "ANTHROPIC_API_KEY", source: nil} =
             Enum.find(ApiKey.providers(), &(&1.id == :anthropic))

    assert :google in ids
    refute :azure in ids
    refute :amazon_bedrock in ids
  end

  test "a stored key wins over the env var and deleting it falls back to the env var" do
    System.put_env("ANTHROPIC_API_KEY", "from-env")
    expect(HushOsKeychain, :put, fn "yach.api_key.anthropic", "from-keychain" -> :ok end)

    assert :ok = ApiKey.put(:anthropic, "from-keychain")
    assert {:ok, %{api_key: "from-keychain"}} = Sycophant.Credentials.resolve(:anthropic)
    assert %{source: :keychain} = Enum.find(ApiKey.providers(), &(&1.id == :anthropic))

    expect(HushOsKeychain, :delete, fn "yach.api_key.anthropic" -> :ok end)

    assert :ok = ApiKey.delete(:anthropic)
    assert {:ok, %{api_key: "from-env"}} = Sycophant.Credentials.resolve(:anthropic)
    assert %{source: :env} = Enum.find(ApiKey.providers(), &(&1.id == :anthropic))
  end

  test "fetch/1 returns the key in use and :not_found without one" do
    assert ApiKey.fetch(:anthropic) == {:error, :not_found}

    System.put_env("ANTHROPIC_API_KEY", "from-env")
    assert ApiKey.fetch(:anthropic) == {:ok, "from-env"}

    expect(HushOsKeychain, :put, fn "yach.api_key.anthropic", "from-keychain" -> :ok end)
    :ok = ApiKey.put(:anthropic, "from-keychain")
    assert ApiKey.fetch(:anthropic) == {:ok, "from-keychain"}
  end

  test "a keychain failure leaves the config alone and names the service" do
    expect(HushOsKeychain, :put, fn _service, _key -> {:error, {:access_denied, "no"}} end)

    assert {:error, message} = ApiKey.put(:anthropic, "secret")
    assert message =~ "access denied: no"
    assert message =~ "yach.api_key.anthropic"
    refute message =~ "secret"
    assert {:error, _missing} = Sycophant.Credentials.resolve(:anthropic)
  end

  test "deleting a key that is not stored still succeeds" do
    expect(HushOsKeychain, :delete, fn _service -> {:error, :not_found} end)
    assert :ok = ApiKey.delete(:anthropic)
  end

  test "load/0 copies stored keys and ignores missing ones" do
    stub(HushOsKeychain, :fetch, fn
      "yach.api_key.anthropic" -> {:ok, "loaded"}
      _service -> {:error, :not_found}
    end)

    assert :ok = ApiKey.load()
    assert {:ok, %{api_key: "loaded"}} = Sycophant.Credentials.resolve(:anthropic)
    assert [:anthropic] = for(%{source: :keychain, id: id} <- ApiKey.providers(), do: id)
  end
end
