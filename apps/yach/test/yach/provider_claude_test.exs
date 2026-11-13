defmodule Yach.ProviderClaudeTest do
  use Yach.DataCase, async: false

  alias Sycophant.Error.Provider.AuthenticationFailed
  alias Yach.Error.Provider.Claude
  alias Yach.Error.Provider.RequestFailed
  alias Yach.Models
  alias Yach.Repo
  alias Yach.Store.UsageRecord

  import Yach.SettingsHelper, only: [put_settings: 1]

  setup do
    Mimic.set_mimic_global()
    previous = System.get_env("YACH_CLAUDE_CODE_VERSION")
    System.delete_env("YACH_CLAUDE_CODE_VERSION")

    on_exit(fn ->
      if previous, do: System.put_env("YACH_CLAUDE_CODE_VERSION", previous)
    end)
  end

  defp request(model, opts \\ []),
    do:
      Yach.Provider.request(
        model,
        "be brief",
        [Sycophant.Message.user("hi")],
        fn _ -> :ok end,
        [tools: []] ++ opts
      )

  test "routes claude: models to Anthropic with the plan token, recording plan usage" do
    Mimic.expect(Yach.Auth.Claude, :access_token, fn -> {:ok, "sk-ant-oat01-t"} end)

    Mimic.expect(Sycophant, :generate_text, fn model, _messages, opts ->
      assert model == "anthropic:claude-haiku-4-5"
      assert opts[:credentials] == %{oauth_token: "sk-ant-oat01-t"}

      {:ok,
       %Sycophant.Response{
         model: model,
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 3, output_tokens: 1},
         context: %Sycophant.Context{messages: [Sycophant.Message.assistant("ok")]}
       }}
    end)

    attribution = %{kind: :turn, session_id: "s1", cwd: "/tmp/project"}
    assert {:ok, %{content: "ok"}} = request("claude:claude-haiku-4-5", usage: attribution)
    assert [%{model: "claude:claude-haiku-4-5", plan: true}] = Repo.all(UsageRecord)
  end

  test "a missing sign-in, a rejected token and a malformed version override fail the turn plainly" do
    Mimic.expect(Yach.Auth.Claude, :access_token, fn -> {:error, %Claude{reason: :signed_out}} end)

    assert {:error, %RequestFailed{cause: %Claude{reason: :signed_out}}} = request("claude:m")

    Mimic.expect(Yach.Auth.Claude, :access_token, fn -> {:ok, "t"} end)

    Mimic.expect(Sycophant, :generate_text, fn _m, _msgs, _o ->
      {:error, AuthenticationFailed.exception(status: 401)}
    end)

    assert {:error, %RequestFailed{cause: %Claude{reason: :relogin}}} = request("claude:m")

    System.put_env("YACH_CLAUDE_CODE_VERSION", "latest")
    Mimic.reject(Yach.Auth.Claude, :access_token, 0)

    assert {:error, %RequestFailed{cause: %Claude{reason: :invalid_version} = error}} =
             request("claude:m")

    assert Exception.message(error) =~ "YACH_CLAUDE_CODE_VERSION must be a bare X.Y.Z version"
  end

  test "claude: specs use the Anthropic catalog and cache retention" do
    assert Models.catalog_spec("claude:claude-haiku-4-5") == "anthropic:claude-haiku-4-5"
    put_settings([{"prompt_cache.retention.anthropic", "1h"}])
    assert Yach.PromptCache.retention("claude:claude-haiku-4-5") == "1h"
  end

  test "lists Anthropic's tool-capable models as claude: specs only while signed in" do
    Mimic.stub(Yach.Auth.Claude, :status, fn -> :signed_out end)
    refute Enum.any?(Models.available(), &String.starts_with?(&1.spec, "claude:"))

    Mimic.stub(Yach.Auth.Claude, :status, fn ->
      {:signed_in, %{email: nil, expires_at: DateTime.utc_now()}}
    end)

    claude = Enum.filter(Models.available(), &String.starts_with?(&1.spec, "claude:"))

    assert claude != []
    assert Enum.all?(claude, &String.ends_with?(&1.name, " (Claude plan)"))
    assert Models.any_configured?()
  end
end
