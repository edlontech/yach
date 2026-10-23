defmodule YachTui.AuthCommandsTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias Sycophant.Error.Invalid.OAuthFailed
  alias YachTui.Commands
  alias YachTui.Model

  @redirect "http://127.0.0.1:1455/auth/callback?code=c&state=s"
  @chat_gpt %{id: :chatgpt, name: "ChatGPT (subscription)", env: nil, source: nil}
  @openai %{id: :openai, name: "OpenAI", env: "OPENAI_API_KEY", source: nil}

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
    assert {"/login", "sign in to a provider (or /login <ChatGPT redirect url>)"} in Commands.list()
    assert {"/logout", "sign out of a provider"} in Commands.list()
  end

  test "submitting /login, /login <url> and /logout emits the auth effects", %{m: m} do
    assert {:noreply, _m, [{:open_picker, :login}]} = submit(m, "/login")
    assert {:noreply, _m, [{:login, {:complete, @redirect}}]} = submit(m, "/login #{@redirect}")
    assert {:noreply, _m, [{:open_picker, :logout}]} = submit(m, "/logout")
  end

  test "login: true opens the /login picker after attaching" do
    assert {_m, [:attach, {:open_picker, :login}]} =
             Model.new("s", textarea: ExRatatui.textarea_new(), login: true)
  end

  test "a ChatGPT sign-in with plan usage adopts a ChatGPT model", %{m: m} do
    assert {_m, [{:adopt_model, :chatgpt}]} =
             Model.auth_outcome(m, {:signed_in, %{email: nil, plan_usage?: true}})

    assert {_m, []} = Model.auth_outcome(m, {:signed_in, %{email: nil, plan_usage?: false}})
  end

  test "adopting a model switches only away from an unusable model", %{m: m} do
    models = [%{spec: "anthropic:claude", name: "C"}, %{spec: "openai:gpt-5", name: "G"}]
    placeholder = %{m | model_name: "openai:gpt-5"}
    unusable = %{m | model_name: "xai:grok"}

    assert {_m, []} = Model.effect_result(placeholder, {:adopt_model, :anthropic}, models)

    assert {_m, [{:set_model, "anthropic:claude"}]} =
             Model.effect_result(unusable, {:adopt_model, :anthropic}, models)

    assert {_m, []} = Model.effect_result(unusable, {:adopt_model, :mistral}, models)
  end

  test "picking ChatGPT in the /login and /logout pickers runs the ChatGPT flow", %{m: m} do
    m = Model.open_picker(m, :login, [@chat_gpt, @openai])
    assert {:noreply, %{picker: nil}, [{:login, :start}]} = press(m, "enter")

    m = Model.open_picker(m, :logout, [@chat_gpt])
    assert {:noreply, %{picker: nil}, [:logout]} = press(m, "enter")
  end

  test "picking an API key provider asks for the key and saves it trimmed", %{m: m} do
    m = Model.open_picker(m, :login, [@chat_gpt, @openai])
    {:noreply, m, []} = press(m, "down")
    {:noreply, m, []} = press(m, "enter")

    assert %{picker: nil, dialogs: [%{kind: :api_key, provider: @openai}]} = m

    {m, []} = Model.paste(m, " sk-secret\n")
    screen = render(m)
    assert screen =~ "Paste your OpenAI API key"
    refute screen =~ "sk-secret"
    refute inspect(m) =~ "sk-secret"

    assert {:noreply, %{dialogs: []}, [{:save_api_key, @openai, "sk-secret"}]} =
             press(m, "enter")
  end

  test "an empty or cancelled API key saves nothing", %{m: m} do
    m = Model.open_picker(m, :login, [@openai])
    {:noreply, m, []} = press(m, "enter")
    assert {:noreply, %{dialogs: []}, []} = press(m, "enter")

    {:noreply, m, []} = m |> Model.open_picker(:login, [@openai]) |> press("enter")
    {m, []} = Model.paste(m, "sk-secret")
    assert {:noreply, %{dialogs: []}, []} = press(m, "esc")
  end

  test "picking an API key provider in /logout deletes its key", %{m: m} do
    m = Model.open_picker(m, :logout, [%{@openai | source: :keychain}])
    assert screen_of_picker(m) =~ "OpenAI  OPENAI_API_KEY  (keychain)"

    assert {:noreply, %{picker: nil}, [{:delete_api_key, %{id: :openai}}]} = press(m, "enter")
  end

  test "API key results are shown", %{m: m} do
    {m, [{:adopt_model, :openai}]} = Model.effect_result(m, {:save_api_key, @openai, "k"}, :ok)
    assert last_notice(m) == "OpenAI API key saved to the OS keychain"

    {m, []} = Model.effect_result(m, {:save_api_key, @openai, "k"}, {:error, "denied"})
    assert last_notice(m) == "denied"

    {m, []} = Model.effect_result(m, {:delete_api_key, @openai}, :ok)
    assert last_notice(m) == "OpenAI API key removed from the OS keychain"

    {m, []} = Model.effect_result(m, {:delete_api_key, @openai}, {:error, "locked"})
    assert last_notice(m) == "locked"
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
      assert {shown, _effects} = Model.auth_outcome(m, outcome)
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

  defp press(m, code), do: Model.handle_key(m, %Key{code: code, kind: "press", modifiers: []})

  defp screen_of_picker(m), do: Enum.map_join(m.picker.items, "\n", &elem(&1, 0))

  defp render(m) do
    terminal = ExRatatui.init_test_terminal(100, 30)

    :ok =
      ExRatatui.draw(terminal, YachTui.View.render(m, %ExRatatui.Frame{width: 100, height: 30}))

    ExRatatui.get_buffer_content(terminal)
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

    assert eventually(fn -> :sys.get_state(pid).user_state.picker != nil end)
    :ok = Runtime.inject_event(pid, %Key{code: "enter", kind: "press"})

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
