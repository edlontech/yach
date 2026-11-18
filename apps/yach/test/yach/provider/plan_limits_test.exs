defmodule Yach.Provider.PlanLimitsTest do
  use ExUnit.Case, async: false

  alias Yach.Provider.PlanLimits

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  defp respond(headers) do
    client =
      Tesla.client([PlanLimits], fn env -> {:ok, %{env | status: 200, headers: headers}} end)

    {:ok, _env} = Tesla.get(client, "https://example.test/")
  end

  test "reads Claude utilization and ChatGPT used-percent as whole percents" do
    assert PlanLimits.parse([
             {"anthropic-ratelimit-unified-5h-utilization", "0.344"},
             {"anthropic-ratelimit-unified-7d-utilization", "0.12"}
           ]) == %{"5h" => 34, "7d" => 12}

    assert PlanLimits.parse([
             {"X-Codex-Primary-Used-Percent", "81"},
             {"x-codex-secondary-used-percent", "7.6"}
           ]) == %{"5h" => 81, "7d" => 8}

    assert PlanLimits.parse([{"x-codex-primary-used-percent", "n/a"}, {"other", "1"}]) == %{}
  end

  test "keeps the latest response's limits for take/0 and ignores responses without them" do
    respond([{"x-codex-primary-used-percent", "40"}])
    respond([{"content-type", "text/event-stream"}])

    assert PlanLimits.take() == %{"5h" => 40}
    assert PlanLimits.take() == nil
  end

  test "Yach.Provider attaches the limits to the assistant message" do
    Mimic.expect(Sycophant, :generate_text, fn model, _messages, _opts ->
      respond([{"anthropic-ratelimit-unified-7d-utilization", "0.5"}])

      {:ok,
       %Sycophant.Response{
         model: model,
         finish_reason: :stop,
         context: %Sycophant.Context{messages: [Sycophant.Message.assistant("ok")]}
       }}
    end)

    assert {:ok, %{metadata: %{"plan_limits" => %{"7d" => 50}}}} =
             Yach.Provider.request("fake:m", nil, [], fn _ -> :ok end, tools: [])

    assert PlanLimits.take() == nil
  end
end
