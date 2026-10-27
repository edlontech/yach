defmodule Yach.Permissions.ReviewerUsageTest do
  use Yach.DataCase

  alias Yach.Permissions.Reviewer
  alias Yach.Repo
  alias Yach.Store.UsageRecord

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "a review records a review row" do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      verdict = Sycophant.Message.assistant(~s|{"outcome":"allow"}|)

      {:ok,
       %Sycophant.Response{
         model: model,
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 5, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [verdict]}
       }}
    end)

    cwd = File.cwd!()
    context = %{cwd: cwd, model: "fake:m", history: [], session_id: "s1"}
    action = %{tool: "bash", arguments: %{"command" => "ls"}}

    assert {:ok, %{outcome: :allow}} = Reviewer.review(action, context, 1_000)

    assert [%{kind: "review", session_id: "s1", cwd: ^cwd, model: "fake:m"}] =
             Repo.all(UsageRecord)
  end
end
