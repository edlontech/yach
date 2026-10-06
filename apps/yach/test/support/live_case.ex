defmodule Yach.LiveCase do
  @moduledoc "Sandboxed session tests that collect events until a turn finishes."
  use ExUnit.CaseTemplate

  using do
    quote do
      use Yach.DataCase
      import Yach.LiveCase, only: [run_turn: 2, run_turn: 3]
    end
  end

  @spec run_turn(String.t(), String.t(), non_neg_integer()) :: [Yach.Event.t()]
  def run_turn(session_id, prompt, timeout \\ 60_000) do
    :ok = Yach.Session.subscribe(session_id)

    try do
      :ok = Yach.Session.prompt(session_id, prompt)
      collect(session_id, System.monotonic_time(:millisecond) + timeout, [])
    after
      :ok = Yach.Session.unsubscribe(session_id)
    end
  end

  defp collect(id, deadline, collected) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      %Yach.Event{session_id: ^id, type: :turn_finished} = event ->
        Enum.reverse([event | collected])

      %Yach.Event{session_id: ^id} = event ->
        collect(id, deadline, [event | collected])
    after
      remaining -> raise "timed out waiting for session #{id} to finish"
    end
  end
end
