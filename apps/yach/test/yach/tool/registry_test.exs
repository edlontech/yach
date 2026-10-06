defmodule Yach.Tool.RegistryTest do
  use ExUnit.Case, async: false

  alias Yach.Tool.Registry

  test "registers built-in tools by their string names without duplicates" do
    start_supervised!({Registry, name: :test_registry, tools: []})
    assert :ok = Registry.register(Yach.Tools.Read, :test_registry)

    assert {:error, {:duplicate_name, "read"}} =
             Registry.register(Yach.Tools.Read, :test_registry)

    assert :ok = Registry.register(Yach.Tools.Bash, :test_registry)
    assert {:ok, Yach.Tools.Read} = Registry.lookup("read", :test_registry)
    assert :error = Registry.lookup("nope", :test_registry)

    assert Enum.sort(Registry.list(:test_registry)) ==
             Enum.sort([Yach.Tools.Read, Yach.Tools.Bash])
  end

  test "rejects duplicate names in startup tools" do
    Process.flag(:trap_exit, true)

    assert {:error, {:duplicate_name, "read"}} =
             Registry.start_link(
               name: :duplicate_test_registry,
               tools: [Yach.Tools.Read, Yach.Tools.Read]
             )
  end

  test "application registers bash at startup" do
    assert {:ok, Yach.Tools.Bash} = Registry.lookup("bash")
  end
end
