defmodule YachTui.AuthCommandsTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias Sycophant.Error.Invalid.OAuthFailed
  alias YachTui.Commands
  alias YachTui.Model

  @redirect "http://127.0.0.1:1455/auth/callback?code=c&state=s"

  setup do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    %{m: m}
  end

  test "parses /login with an optional redirect URL and /logout" do
    assert Commands.parse("/login") == {:command, {:login, ""}}
    assert Commands.parse("/login  #{@redirect} ") == {:command, {:login, @redirect}}
    assert Commands.parse("/logout") == {:command, :logout}
  end

  test "/help lists /login and /logout" do
    assert {"/login", "sign in to ChatGPT (or /login <redirect url>)"} in Commands.list()
    assert {"/logout", "sign out of ChatGPT"} in Commands.list()
  end

  test "submitting /login, /login <url> and /logout emits the auth effects", %{m: m} do
    assert {:noreply, _m, [{:login, :start}]} = submit(m, "/login")
    assert {:noreply, _m, [{:login, {:complete, @redirect}}]} = submit(m, "/login #{@redirect}")
    assert {:noreply, _m, [:logout]} = submit(m, "/logout")
  end

  test "a started login shows the URL with the paste hint and opens the browser", %{m: m} do
    url = "https://auth.openai.com/oauth/authorize?x=1"
    {m, effects} = Model.effect_result(m, {:login, :start}, {:ok, url})

    assert effects == [{:open_browser, url}]

    assert last_notice(m) ==
             "Open this URL to sign in to ChatGPT: #{url}. If the browser cannot reach " <>
               "this machine, run /login <the address it was redirected to>."

    assert {_m, []} = Model.effect_result(m, {:open_browser, url}, :ok)
  end

  test "a login that cannot start shows why", %{m: m} do
    {m, []} = Model.effect_result(m, {:login, :start}, {:error, :login_unavailable})
    assert last_notice(m) == "ChatGPT sign-in is unavailable, try again"

    {m, []} = Model.effect_result(m, {:login, :start}, {:error, :eaddrinuse})
    assert last_notice(m) == ":eaddrinuse"
  end

  test "a pasted redirect URL that is rejected shows why", %{m: m} do
    {m, []} = Model.effect_result(m, {:login, {:complete, "x"}}, {:error, :invalid_url})
    assert last_notice(m) == "not a sign-in redirect URL"

    {m, []} = Model.effect_result(m, {:login, {:complete, "x"}}, {:error, :no_pending_login})
    assert last_notice(m) == "no sign-in in progress, run /login first"

    {after_ok, []} = Model.effect_result(m, {:login, {:complete, "x"}}, :ok)
    assert after_ok.transcript.entries == m.transcript.entries
  end

  test "logout reports whether it signed out", %{m: m} do
    {m, []} = Model.effect_result(m, :logout, :ok)
    assert last_notice(m) == "signed out of ChatGPT"

    {m, []} = Model.effect_result(m, :logout, {:error, :sign_out_failed})
    assert last_notice(m) == "could not sign out of ChatGPT, try again"
  end

  test "auth_outcome/2 shows a notice for each sign-in outcome", %{m: m} do
    outcomes = [
      {{:signed_in, %{email: "a@b.c", plan_usage?: true}}, "signed in to ChatGPT as a@b.c"},
      {{:signed_in, %{email: nil, plan_usage?: true}}, "signed in to ChatGPT"},
      {{:signed_in, %{email: "a@b.c", plan_usage?: false}},
       "signed in to ChatGPT as a@b.c, but plan usage was not granted; run /login to re-authorize"},
      {{:login_failed, :cancelled}, "sign-in cancelled"},
      {{:login_failed, %OAuthFailed{code: "access_denied", reason: "denied"}},
       "sign-in cancelled"},
      {{:login_failed, :timeout}, "sign-in timed out"},
      {{:login_failed, %OAuthFailed{code: "bad_state", reason: "mismatch"}},
       "OAuth failed (bad_state): mismatch"}
    ]

    for {outcome, text} <- outcomes do
      assert {shown, []} = Model.auth_outcome(m, outcome)
      assert last_notice(shown) == text
    end
  end

  defp last_notice(m) do
    assert %{kind: :notice, text: text} = List.last(m.transcript.entries)
    text
  end

  defp submit(m, text) do
    ExRatatui.textarea_set_value(m.textarea, text)
    Model.handle_key(m, %Key{code: "enter", kind: "press", modifiers: []})
  end
end

defmodule YachTui.AuthCommandsAppTest do
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime

  test "the App starts the login, opens the browser and shows the outcome" do
    test = self()
    url = "https://auth.openai.com/oauth/authorize?x=1"

    Mimic.expect(Yach.Auth.ChatGPT, :start_login, fn subscriber ->
      send(test, {:started, subscriber})
      {:ok, url}
    end)

    Mimic.expect(YachTui.Browser, :open, fn opened ->
      send(test, {:opened, opened})
      :ok
    end)

    id = start_session()
    {:ok, pid} = YachTui.App.start_link(session_id: id, test_mode: {120, 30}, name: nil)

    for code <- String.graphemes("/login") ++ ["enter"],
        do: :ok = Runtime.inject_event(pid, %Key{code: code, kind: "press"})

    assert_receive {:started, ^pid}, 1_000
    assert_receive {:opened, ^url}, 1_000

    send(pid, {Yach.Auth.ChatGPT, {:signed_in, %{email: "a@b.c", plan_usage?: true}}})

    assert eventually(fn ->
             :sys.get_state(pid).terminal_ref
             |> ExRatatui.get_buffer_content()
             |> String.contains?("signed in to ChatGPT as a@b.c")
           end)
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end
end
