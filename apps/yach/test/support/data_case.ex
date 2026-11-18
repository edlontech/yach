defmodule Yach.DataCase do
  @moduledoc "SQL sandbox setup for tests that exercise persistent sessions."
  use ExUnit.CaseTemplate
  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import Yach.DataCase
    end
  end

  @settle_timeout 2_000
  @settle_interval 20
  @settle_checks 3

  setup _tags do
    owner = Sandbox.start_owner!(Yach.Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  @doc """
  Waits until the team, the session and its parent session are idle with empty
  mailboxes.

  All three run under the application supervisor, so a teammate result or a
  queued notice they have not handled yet is written after the test, when the
  sandbox connection belongs to nobody and the write crashes. Call this at the
  end of a test that leaves such a message in flight.
  """
  def settle_session(session_id) do
    {:ok, session} = Yach.Store.fetch_session(session_id)

    session_ids = Enum.reject([session.id, session.parent_session_id], &is_nil/1)
    keys = [{:team, session.team_id} | Enum.map(session_ids, &{:server, &1})]

    settle(keys, session_ids, System.monotonic_time(:millisecond) + @settle_timeout)
  end

  defp settle(keys, session_ids, deadline, quiet \\ 0) do
    Enum.each(keys, &drain/1)
    Process.sleep(@settle_interval)

    cond do
      System.monotonic_time(:millisecond) > deadline -> :ok
      not settled?(keys, session_ids) -> settle(keys, session_ids, deadline, 0)
      quiet == @settle_checks -> :ok
      true -> settle(keys, session_ids, deadline, quiet + 1)
    end
  end

  defp settled?(keys, session_ids) do
    Enum.all?(session_ids, &idle?/1) and Enum.all?(session_ids, &no_tasks?/1) and
      Enum.all?(keys, &empty_mailbox?/1)
  end

  defp no_tasks?(id) do
    case Yach.Session.Registry.whereis({:tasks, id}) do
      nil -> true
      pid -> Task.Supervisor.children(pid) == []
    end
  end

  defp drain(key) do
    case Yach.Session.Registry.whereis(key) do
      nil -> :ok
      pid -> :sys.get_state(pid)
    end
  end

  defp empty_mailbox?(key) do
    case Yach.Session.Registry.whereis(key) do
      nil -> true
      pid -> match?({:message_queue_len, 0}, Process.info(pid, :message_queue_len))
    end
  end

  defp idle?(id) do
    match?(:idle, Yach.Session.status(id))
  catch
    :exit, _ -> true
  end
end
