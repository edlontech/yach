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
end
