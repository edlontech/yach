defmodule Yach.Auth.ChatGPTLoginTest do
  use Yach.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Sycophant.OAuth.OpenAI
  alias Sycophant.OAuth.Session
  alias Yach.Auth.ChatGPT
  alias Yach.Auth.Store

  setup {Mimic, :verify_on_exit!}

  setup do
    Mimic.set_mimic_global()
    previous = Application.fetch_env!(:yach, :auth_dir)

    dir =
      Path.join(System.tmp_dir!(), "yach_chat_gpt_login_#{System.unique_integer([:positive])}")

    Application.put_env(:yach, :auth_dir, dir)

    on_exit(fn ->
      ChatGPT.cancel_login()
      Application.put_env(:yach, :auth_dir, previous)
      File.rm_rf!(dir)
    end)

    :ok
  end

  defp credential(scopes \\ ["chatgpt.tokens.use.direct"]) do
    %Credential{
      access_token: "access",
      refresh_token: "refresh",
      id_token: "new-id-token",
      token_type: "Bearer",
      client_id: "oaiapp_client",
      issuer: "https://auth.openai.com",
      subject: "owner",
      email: "owner@example.com",
      scopes: scopes,
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600),
      obtained_at: DateTime.utc_now(:second)
    }
  end

  defp expect_authorize(check) do
    Mimic.expect(OpenAI, :authorize_url, fn opts ->
      check.(opts)
      Mimic.call_original(OpenAI, :authorize_url, [opts])
    end)
  end

  defp state_param(url), do: URI.decode_query(URI.parse(url).query)["state"]

  defp callback_url(url, params) do
    redirect_uri = URI.decode_query(URI.parse(url).query)["redirect_uri"]
    redirect_uri <> "?" <> URI.encode_query(params)
  end

  defp get(url) do
    %URI{port: port, path: path, query: query} = URI.parse(url)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(client, "GET #{path}?#{query} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    response = receive_response(client, "")
    :gen_tcp.close(client)
    response
  end

  defp receive_response(client, response) do
    case :gen_tcp.recv(client, 0, 1_000) do
      {:ok, data} -> receive_response(client, response <> data)
      {:error, :closed} -> response
    end
  end

  test "first login registers as Yach and completes through the loopback listener" do
    expect_authorize(fn opts ->
      assert opts[:agent_name] == "Yach"
      assert opts[:host_id] =~ ~r/^urn:uuid:[0-9a-f-]{36}$/
      refute Keyword.has_key?(opts, :client_id)
      assert opts[:redirect_uri] =~ ~r{^http://127\.0\.0\.1:\d+/auth/callback$}
    end)

    signed_in = credential()

    Mimic.expect(OpenAI, :exchange, fn %Session{}, %{"code" => "c"} -> {:ok, signed_in} end)

    assert {:ok, url} = ChatGPT.start_login(self())
    assert get(callback_url(url, %{code: "c", state: state_param(url)})) =~ "200 OK"

    assert_receive {ChatGPT, {:signed_in, %{email: "owner@example.com", plan_usage?: true}}}
    assert {:ok, record} = Store.read("openai_chatgpt")
    assert record.host_id =~ ~r/^urn:uuid:[0-9a-f-]{36}$/

    assert Map.delete(record, :host_id) == %{
             client_id: "oaiapp_client",
             email: "owner@example.com",
             id_token: "new-id-token",
             credential: signed_in
           }

    assert Bitwise.band(File.stat!(Store.path("openai_chatgpt")).mode, 0o777) == 0o600
  end

  test "cancelling reports to the subscriber and closes the listener" do
    assert {:ok, url} = ChatGPT.start_login(self())
    port = URI.parse(URI.decode_query(URI.parse(url).query)["redirect_uri"]).port

    assert ChatGPT.cancel_login() == :ok
    assert_receive {ChatGPT, {:login_failed, :cancelled}}
    assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [])

    assert ChatGPT.complete_login(callback_url(url, %{state: state_param(url)})) ==
             {:error, :no_pending_login}
  end

  test "re-login reuses the registration and completes through a pasted URL once" do
    host_id = "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad"

    :ok =
      Store.write("openai_chatgpt", %{
        host_id: host_id,
        client_id: "oaiapp_client",
        email: "owner@example.com",
        id_token: "old-id-token",
        credential: nil
      })

    expect_authorize(fn opts ->
      assert opts[:host_id] == host_id
      assert opts[:client_id] == "oaiapp_client"
      assert opts[:id_token_hint] == "old-id-token"
      assert opts[:login_hint] == "owner@example.com"
      refute Keyword.has_key?(opts, :agent_name)
    end)

    Mimic.expect(OpenAI, :exchange, fn _session, %{"code" => "pasted"} ->
      {:ok, credential(["openid"])}
    end)

    assert {:ok, url} = ChatGPT.start_login(self())

    assert ChatGPT.complete_login(callback_url(url, %{code: "pasted", state: state_param(url)})) ==
             :ok

    send(ChatGPT, {:callback, %{"code" => "late", "state" => state_param(url)}})

    assert ChatGPT.complete_login(callback_url(url, %{code: "late", state: state_param(url)})) ==
             {:error, :no_pending_login}

    assert_receive {ChatGPT, {:signed_in, %{email: "owner@example.com", plan_usage?: false}}}
    refute_receive {ChatGPT, _outcome}
    assert {:ok, %{host_id: ^host_id, id_token: "new-id-token"}} = Store.read("openai_chatgpt")
  end

  test "a callback or paste with the wrong state or shape leaves the login waiting" do
    expect_authorize(fn _opts -> :ok end)
    Mimic.expect(OpenAI, :exchange, fn _session, %{"code" => "good"} -> {:ok, credential()} end)

    assert {:ok, url} = ChatGPT.start_login(self())
    redirect_uri = callback_url(url, %{}) |> String.trim_trailing("?")

    for pasted <- [
          "not a url",
          redirect_uri,
          String.replace(redirect_uri, "/auth/callback", "/other") <>
            "?code=x&state=" <> state_param(url),
          callback_url(url, %{code: "forged", state: "forged"}),
          callback_url(url, %{code: "forged"})
        ] do
      assert ChatGPT.complete_login(pasted) == {:error, :invalid_url}
    end

    assert get(callback_url(url, %{code: "forged", state: "forged"})) =~ "200 OK"
    refute_receive {ChatGPT, _outcome}, 100
    assert get(callback_url(url, %{code: "good", state: state_param(url)})) =~ "200 OK"
    assert_receive {ChatGPT, {:signed_in, _}}
  end

  test "a new login replaces the pending one and the session stays out of status reports" do
    test = self()
    first = spawn_link(fn -> receive do: (outcome -> send(test, {:first, outcome})) end)

    assert {:ok, old_url} = ChatGPT.start_login(first)
    assert {:ok, url} = ChatGPT.start_login(self())
    assert_receive {:first, {ChatGPT, {:login_failed, :cancelled}}}
    refute_received {ChatGPT, _outcome}

    assert ChatGPT.complete_login(
             callback_url(old_url, %{code: "c", state: state_param(old_url)})
           ) ==
             {:error, :invalid_url}

    %{session: session} = :sys.get_state(ChatGPT)
    assert session.state == state_param(url)
    refute inspect(:sys.get_status(ChatGPT)) =~ session.code_verifier
  end

  test "login calls return errors instead of exiting when the server is down" do
    :ok = Supervisor.terminate_child(Yach.Supervisor, ChatGPT)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Yach.Supervisor, ChatGPT) end)

    assert ChatGPT.start_login(self()) == {:error, :login_unavailable}

    assert ChatGPT.complete_login("http://localhost/auth/callback?code=c") ==
             {:error, :no_pending_login}

    assert ChatGPT.cancel_login() == :ok
  end

  test "a pending login times out and closes the listener" do
    :ok = Supervisor.terminate_child(Yach.Supervisor, ChatGPT)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Yach.Supervisor, ChatGPT) end)
    start_supervised!({ChatGPT, login_timeout: 50})

    assert {:ok, url} = ChatGPT.start_login(self())
    port = URI.parse(URI.decode_query(URI.parse(url).query)["redirect_uri"]).port

    assert_receive {ChatGPT, {:login_failed, :timeout}}
    assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
  end

  test "a failed exchange, a crashed exchange, and a failed write report login_failed" do
    denied = OAuthFailed.exception(reason: "denied", code: "access_denied")
    Mimic.expect(OpenAI, :exchange, fn _session, _params -> {:error, denied} end)
    Mimic.expect(OpenAI, :exchange, fn _session, _params -> raise "boom" end)
    Mimic.expect(OpenAI, :exchange, fn _session, _params -> {:ok, credential()} end)

    Mimic.expect(Yach.Auth.Lease, :with_lease, fn _name, _fun, _opts ->
      {:error, :lease_timeout}
    end)

    server = Process.whereis(ChatGPT)

    complete = fn ->
      {:ok, url} = ChatGPT.start_login(self())
      :ok = ChatGPT.complete_login(callback_url(url, %{code: "c", state: state_param(url)}))
    end

    complete.()
    assert_receive {ChatGPT, {:login_failed, ^denied}}

    capture_log(fn ->
      complete.()
      assert_receive {ChatGPT, {:login_failed, %RuntimeError{message: "sign-in failed"}}}
    end)

    complete.()
    assert_receive {ChatGPT, {:login_failed, %RuntimeError{message: message}}}
    assert message =~ ":lease_timeout"
    assert Store.read("openai_chatgpt") == {:ok, nil}
    assert Process.whereis(ChatGPT) == server
  end
end
