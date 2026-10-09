defmodule Yach.Commands.PluginsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    %{id: id}
  end

  test "/plugins lists each declared plugin with its scope and status", %{id: id} do
    Mimic.stub(Yach.Plugins, :list, fn _cwd ->
      [
        %{id: "p", scope: :global, status: :needs_install, reason: nil},
        %{id: "q", scope: :project, status: :failed, reason: "boom"}
      ]
    end)

    assert notified(id, "") == "p (global): needs_install\nq (project): failed: boom"
  end

  test "/plugins with nothing declared says so", %{id: id} do
    assert notified(id, "") == "no plugins declared"
  end

  test "/plugins restart reports an unknown plugin", %{id: id} do
    assert notified(id, "restart nope") == "restart nope failed: :unknown_plugin"
  end

  test "an unknown subcommand returns the usage" do
    assert {:error, "usage: " <> _} = Yach.Commands.Plugins.call("bogus", %{cwd: File.cwd!()})
  end

  defp notified(id, args) do
    assert :ok = Session.command(id, "plugins", args)
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: text}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "plugins", result: :ok}}
    text
  end
end
