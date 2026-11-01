defmodule Yach.DistributionTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Yach.Distribution

  test "node names are built from integers only" do
    assert Distribution.node_name(7) == :"yach_plugin_7@127.0.0.1"
    assert Distribution.build_node_name(3) == :"yach_build_3@127.0.0.1"
  end

  test "starts loopback distribution and a lean peer that cannot see the host code",
       %{tmp_dir: home} do
    assert :ok = Distribution.ensure_started()
    assert Node.alive?()
    assert :ok = Distribution.ensure_started()

    assert {:ok, peer, node} =
             Distribution.start_peer(Distribution.build_node_name(999), [], home: home)

    assert :erpc.call(node, :erlang, :system_info, [:schedulers]) == 1
    assert :erpc.call(node, :code, :lib_dir, [:yach]) == {:error, :bad_name}
    assert :erpc.call(node, :erlang, :get_cookie, []) == Node.get_cookie()

    assert :ok = Distribution.stop_peer(peer)
    assert Node.ping(node) == :pang
  end

  test "neither the host nor its peers register with epmd, and peers cannot reach each other",
       %{tmp_dir: home} do
    assert :ok = Distribution.ensure_started()
    {:ok, peer_a, a} = Distribution.start_peer(Distribution.build_node_name(997), [], home: home)
    {:ok, peer_b, b} = Distribution.start_peer(Distribution.build_node_name(998), [], home: home)
    on_exit(fn -> Enum.each([peer_a, peer_b], &Distribution.stop_peer/1) end)

    ours = Enum.map([node(), a, b], &short_name/1)

    case :erl_epmd.names(~c"127.0.0.1") do
      {:ok, names} -> refute Enum.any?(names, fn {name, _port} -> name in ours end)
      {:error, _no_epmd} -> :ok
    end

    assert :erpc.call(a, :erlang, :nodes, [:connected]) == [node()]
    assert :erpc.call(a, :net_adm, :ping, [b]) == :pang
  end

  defp short_name(node), do: node |> Atom.to_charlist() |> Enum.take_while(&(&1 != ?@))
end
