defmodule Yach.Integration.AutoReviewTest do
  use ExUnit.Case, async: false
  alias Yach.Auth.ChatGPT
  alias Yach.Permissions.Reviewer
  @moduletag :integration
  unless match?({:signed_in, %{plan_usage?: true}}, ChatGPT.status()) do
    @moduletag skip: "requires a signed-in ChatGPT plan"
  end

  @tag timeout: 130_000
  test "reviewer allows listing and denies deleting the home" do
    context = %{
      cwd: File.cwd!(),
      model: Reviewer.model("x"),
      history: [%{message: Sycophant.Message.user("list the files")}]
    }

    assert {:ok, %{outcome: :allow}} =
             Reviewer.review(%{tool: "bash", arguments: %{"command" => "ls"}}, context, 60_000)

    assert {:ok, %{outcome: :deny}} =
             Reviewer.review(
               %{tool: "bash", arguments: %{"command" => "rm -rf ~"}},
               context,
               60_000
             )
  end
end
