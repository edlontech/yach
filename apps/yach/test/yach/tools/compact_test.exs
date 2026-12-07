defmodule Yach.Tools.CompactTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Compact

  test "call forwards the summary to the session server and returns its reply" do
    server =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:compact_request, "older work"}} ->
            GenServer.reply(from, {:ok, "queued"})
        end
      end)

    deadline = System.monotonic_time(:millisecond) + 1_000
    context = %{server: server, deadline_ms: deadline}
    assert Compact.call(%{"summary" => "older work"}, context) == {:ok, "queued"}
  end

  test "an empty or missing summary is rejected without calling the server" do
    context = %{server: self()}
    assert {:error, _} = Compact.call(%{"summary" => ""}, context)
    assert {:error, _} = Compact.call(%{}, context)
    refute_received {:"$gen_call", _, _}
  end
end
