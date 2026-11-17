defmodule Yach.SDK.FixturePlugin do
  @moduledoc "A complete plugin used by the SDK tests and by host node tests."
  @behaviour Yach.Plugin

  @impl true
  def manifest do
    %{
      tools: [__MODULE__.Echo],
      commands: [__MODULE__.Cmd],
      hooks: [
        %{id: "policy", event: "before_tool_call", module: __MODULE__.Policy},
        %{id: "slow", event: "before_tool_call", module: __MODULE__.Slow, timeout: 100}
      ],
      listeners:
        Enum.map(
          Yach.Listener.events(),
          &%{id: "probe_" <> &1, event: &1, module: __MODULE__.Probe}
        ) ++
          [
            %{
              id: "slow_listener",
              event: "turn_finished",
              module: __MODULE__.SlowListener,
              timeout: 100
            }
          ],
      skills: ["test/support/skills"],
      settings: [
        %{key: "greeting", type: :string, default: "hello", doc: "what the fixture says"}
      ],
      panels: [
        %{
          name: "board",
          title: "Fixture board",
          writers: :both,
          fields: [%{name: "state", type: :status}]
        }
      ]
    }
  end

  defmodule Echo do
    @moduledoc false
    @behaviour Yach.Tool

    @impl true
    def spec do
      %{
        name: "fixture_echo",
        description: "echoes text",
        parameters: %{
          "type" => "object",
          "properties" => %{"text" => %{"type" => "string"}},
          "required" => ["text"]
        }
      }
    end

    @impl true
    def call(%{"text" => "raise"}, _ctx), do: raise("fixture boom")
    def call(%{"text" => "sleep"}, _ctx), do: Process.sleep(:infinity)

    def call(%{"text" => "context"}, ctx),
      do: {:ok, ctx |> Map.keys() |> Enum.sort() |> Enum.join(",")}

    def call(%{"text" => "image"}, _ctx),
      do: {:ok, "shot", [%{media_type: "image/png", data: "iVBORw0KGgo="}]}

    def call(%{"text" => "greeting"}, ctx), do: {:ok, ctx.settings["greeting"]}
    def call(%{"text" => text}, _ctx), do: {:ok, text}
  end

  defmodule Cmd do
    @moduledoc false
    @behaviour Yach.Command

    @impl true
    def name, do: "fixture_cmd"
    @impl true
    def description, do: "fixture command"
    @impl true
    def call("panel", ctx), do: Yach.UI.panel(ctx, "board", %{"state" => "ok"})
    def call(_args, _ctx), do: :ok
  end

  defmodule Slow do
    @moduledoc false
    @behaviour Yach.Hook

    @impl true
    def call(_event, _payload, _ctx), do: Process.sleep(:infinity)
  end

  defmodule Probe do
    @moduledoc """
    Reports every notification to the process registered as `:yach_listener_probe`
    on the host node, when the context names a session server.
    """
    @behaviour Yach.Listener

    @impl true
    def call(event, payload, %{server: server} = ctx) when is_pid(server) do
      if event == "session_started", do: Yach.UI.segment(ctx, "fixture", "fixture segment")
      send({:yach_listener_probe, node(server)}, {:yach_listener, event, payload, ctx[:source]})
      :ok
    end

    def call(_event, _payload, _ctx), do: :ok
  end

  defmodule SlowListener do
    @moduledoc false
    @behaviour Yach.Listener

    @impl true
    def call(_event, _payload, _ctx), do: Process.sleep(:infinity)
  end

  defmodule Policy do
    @moduledoc false
    @behaviour Yach.Hook

    @impl true
    def call("before_tool_call", %{"arguments" => %{"text" => "deny"}}, _ctx),
      do: {:deny, "fixture policy denies"}

    def call("before_tool_call", %{"arguments" => %{"text" => text} = arguments}, _ctx),
      do: {:continue, %{"arguments" => %{arguments | "text" => String.upcase(text)}}}

    def call(_event, _payload, _ctx), do: :ok
  end
end
