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

  test "scoped entries are listed only under their scope and plugin" do
    assert :ok = Registry.register(entry("read"), @reg)
    assert :ok = Registry.register_scoped(entry("ptool"), "project:/a", "p1", @reg)

    assert [%Entry{spec: %{name: "ptool"}}] = Registry.list_owned("project:/a", "p1", @reg)
    assert Registry.list_owned("project:/b", "p1", @reg) == []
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
    assert [_] = Registry.list_owned("global", "p1", @reg)
    assert :ok = Registry.register_scoped(entry("t"), "project:/a", "p2", @reg)

    assert {:error, {:duplicate_name, "t"}} =
             Registry.register_scoped(entry("t"), "project:/a", "p2", @reg)

    send(owner, :stop)
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert [] = await(fn -> Registry.list_owned("global", "p1", @reg) end, [])
    assert [_] = Registry.list_owned("project:/a", "p2", @reg)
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
    assert [%Entry{spec: %{name: "w"}}] = Registry.list_owned("global", "p", @reg)
  end
end
