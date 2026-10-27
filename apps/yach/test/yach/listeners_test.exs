defmodule Yach.ListenersTest do
  use ExUnit.Case, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias Yach.Error.Plugin.CallbackFailed
  alias Yach.Listeners
  alias Yach.Plugin.Call

  defp ref(listener_id, event, node \\ :n1),
    do: %{plugin_id: "p", listener_id: listener_id, event: event, timeout: 100, node: node}

  setup do
    %{tasks: start_supervised!(Task.Supervisor)}
  end

  test "added/2 counts a listener on a new node as new" do
    old = [ref("a", "turn_finished"), ref("b", "model_changed")]
    new = [ref("a", "turn_finished"), ref("b", "model_changed", :n2), ref("c", "turn_finished")]

    assert Listeners.added(old, new) == [
             ref("b", "model_changed", :n2),
             ref("c", "turn_finished")
           ]
  end

  test "notify/5 calls only listeners of the event, as their plugin", %{tasks: tasks} do
    test = self()

    stub(Call, :listener, fn node, id, event, payload, context, timeout ->
      send(test, {:called, node, id, event, payload, context, timeout})
      :ok
    end)

    listeners = [ref("a", "turn_finished"), ref("b", "model_changed")]
    assert :ok = Listeners.notify(listeners, "turn_finished", %{"x" => 1}, %{cwd: "/"}, tasks)

    assert_receive {:called, :n1, "listener:a", "turn_finished", %{"x" => 1},
                    %{cwd: "/", source: "p"}, 100}

    refute_receive {:called, _, "listener:b", _, _, _, _}
  end

  test "a failing listener is logged and never raises", %{tasks: tasks} do
    test = self()

    stub(Call, :listener, fn _node, id, _event, _payload, _context, _timeout ->
      send(test, :called)
      {:error, %CallbackFailed{callback_id: id, code: "exception", message: "boom"}}
    end)

    log =
      capture_log(fn ->
        assert :ok =
                 Listeners.notify([ref("a", "turn_finished")], "turn_finished", %{}, %{}, tasks)

        assert_receive :called

        for pid <- Task.Supervisor.children(tasks) do
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        end
      end)

    assert log =~ "listener p/a failed on turn_finished"
  end
end
