defmodule Yach.Command.RegistryTest do
  use ExUnit.Case, async: false

  alias Yach.Command.Entry
  alias Yach.Command.Registry

  defmodule Echo do
    @behaviour Yach.Command
    def name, do: "echo"
    def description, do: "echoes"
    def call(_args, _ctx), do: :ok
  end

  defmodule Noop do
    @behaviour Yach.Command
    def name, do: "noop"
    def description, do: "does nothing"
    def call(_args, _ctx), do: :ok
  end

  setup do
    start_supervised!({Registry, name: :test_command_registry})
    :ok
  end

  test "registers entries by their string names without duplicates" do
    echo = Entry.from_module(Echo)
    noop = Entry.from_module(Noop)

    assert :ok = Registry.register(echo, :test_command_registry)
    assert {:error, {:duplicate_name, "echo"}} = Registry.register(echo, :test_command_registry)
    assert :ok = Registry.register(noop, :test_command_registry)

    assert {:ok, ^echo} = Registry.lookup("echo", :test_command_registry)
    assert :error = Registry.lookup("nope", :test_command_registry)
    assert Enum.sort(Registry.list(:test_command_registry)) == Enum.sort([echo, noop])
  end

  test "rejects names the TUI could never route to" do
    for name <- ["", "/tools", "my tool", "tools\n", "a/b"] do
      entry = %Entry{name: name, description: "bad", dispatch: {Echo, :call, []}}
      assert {:error, {:invalid_name, ^name}} = Registry.register(entry, :test_command_registry)
    end
  end

  test "reserved client words are refused" do
    assert Registry.reserved() ==
             ~w(new sessions resume fork models skills usage settings thinking agents agents-view jobs panels diff login logout quit help)

    entry = %Entry{name: "help", description: "d", dispatch: {Echo, :call, []}}
    assert {:error, {:reserved_name, "help"}} = Registry.register(entry, :test_command_registry)
  end

  test "the application starts a global command registry" do
    assert is_pid(Process.whereis(Registry))
  end

  test "entries vanish when the registering process exits" do
    entry = Entry.from_module(Echo)
    parent = self()

    owner =
      spawn(fn ->
        :ok = Registry.register(entry, :test_command_registry)
        send(parent, :registered)
        receive do: (:stop -> :ok)
      end)

    assert_receive :registered
    assert {:ok, ^entry} = Registry.lookup("echo", :test_command_registry)

    ref = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}

    assert eventually(fn -> Registry.lookup("echo", :test_command_registry) == :error end)
    assert Registry.list(:test_command_registry) == []
  end

  defp eventually(check, attempts \\ 50) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(check, attempts - 1)
    end
  end
end
