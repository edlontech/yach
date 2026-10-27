defmodule Yach.Session.RegistryTest do
  use ExUnit.Case, async: false

  alias Yach.Session.Registry

  test "whereis ignores a dead process the registry has not cleaned up yet" do
    partition = Process.whereis(Module.concat(Registry, "PIDPartition0"))
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Elixir.Registry.register(Registry, {:server, "stale"}, nil)
        send(parent, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered
    :ok = :sys.suspend(partition)

    try do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert Registry.whereis({:server, "stale"}) == nil
    after
      :sys.resume(partition)
    end
  end
end
