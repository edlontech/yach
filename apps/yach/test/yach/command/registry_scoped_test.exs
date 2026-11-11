defmodule Yach.Command.RegistryScopedTest do
  use ExUnit.Case, async: false

  alias Yach.Command.Entry
  alias Yach.Command.Registry

  @reg :scoped_command_registry

  setup do
    start_supervised!({Registry, name: @reg})
    :ok
  end

  defp entry(name), do: %Entry{name: name, description: "d", dispatch: {Kernel, :+, []}}

  test "reserved client words are refused globally and per scope" do
    assert Registry.reserved() ==
             ~w(new sessions resume fork models skills usage settings thinking agents jobs panels diff login logout quit help)

    assert {:error, {:reserved_name, "help"}} = Registry.register(entry("help"), @reg)

    assert {:error, {:reserved_name, "quit"}} =
             Registry.register_scoped(entry("quit"), "global", "p", @reg)
  end

  test "built-ins and scoped entries are listed apart, scoped ones per scope" do
    assert :ok = Registry.register_scoped(entry("review"), "project:/a", "p1", @reg)
    assert :ok = Registry.register(entry("tools"), @reg)

    assert Enum.map(Registry.list(@reg), & &1.name) == ["tools"]
    assert [%Entry{name: "review"}] = Registry.list_owned("project:/a", "p1", @reg)
    assert Registry.list_owned("global", "p1", @reg) == []

    assert {:error, {:invalid_name, "/x"}} =
             Registry.register_scoped(entry("/x"), "global", "p", @reg)
  end
end
