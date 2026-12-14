defmodule Yach.Permissions.ReviewerTest do
  use ExUnit.Case, async: false
  alias Yach.Permissions.Notes
  alias Yach.Permissions.Reviewer

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "falls back without requesting a verdict when user instructions exceed 128 KiB" do
    prompt = %{message: Sycophant.Message.user(String.duplicate("é", 32_768))}
    context = %{cwd: File.cwd!(), model: "fake:m", history: [prompt, prompt]}
    owner = self()

    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, _ ->
      send(owner, :requested)
      {:ok, Sycophant.Message.assistant(~s|{"outcome":"allow"}|)}
    end)

    assert {:error, :instructions_too_large} =
             Reviewer.review(%{tool: "bash", arguments: %{}}, context, 1_000)

    refute_received :requested
  end

  test "provider verdicts, read-only rounds, failures and timeout" do
    context = %{cwd: File.cwd!(), model: "fake:m", history: []}
    action = %{tool: "bash", arguments: %{"command" => "ls"}}

    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, opts ->
      assert [%{name: "read"}] = opts[:tools]
      {:ok, Sycophant.Message.assistant(~s|{"outcome":"allow"}|)}
    end)

    assert {:ok, %{outcome: :allow}} = Reviewer.review(action, context, 1_000)

    Mimic.stub(Yach.Provider, :request, fn _, _, messages, _, _ ->
      if length(messages) == 1 do
        {:ok,
         %Sycophant.Message{
           role: :assistant,
           tool_calls: [%Sycophant.ToolCall{id: "r", name: "bash", arguments: %{}}]
         }}
      else
        assert List.last(messages).content == "only read is available"
        {:ok, Sycophant.Message.assistant(~s|{"outcome":"deny"}|)}
      end
    end)

    assert {:ok, %{outcome: :deny}} = Reviewer.review(action, context, 1_000)
    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, _ -> {:error, :provider_down} end)
    assert {:error, :provider_down} = Reviewer.review(action, context, 1_000)
    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, _ -> Process.sleep(1_000) end)
    assert {:error, :timeout} = Reviewer.review(action, context, 5)
    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, _ -> exit(:review_crashed) end)
    assert {:error, {:exit, :review_crashed}} = Reviewer.review(action, context, 1_000)
  end

  @tag :tmp_dir
  test "read results reach the next request and repeated rounds stop", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a"), "read contents")
    call = %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "a"}}
    context = %{cwd: cwd, model: "fake:m", history: []}
    action = %{tool: "bash", arguments: %{}}

    Mimic.stub(Yach.Provider, :request, fn _, _, messages, _, _ ->
      if length(messages) == 1 do
        {:ok, %Sycophant.Message{role: :assistant, tool_calls: [call]}}
      else
        assert List.last(messages).content =~ "read contents"
        {:ok, Sycophant.Message.assistant(~s|{"outcome":"deny"}|)}
      end
    end)

    assert {:ok, %{outcome: :deny}} = Reviewer.review(action, context, 1_000)

    Mimic.stub(Yach.Provider, :request, fn _, _, _, _, _ ->
      {:ok, %Sycophant.Message{role: :assistant, tool_calls: [call]}}
    end)

    assert {:error, :too_many_rounds} = Reviewer.review(action, context, 1_000)
  end

  @tag :tmp_dir
  test "reading an image gives the reviewer its summary line", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "shot.png"), <<137, 80, 78, 71>>)
    call = %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "shot.png"}}
    context = %{cwd: cwd, model: "fake:m", history: []}

    Mimic.stub(Yach.Provider, :request, fn _, _, messages, _, _ ->
      if length(messages) == 1 do
        {:ok, %Sycophant.Message{role: :assistant, tool_calls: [call]}}
      else
        assert "[image image/png, 0 kB: " <> _ = List.last(messages).content
        {:ok, Sycophant.Message.assistant(~s|{"outcome":"deny"}|)}
      end
    end)

    assert {:ok, %{outcome: :deny}} =
             Reviewer.review(%{tool: "bash", arguments: %{}}, context, 1_000)
  end

  test "parses text parts from reasoning models after exactly four read rounds" do
    parts = [%Sycophant.Message.Content.Text{text: ~s|{"outcome":"allow"}|}]

    Mimic.stub(Yach.Provider, :request, fn _, _, messages, _, _ ->
      if length(messages) < 9 do
        {:ok,
         %Sycophant.Message{
           role: :assistant,
           tool_calls: [%Sycophant.ToolCall{id: "r", name: "bash", arguments: %{}}]
         }}
      else
        {:ok, %Sycophant.Message{role: :assistant, content: parts}}
      end
    end)

    assert {:ok, %{outcome: :allow}} =
             Reviewer.review(
               %{tool: "bash", arguments: %{}},
               %{cwd: File.cwd!(), model: "fake:m", history: []},
               1_000
             )
  end

  test "model selection and local catalog registration" do
    Yach.SettingsHelper.put_settings([{"defaults.reviewer_model", "override:m"}])
    assert Reviewer.model("session:m") == "override:m"
    Yach.Settings.reset("defaults.reviewer_model")
    Mimic.stub(Yach.Auth.ChatGPT, :status, fn -> {:signed_in, %{plan_usage?: true}} end)
    assert Reviewer.model("session:m") == "chatgpt:codex-auto-review"
    Mimic.stub(Yach.Auth.ChatGPT, :status, fn -> :signed_out end)
    assert Reviewer.model("session:m") == "session:m"
    assert {:ok, _} = LLMDB.model("openai:codex-auto-review")
    assert {:ok, _} = Sycophant.ModelResolver.resolve("openai:codex-auto-review")
    refute Enum.any?(Yach.Models.available(), &(&1.spec == "openai:codex-auto-review"))
  end

  test "custom reviewer policy replaces the shipped prompt" do
    path = Path.join([Application.fetch_env!(:yach, :plugins_home), ".yach", "auto_review.md"])
    File.write!(path, "custom risk policy")
    on_exit(fn -> File.rm!(path) end)

    Mimic.stub(Yach.Provider, :request, fn _, system, _, _, _ ->
      assert system == "custom risk policy"
      {:ok, Sycophant.Message.assistant(~s|{"outcome":"allow"}|)}
    end)

    assert {:ok, _} =
             Reviewer.review(
               %{tool: "bash", arguments: %{}},
               %{cwd: File.cwd!(), model: "fake:m", history: []},
               1_000
             )
  end

  @tag :tmp_dir
  test "project review notes are appended to the reviewer policy", %{tmp_dir: cwd} do
    :ok = Notes.append(cwd, "allowed bash `rm -rf _build`")
    on_exit(fn -> File.rm(Notes.path(cwd)) end)

    Mimic.stub(Yach.Provider, :request, fn _, system, _, _, _ ->
      assert system =~ "You are Yach's read-only permission reviewer"
      assert system =~ "## Project decisions"
      assert system =~ "allowed bash `rm -rf _build`"
      {:ok, Sycophant.Message.assistant(~s|{"outcome":"allow"}|)}
    end)

    assert {:ok, _} =
             Reviewer.review(
               %{tool: "bash", arguments: %{}},
               %{cwd: cwd, model: "fake:m", history: []},
               1_000
             )
  end

  test "parses strict and wrapped verdicts while rejecting unknown outcomes" do
    assert {:ok, %{outcome: :allow, risk_level: "low", rationale: rationale}} =
             Reviewer.parse_verdict(~s|{"outcome":"allow"}|)

    assert rationale != ""

    assert {:ok, %{outcome: :deny, risk_level: "high"}} =
             Reviewer.parse_verdict(~s|Decision: {"outcome":"deny","rationale":""} done|)

    assert {:error, :invalid_verdict} = Reviewer.parse_verdict(~s|{"outcome":"maybe"}|)
    assert {:error, :invalid_verdict} = Reviewer.parse_verdict("not JSON")
  end
end
