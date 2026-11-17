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
             "skills" => ["test/support/skills"],
             "agents" => [],
             "settings" => [
               %{
                 "key" => "greeting",
                 "type" => "string",
                 "default" => "hello",
                 "doc" => "what the fixture says"
               }
             ],
             "panels" => [
               %{
                 "name" => "board",
                 "title" => "Fixture board",
                 "instruction" => "",
                 "writers" => "both",
                 "fields" => [%{"name" => "state", "type" => "status"}]
               }
             ]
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

  test "exports agent directories, and every key even from an empty manifest" do
    assert {:ok, wire, %{}} = export(%{agents: ["agents"]})
    assert wire["agents"] == ["agents"]

    assert {:ok, empty, %{}} = export(%{})
    assert Map.keys(empty) == ~w(agents commands hooks listeners panels settings skills tools)
    assert Enum.all?(Map.values(empty), &(&1 == []))

    assert {:error, ["manifest agents must be a list"]} = export(%{agents: "agents"})
    assert {:error, ["manifest agents must be strings"]} = export(%{agents: [1]})
  end

  test "rejects duplicate hook ids, unknown events and unknown keys" do
    hook = %{id: "a", event: "before_tool_call", module: FixturePlugin.Policy}
    assert {:error, ["duplicate hook id"]} = export(%{hooks: [hook, hook]})
    assert {:error, ["hook a has unknown event " <> _]} = export(%{hooks: [%{hook | event: "x"}]})
    assert {:error, ["manifest has unknown keys " <> _]} = export(%{renderers: []})
    assert {:error, ["hook a timeout" <> _]} = export(%{hooks: [Map.put(hook, :timeout, 0)]})
  end

  test "exports settings with their type and default, and rejects malformed ones" do
    mode = %{key: "mode", type: {:enum, ["fast", "slow"]}, default: "fast", doc: "speed"}
    token = %{key: "token", type: :secret, doc: "API token"}

    assert {:ok, %{"settings" => [exported, secret]}, %{}} = export(%{settings: [mode, token]})

    assert exported ==
             %{
               "key" => "mode",
               "type" => %{"enum" => ["fast", "slow"]},
               "default" => "fast",
               "doc" => "speed"
             }

    assert secret == %{
             "key" => "token",
             "type" => "secret",
             "default" => nil,
             "doc" => "API token"
           }

    assert {:error, ["duplicate setting key"]} = export(%{settings: [mode, mode]})

    assert {:error, ["setting mode has unknown type" <> _]} =
             export(%{settings: [%{mode | type: :color}]})

    assert {:error, ["setting Mode key" <> _]} = export(%{settings: [%{mode | key: "Mode"}]})
    assert {:error, ["setting mode default" <> _]} = export(%{settings: [%{mode | default: [1]}]})

    assert {:error, ["setting token is a secret" <> _]} =
             export(%{settings: [Map.put(token, :default, "x")]})
  end

  test "exports panels with string keys and writers, and rejects malformed ones" do
    panel = %{
      name: "build",
      title: "Build",
      fields: [%{name: "state", type: :status}, %{name: "took", type: :number, unit: "s"}]
    }

    assert {:ok, %{"panels" => [exported]}, %{}} = export(%{panels: [panel]})

    assert exported == %{
             "name" => "build",
             "title" => "Build",
             "instruction" => "",
             "writers" => "plugin",
             "fields" => [
               %{"name" => "state", "type" => "status"},
               %{"name" => "took", "type" => "number", "unit" => "s"}
             ]
           }

    assert {:ok, %{"panels" => [%{"writers" => "both"}]}, %{}} =
             export(%{panels: [Map.put(panel, :writers, :both)]})

    assert {:error, ["duplicate panel name"]} = export(%{panels: [panel, panel]})

    assert {:error, ["panel build writers" <> _]} =
             export(%{panels: [Map.put(panel, :writers, :anyone)]})

    assert {:error, ["panel build has unknown keys " <> _]} =
             export(%{panels: [Map.put(panel, :color, :red)]})

    assert {:error, ["panel build field has unknown keys " <> _]} =
             export(%{panels: [%{panel | fields: [%{name: "x", type: :text, size: 1}]}]})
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

  defmodule AtomParams do
    def spec, do: %{name: "t", description: "d", parameters: %{type: "object"}}
    def call(_arguments, _context), do: {:ok, ""}
  end

  defmodule SpacedCommand do
    def name, do: "two words"
    def description, do: "d"
    def call(_args, _context), do: :ok
  end

  test "rejects tool parameters that are not JSON data and unroutable command names" do
    assert {:error, ["tool t parameters must be JSON data with string keys"]} =
             export(%{tools: [AtomParams]})

    assert {:error, ["command name \"two words\" must be one word" <> _]} =
             export(%{commands: [SpacedCommand]})
  end

  test "results round-trip through encode and decode" do
    image = %{media_type: "image/png", data: "QUJD"}

    for value <- [:ok, {:ok, "s"}, {:ok, "s", [image]}, {:continue, %{"a" => 1}}, {:deny, "no"}] do
      assert value |> Wire.encode_result() |> Wire.decode_result() == value
    end

    assert Wire.encode_result({:ok, "s", [Map.put(image, :extra, self())]}) ==
             %{"ok" => "s", "images" => [%{"media_type" => "image/png", "data" => "QUJD"}]}

    assert %{"error" => %{"code" => "bad_return"}} =
             Wire.encode_result({:ok, "s", [image, %{media_type: "image/png"}]})

    assert {:error, %{code: "invalid_result"}} =
             Wire.decode_result(%{"ok" => "s", "images" => [%{"data" => "QUJD"}]})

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
