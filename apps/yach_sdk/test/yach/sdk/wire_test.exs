defmodule Yach.SDK.WireTest do
  use ExUnit.Case, async: true

  alias Yach.SDK.FixturePlugin
  alias Yach.SDK.Wire

  test "exports the fixture manifest as string-keyed data with callback ids" do
    assert {:ok, wire, callbacks} = Wire.export_manifest(FixturePlugin)

    assert wire == %{
             "tools" => [
               %{
                 "name" => "fixture_echo",
                 "description" => "echoes text",
                 "parameters" => FixturePlugin.Echo.spec().parameters,
                 "strict" => false
               }
             ],
             "commands" => [%{"name" => "fixture_cmd", "description" => "fixture command"}],
             "hooks" => [
               %{"id" => "policy", "event" => "before_tool_call", "timeout" => 5000},
               %{"id" => "slow", "event" => "before_tool_call", "timeout" => 100}
             ],
             "listeners" => [
               %{
                 "id" => "probe_session_started",
                 "event" => "session_started",
                 "timeout" => 5000
               },
               %{"id" => "probe_turn_finished", "event" => "turn_finished", "timeout" => 5000},
               %{"id" => "probe_model_changed", "event" => "model_changed", "timeout" => 5000},
               %{
                 "id" => "probe_tool_call_finished",
                 "event" => "tool_call_finished",
                 "timeout" => 5000
               },
               %{"id" => "slow_listener", "event" => "turn_finished", "timeout" => 100}
             ],
             "skills" => ["test/support/skills"]
           }

    assert callbacks == %{
             "tool:fixture_echo" => FixturePlugin.Echo,
             "command:fixture_cmd" => FixturePlugin.Cmd,
             "hook:policy" => FixturePlugin.Policy,
             "hook:slow" => FixturePlugin.Slow,
             "listener:probe_session_started" => FixturePlugin.Probe,
             "listener:probe_turn_finished" => FixturePlugin.Probe,
             "listener:probe_model_changed" => FixturePlugin.Probe,
             "listener:probe_tool_call_finished" => FixturePlugin.Probe,
             "listener:slow_listener" => FixturePlugin.SlowListener
           }
  end

  defmodule Bad do
    def manifest, do: Process.get(:manifest)
  end

  defp export(manifest) do
    Process.put(:manifest, manifest)
    Wire.export_manifest(Bad)
  end

  test "exports optional agent directories and validates their wire shape" do
    assert {:ok, wire, %{}} = export(%{agents: ["agents"]})
    assert wire["agents"] == ["agents"]
    assert Wire.validate_manifest(wire) == {:ok, wire}

    assert {:error, ["manifest agents must be a list"]} = export(%{agents: "agents"})
    assert {:error, ["manifest agents must be strings"]} = export(%{agents: [1]})
    assert {:error, [_]} = Wire.validate_manifest(Map.put(wire, "agents", "agents"))
    assert {:error, [_]} = Wire.validate_manifest(Map.put(wire, "agents", [1]))
    assert {:error, [_]} = Wire.validate_manifest(Map.put(wire, "agents", nil))
  end

  test "rejects duplicate hook ids, unknown events and unknown keys" do
    hook = %{id: "a", event: "before_tool_call", module: FixturePlugin.Policy}
    assert {:error, ["duplicate hook id"]} = export(%{hooks: [hook, hook]})
    assert {:error, ["hook a has unknown event " <> _]} = export(%{hooks: [%{hook | event: "x"}]})
    assert {:error, ["manifest has unknown keys " <> _]} = export(%{renderers: []})
    assert {:error, ["hook a timeout" <> _]} = export(%{hooks: [Map.put(hook, :timeout, 0)]})
  end

  test "rejects duplicate listener ids, unknown events, non-modules and unknown keys" do
    listener = %{id: "l", event: "turn_finished", module: FixturePlugin.Probe}
    assert {:error, ["duplicate listener id"]} = export(%{listeners: [listener, listener]})

    assert {:error, ["listener l has unknown event " <> _]} =
             export(%{listeners: [%{listener | event: "before_tool_call"}]})

    assert {:error, ["listener l String is not a module" <> _]} =
             export(%{listeners: [%{listener | module: String}]})

    assert {:error, ["listener l has unknown keys " <> _]} =
             export(%{listeners: [Map.put(listener, :priority, 1)]})
  end

  defmodule AtomName do
    def name, do: :atom
    def description, do: "d"
  end

  test "rejects entries that are not modules and command fields that are not strings" do
    assert {:error, ["tool :nope is not a module" <> _]} = export(%{tools: [:nope]})
    assert {:error, ["command nil is not a module" <> _]} = export(%{commands: [nil]})
    assert {:error, ["command " <> _]} = export(%{commands: [AtomName]})

    assert {:error, ["hook a String is not a module" <> _]} =
             export(%{hooks: [%{id: "a", event: "before_tool_call", module: String}]})
  end

  test "hook events are listed in the design's order with their mutable fields" do
    assert Yach.Hook.events() == ["before_tool_call", "before_model_request", "before_compact"]
    assert Yach.Hook.mutable_fields("before_model_request") == ["system_prompt", "context"]
    assert Yach.Hook.mutable_fields("before_compact") == ["summary", "instructions"]
  end

  test "validate_manifest/1 accepts the exported shape and rejects atoms and closures" do
    {:ok, wire, _} = Wire.export_manifest(FixturePlugin)
    assert Wire.validate_manifest(wire) == {:ok, wire}

    assert {:error, [_ | _]} =
             Wire.validate_manifest(put_in(wire, ["hooks"], [%{"id" => :policy}]))

    assert {:error, [_ | _]} = Wire.validate_manifest(Map.put(wire, "extra", 1))
    assert {:error, [_ | _]} = Wire.validate_manifest(put_in(wire, ["skills"], [fn -> 1 end]))
    assert {:error, [_ | _]} = Wire.validate_manifest("nope")
  end

  test "validate_manifest/1 rejects missing manifest keys and entry fields" do
    {:ok, wire, _} = Wire.export_manifest(FixturePlugin)

    for key <- ["tools", "commands", "hooks", "listeners", "skills"] do
      assert {:error, ["manifest #{key} is missing"]} ==
               Wire.validate_manifest(Map.delete(wire, key))
    end

    [tool] = wire["tools"]
    [hook | hooks] = wire["hooks"]

    assert {:error, ["entry strict must be boolean"]} =
             Wire.validate_manifest(%{wire | "tools" => [Map.delete(tool, "strict")]})

    assert {:error, ["entry timeout must be integer"]} =
             Wire.validate_manifest(%{wire | "hooks" => [Map.delete(hook, "timeout") | hooks]})

    [listener | listeners] = wire["listeners"]

    assert {:error, ["unknown listener event"]} =
             Wire.validate_manifest(%{
               wire
               | "listeners" => [%{listener | "event" => "before_tool_call"} | listeners]
             })
  end

  test "results round-trip through encode and decode" do
    for value <- [:ok, {:ok, "s"}, {:continue, %{"a" => 1}}, {:deny, "no"}] do
      assert value |> Wire.encode_result() |> Wire.decode_result() == value
    end

    assert Wire.encode_result({:error, %RuntimeError{message: "x"}}) ==
             %{"error" => %{"code" => "exception", "message" => "x"}}

    assert Wire.encode_result({:error, %Yach.Error.Tool.Failed{name: "t", reason: "r"}}) ==
             %{"error" => %{"code" => "tool", "message" => ~s(Tool t failed: "r")}}

    assert {:error, %{code: "bad_return"}} = Wire.decode_result(Wire.encode_result(:whatever))
    assert {:error, %{code: "bad_return"}} = Wire.decode_result(Wire.encode_result({:ok, :atom}))
    assert {:error, %{code: "invalid_result"}} = Wire.decode_result(%{"nope" => 1})
    assert {:error, %{code: "invalid_result"}} = Wire.decode_result(%{"ok" => :atom})
    assert {:error, %{code: "bad_return"}} = Wire.decode_result(Wire.encode_result({:ok, %{}}))
    assert {:error, %{code: "invalid_result"}} = Wire.decode_result(%{"ok" => %{}})
  end
end
