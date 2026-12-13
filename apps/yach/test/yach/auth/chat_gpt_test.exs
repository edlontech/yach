defmodule Yach.Auth.ChatGPTTest do
  use Yach.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.Error.Provider.ServerError
  alias Sycophant.OAuth.Credential
  alias Sycophant.OAuth.OpenAI
  alias Yach.Auth.ChatGPT
  alias Yach.Auth.Store
  alias Yach.Error.Provider.ChatGPT, as: ChatGPTError

  setup {Mimic, :verify_on_exit!}

  setup do
    Mimic.set_mimic_global()
    previous = Application.fetch_env!(:yach, :auth_dir)
    dir = Path.join(System.tmp_dir!(), "yach_chat_gpt_#{System.unique_integer([:positive])}")
    Application.put_env(:yach, :auth_dir, dir)

    on_exit(fn ->
      Application.put_env(:yach, :auth_dir, previous)
      File.rm_rf!(dir)
    end)

    :ok
  end

  defp credential(access_token, expires_in, scopes \\ ["chatgpt.tokens.use.direct"]) do
    %Credential{
      access_token: access_token,
      refresh_token: "refresh-" <> access_token,
      id_token: "credential-id-token",
      token_type: "Bearer",
      client_id: "oaiapp_client",
      issuer: "https://auth.openai.com",
      subject: "owner",
      email: "owner@example.com",
      scopes: scopes,
      expires_at: DateTime.add(DateTime.utc_now(:second), expires_in),
      obtained_at: DateTime.utc_now(:second)
    }
  end

  defp reset_models_cache do
    :sys.replace_state(ChatGPT, &Map.put(&1, :models, nil))
    on_exit(fn -> :sys.replace_state(ChatGPT, &Map.put(&1, :models, nil)) end)
  end

  defp sign_in(credential) do
    record = %{
      host_id: "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad",
      client_id: "oaiapp_client",
      email: "owner@example.com",
      id_token: "record-id-token",
      credential: credential
    }

    :ok = Store.write("openai_chatgpt", record)
    record
  end

  test "returns a valid token without taking the lease" do
    sign_in(credential("valid", 3600))
    Mimic.reject(Yach.Auth.Lease, :with_lease, 3)
    Mimic.reject(OpenAI, :refresh, 1)

    assert ChatGPT.access_token() == {:ok, "valid"}
  end

  test "concurrent callers on an expired credential share a single refresh" do
    record = sign_in(credential("stale", 60))
    rotated = credential("rotated", 3600)
    Mimic.expect(OpenAI, :refresh, fn %Credential{access_token: "stale"} -> {:ok, rotated} end)

    results =
      1..20
      |> Enum.map(fn _ -> Task.async(&ChatGPT.access_token/0) end)
      |> Task.await_many(10_000)

    assert results == List.duplicate({:ok, "rotated"}, 20)
    assert Store.read("openai_chatgpt") == {:ok, %{record | credential: rotated}}
  end

  test "a slow refresh does not hold up other calls to the token owner" do
    sign_in(credential("stale", 60))
    test = self()

    Mimic.stub(OpenAI, :refresh, fn _credential ->
      send(test, {:refreshing, self()})
      receive do: (:go -> {:ok, credential("rotated", 3600)})
    end)

    token = Task.async(&ChatGPT.access_token/0)
    assert_receive {:refreshing, refresher}

    cancel = Task.async(&ChatGPT.cancel_login/0)
    assert Task.yield(cancel, 500) == {:ok, :ok}

    send(refresher, :go)
    assert Task.await(token) == {:ok, "rotated"}
  end

  test "uses the token another VM rotated while this one waited for the lease" do
    record = sign_in(credential("stale", 60))
    Mimic.reject(OpenAI, :refresh, 1)

    Mimic.stub(Yach.Auth.Lease, :with_lease, fn name, fun, opts ->
      :ok = Store.write("openai_chatgpt", %{record | credential: credential("fresh", 3600)})
      Mimic.call_original(Yach.Auth.Lease, :with_lease, [name, fun, opts])
    end)

    assert ChatGPT.access_token() == {:ok, "fresh"}
  end

  test "a rejected refresh token drops the credential and keeps the registration" do
    record = sign_in(credential("stale", 60))

    Mimic.expect(OpenAI, :refresh, fn _credential ->
      {:error, OAuthFailed.exception(reason: "revoked", code: "invalid_grant")}
    end)

    assert {:error, %ChatGPTError{reason: :relogin}} = ChatGPT.access_token()
    assert Store.read("openai_chatgpt") == {:ok, %{record | credential: nil}}
  end

  test "a server error during refresh leaves the file untouched" do
    sign_in(credential("stale", 60))
    before = File.read!(Store.path("openai_chatgpt"))

    Mimic.expect(OpenAI, :refresh, fn _credential ->
      {:error, ServerError.exception(status: 503)}
    end)

    assert {:error, %ChatGPTError{reason: :refresh_failed}} = ChatGPT.access_token()
    assert File.read!(Store.path("openai_chatgpt")) == before
  end

  test "a credential without the plan scope is refused without refreshing" do
    sign_in(credential("stale", 60, ["openid", "offline_access"]))
    Mimic.reject(OpenAI, :refresh, 1)

    assert {:error, %ChatGPTError{reason: :plan_usage_disabled}} = ChatGPT.access_token()
  end

  test "a corrupt file reads as signed out and the warning names only the path" do
    path = Store.path("openai_chatgpt")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{\"secret-access-token\"")

    log =
      capture_log(fn ->
        assert {:error, %ChatGPTError{reason: :signed_out}} = ChatGPT.access_token()
        assert ChatGPT.status() == :signed_out
      end)

    assert log =~ path
    refute log =~ "secret-access-token"
  end

  test "logout revokes, survives a revoke failure, and keeps the registration" do
    signed_in = credential("valid", 3600)
    record = sign_in(signed_in)

    assert ChatGPT.status() ==
             {:signed_in,
              %{email: "owner@example.com", plan_usage?: true, expires_at: signed_in.expires_at}}

    Mimic.expect(OpenAI, :revoke, fn %Credential{access_token: "valid"} ->
      {:error, ServerError.exception(status: 503)}
    end)

    assert ChatGPT.logout() == :ok
    assert Store.read("openai_chatgpt") == {:ok, %{record | credential: nil}}
    assert ChatGPT.status() == :signed_out

    Mimic.reject(OpenAI, :revoke, 1)
    assert ChatGPT.logout() == :ok
  end

  test "logout reports a failure and keeps the credential when the lease times out" do
    record = sign_in(credential("valid", 3600))
    Mimic.stub(OpenAI, :revoke, fn _credential -> :ok end)

    Mimic.stub(Yach.Auth.Lease, :with_lease, fn _name, _fun, _opts -> {:error, :lease_timeout} end)

    capture_log(fn -> assert ChatGPT.logout() == {:error, :sign_out_failed} end)
    assert Store.read("openai_chatgpt") == {:ok, record}
  end

  test "models lists the account's models only when signed in" do
    models = [%{slug: "gpt-5.5", display_name: "GPT-5.5"}]
    Mimic.expect(OpenAI, :list_models, fn "valid" -> {:ok, models} end)
    capture_log(fn -> assert ChatGPT.models() == [] end)

    sign_in(credential("valid", 3600))
    assert ChatGPT.models() == models
  end

  test "a successful model listing is served from the cache" do
    reset_models_cache()
    models = [%{slug: "gpt-5.5", display_name: "GPT-5.5"}]
    sign_in(credential("valid", 3600))

    Mimic.expect(OpenAI, :list_models, 1, fn "valid" -> {:ok, models} end)

    assert ChatGPT.models() == models
    assert ChatGPT.models() == models
  end

  test "an expired listing is served at once and refreshed in the background" do
    reset_models_cache()
    models = [%{slug: "gpt-5.5", display_name: "GPT-5.5"}]
    sign_in(credential("valid", 3600))
    expired_at = System.monotonic_time(:millisecond) - :timer.hours(1)
    :sys.replace_state(ChatGPT, &Map.put(&1, :models, {expired_at, models}))

    test_pid = self()

    Mimic.stub(OpenAI, :list_models, fn "valid" ->
      send(test_pid, :refreshed)
      {:ok, models}
    end)

    assert ChatGPT.models() == models
    assert_receive :refreshed, 1_000
  end

  test "a failed model listing is not cached" do
    reset_models_cache()
    models = [%{slug: "gpt-5.5", display_name: "GPT-5.5"}]
    sign_in(credential("broken", 3600))

    Mimic.stub(OpenAI, :list_models, fn
      "broken" -> {:error, ServerError.exception(status: 503)}
      "valid" -> {:ok, models}
    end)

    capture_log(fn -> assert ChatGPT.models() == [] end)

    sign_in(credential("valid", 3600))
    assert ChatGPT.models() == models
  end

  test "refresh_models lists again despite a fresh cache and caches the result" do
    reset_models_cache()
    old = [%{slug: "gpt-5.4", display_name: "GPT-5.4"}]
    new = [%{slug: "gpt-5.5", display_name: "GPT-5.5"}]
    sign_in(credential("valid", 3600))
    :sys.replace_state(ChatGPT, &Map.put(&1, :models, {System.monotonic_time(:millisecond), old}))

    Mimic.expect(OpenAI, :list_models, 1, fn "valid" -> {:ok, new} end)

    assert ChatGPT.refresh_models() == new
    assert ChatGPT.models() == new
  end

  test "a lease timeout is a refresh failure" do
    sign_in(credential("stale", 60))

    Mimic.stub(Yach.Auth.Lease, :with_lease, fn _name, _fun, _opts -> {:error, :lease_timeout} end)

    assert {:error, %ChatGPTError{reason: :refresh_failed}} = ChatGPT.access_token()
  end

  test "status reports of the process redact a pending login session" do
    :sys.replace_state(ChatGPT, &Map.put(&1, :session, "pending-session-secret"))
    on_exit(fn -> :sys.replace_state(ChatGPT, &Map.delete(&1, :session)) end)

    refute inspect(:sys.get_status(ChatGPT)) =~ "pending-session-secret"
  end
end
