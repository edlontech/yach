defmodule Yach.Tool.RegistryScopedTest do
  use ExUnit.Case, async: false

  alias Yach.Tool.Entry
  alias Yach.Tool.Registry

  @reg :scoped_tool_registry

  setup do
    start_supervised!({Registry, name: @reg})
    :ok
  end

  defp await(fun, expected, tries \\ 50) do
    case fun.() do
      ^expected -> expected
      _ when tries > 0 -> Process.sleep(5) && await(fun, expected, tries - 1)
      other -> other
    end
  end

  defp entry(name) do
    %Entry{spec: %{name: name, description: "d", parameters: %{}}, dispatch: {Kernel, :+, []}}
  end

  test "scoped entries are visible only to sessions holding their scope" do
    assert :ok = Registry.register(entry("read"), @reg)
    assert :ok = Registry.register_scoped(entry("ptool"), "project:/a", "p1", @reg)

    assert {:ok, %Entry{spec: %{name: "ptool"}}} =
             Registry.lookup_visible("ptool", ["global", "project:/a"], @reg)

    assert :error = Registry.lookup_visible("ptool", ["global", "project:/b"], @reg)
    assert {:ok, _} = Registry.lookup_visible("read", ["global", "project:/b"], @reg)

    assert Enum.map(Registry.list_visible(["global", "project:/a"], @reg), & &1.spec.name) ==
             ["read", "ptool"]

    assert Enum.map(Registry.list_visible(["global"], @reg), & &1.spec.name) == ["read"]
    assert Registry.list(@reg) |> Enum.map(& &1.spec.name) == ["read"]
  end

  test "a scoped entry disappears with its owner and the same name is allowed per scope" do
    parent = self()

    owner =
      spawn(fn ->
        :ok = Registry.register_scoped(entry("t"), "global", "p1", @reg)
        send(parent, :registered)
        receive do: (:stop -> :ok)
      end)

    assert_receive :registered
    assert {:ok, _} = Registry.lookup_visible("t", ["global"], @reg)
    assert :ok = Registry.register_scoped(entry("t"), "project:/a", "p2", @reg)

    assert {:error, {:duplicate_name, "t"}} =
             Registry.register_scoped(entry("t"), "project:/a", "p2", @reg)

    send(owner, :stop)
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert :error = await(fn -> Registry.lookup_visible("t", ["global"], @reg) end, :error)
    assert {:ok, _} = Registry.lookup_visible("t", ["project:/a"], @reg)
  end

  test "register/2 validates the spec and accepts string keys" do
    bad = %Entry{spec: %{name: "x", parameters: %{}}, dispatch: {Kernel, :+, []}}
    assert {:error, {:invalid_spec, _}} = Registry.register(bad, @reg)
    assert {:error, {:invalid_spec, _}} = Registry.register_scoped(bad, "global", "p", @reg)

    nameless = %Entry{spec: %{"parameters" => %{}}, dispatch: {Kernel, :+, []}}
    assert {:error, {:invalid_spec, _}} = Registry.register(nameless, @reg)

    wire = %Entry{
      spec: %{"name" => "w", "description" => "d", "parameters" => %{}},
      dispatch: {Kernel, :+, []}
    }

    assert :ok = Registry.register_scoped(wire, "global", "p", @reg)
    assert {:ok, %Entry{spec: %{name: "w"}}} = Registry.lookup_visible("w", ["global"], @reg)
  end
end
