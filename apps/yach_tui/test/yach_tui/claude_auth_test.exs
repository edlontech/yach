defmodule YachTui.ClaudeAuthTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias YachTui.Model

  @claude %{id: :claude, name: "Claude Pro/Max (subscription)", env: nil, source: nil}

  setup do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    %{m: m}
  end

  test "picking Claude in /login and /logout runs the Claude flow", %{m: m} do
    m = Model.open_picker(m, :login, [@claude])
    assert {:noreply, %{picker: nil}, [{:login, :claude}]} = press(m, "enter")

    m = Model.open_picker(m, :logout, [%{@claude | source: :signed_in}])
    assert {:noreply, %{picker: nil}, [{:logout, :claude}]} = press(m, "enter")
  end

  test "a started Claude login shows the URL and opens the browser", %{m: m} do
    url = "https://claude.ai/oauth/authorize?x=1"
    {m, [{:open_browser, ^url}]} = Model.effect_result(m, {:login, :claude}, {:ok, url})
    assert last_notice(m) =~ "Open this URL to sign in to Claude: #{url}."

    {m, []} = Model.effect_result(m, {:login, :claude}, {:error, :login_unavailable})
    assert last_notice(m) == "Claude sign-in is unavailable, try again"
  end

  test "a Claude sign-in names the plan and adopts a Claude model", %{m: m} do
    profile = %{
      organization_type: "claude_max",
      seat_tier: nil,
      rate_limit_tier: "default_claude_max_20x",
      subscription_status: "active",
      extra_usage?: false
    }

    {m, [{:adopt_model, :claude}]} =
      Model.auth_outcome(m, {:signed_in, %{email: "a@b.c", profile: profile}}, :claude)

    assert last_notice(m) ==
             "signed in to Claude as a@b.c (claude_max, rate limit default_claude_max_20x, " <>
               "subscription active, extra usage off)"

    {m, [{:adopt_model, :claude}]} =
      Model.auth_outcome(m, {:signed_in, %{email: nil, profile: nil}}, :claude)

    assert last_notice(m) == "signed in to Claude"

    {m, []} = Model.auth_outcome(m, {:login_failed, :timeout}, :claude)
    assert last_notice(m) == "sign-in timed out"
  end

  test "Claude logout reports whether it signed out", %{m: m} do
    {m, []} = Model.effect_result(m, {:logout, :claude}, :ok)
    assert last_notice(m) == "signed out of Claude"

    {m, []} = Model.effect_result(m, {:logout, :claude}, {:error, :sign_out_failed})
    assert last_notice(m) == "could not sign out of Claude, try again"
  end

  test "adopting picks the first claude: model when the current one is unusable", %{m: m} do
    models = [%{spec: "claude:claude-opus-5-5", name: "Opus (Claude plan)"}]

    assert {_m, [{:set_model, "claude:claude-opus-5-5"}]} =
             Model.effect_result(%{m | model_name: "xai:grok"}, {:adopt_model, :claude}, models)
  end

  defp last_notice(m) do
    assert %{kind: :notice, text: text} = List.last(m.transcript.entries)
    text
  end

  defp press(m, code), do: Model.handle_key(m, %Key{code: code, kind: "press", modifiers: []})
end
