defmodule Yach.ToolsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Tool.Registry

  setup do
    on_exit(fn -> Yach.Tools.set_codemode(false) end)
    :ok
  end

  test "jobs is a built-in tool" do
    assert Yach.Tools.Jobs in Yach.Tools.builtins()
    assert {:ok, %{spec: %{name: "jobs"}}} = Registry.lookup("jobs")
  end

  test "strict tool schemas require every property, as OpenAI demands" do
    for module <- [Yach.Tools.MCP, Yach.Tools.Codemode | Yach.Tools.builtins()],
        spec = module.spec(),
        Map.get(spec, :strict, true) do
      %{"properties" => properties, "required" => required} = spec.parameters

      assert Enum.sort(Map.keys(properties)) == Enum.sort(required),
             "#{spec.name} is strict but has optional properties; set strict: false"
    end
  end

  test "codemode is off by default and the toggle registers and unregisters it" do
    refute Yach.Tools.codemode?()
    assert Registry.lookup("codemode") == :error
    refute Yach.Tools.Codemode in Yach.Tools.builtins()

    assert :ok = Yach.Tools.set_codemode(true)
    assert Yach.Tools.codemode?()
    assert {:ok, %{spec: %{name: "codemode"}}} = Registry.lookup("codemode")
    assert :ok = Yach.Tools.set_codemode(true)

    assert :ok = Yach.Tools.set_codemode(false)
    refute Yach.Tools.codemode?()
    assert Registry.lookup("codemode") == :error
  end

  test "/codemode toggles, sets, persists and reports the state" do
    Yach.SettingsHelper.put_settings([])
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)

    assert :ok = Session.command(id, "codemode", "")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: "codemode on"}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "codemode", result: :ok}}
    assert Yach.Tools.codemode?()
    assert Yach.Settings.get("tools.codemode") == true

    assert :ok = Session.command(id, "codemode", "off")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: "codemode off"}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "codemode", result: :ok}}
    refute Yach.Tools.codemode?()
    assert Yach.Settings.get("tools.codemode") == false

    assert :ok = Session.command(id, "codemode", "maybe")

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "codemode", result: {:error, error}}
    }

    assert Exception.message(error) =~ "on or off"
  end
end
