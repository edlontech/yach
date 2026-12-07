defmodule Yach.Tools.Panel do
  @moduledoc """
  Status boards the user watches above the input, shared by the whole team.

  The tool only forwards its arguments to the root session's server (the
  `ui_server` of every team member, the session's own server for a root),
  which applies them with `Yach.Panel` one call at a time, persists them and
  shows each active panel in a `"core"`/`"panel:<name>"` widget. Unlike
  `todo`, which targets the caller's own session, the target is the root so
  teammates share one board.
  """
  @behaviour Yach.Tool

  @default_wait 5_000

  @impl true
  def spec do
    field = %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "description" => "[a-z][a-z0-9_-]{0,31}"},
        "label" => %{"type" => "string", "description" => "Shown instead of the name"},
        "type" => %{
          "type" => "string",
          "enum" => ~w(text number status progress list gauge sparkline bar_chart table)
        },
        "unit" => %{"type" => "string", "description" => "Numbers only, e.g. % or ms"},
        "columns" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Tables only (required): 1 to 6 column headers"
        }
      },
      "required" => ["name", "type"]
    }

    call_properties = %{
      "tool" => %{
        "type" => "string",
        "description" =>
          "Tool name; not codemode, agents, panel, ask_user_question, todo or compact"
      },
      "arguments" => %{"type" => "object", "default" => %{}}
    }

    %Sycophant.Tool{
      name: "panel",
      description:
        "Panels are status boards the user watches above the input, shared by the whole " <>
          "team. Use one for work the user will follow for a while (a test loop, a " <>
          "migration, a review of many files). Keep active panels without a source current with set as you " <>
          "work; set replies with all current values. Use list after a resume or before " <>
          "relying on a board a teammate maintains. When a task deserves a board, define a " <>
          "structure (name, title, instruction saying what to keep in it, fields with types " <>
          "text, number, status (ok|warn|fail|pending), progress ({current, total}), list " <>
          "(strings), gauge (0-100 percent), sparkline (non-negative integers, oldest " <>
          "first, for trends), bar_chart ([{label, value}]) or table (rows of strings, one " <>
          "per declared column)) then activate it by name; structures are reusable across " <>
          "sessions. Inline types share one row; gauge, sparkline, bar_chart and table " <>
          "take rows of their own, so use them where the shape matters. Plugins bring " <>
          "structures named plugin/name; activate them like any other, but set fails on " <>
          "those only their plugin writes. A source refreshes the panel by running a tool " <>
          "with the user's approval (not required in yolo). It must return a JSON object " <>
          "of field values. Do not set sourced fields. " <>
          "Panel actions are run by the user; results never reach the model. " <>
          "Actions: define (name, title, instruction, fields, optional source and actions, scope: project (default, " <>
          "needs a trusted project) or global), activate (name), deactivate (name), set " <>
          "(name, values: object of field name to value, null clears a field), list.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{
            "type" => "string",
            "enum" => ~w(define activate deactivate set list)
          },
          "name" => %{
            "type" => "string",
            "description" => "Structure or panel name; plugin ones are plugin/name"
          },
          "title" => %{"type" => "string", "description" => "Shown as the panel's title"},
          "instruction" => %{
            "type" => "string",
            "description" => "What to keep in the panel; shown to every teammate"
          },
          "fields" => %{"type" => "array", "items" => field},
          "source" => %{
            "type" => "object",
            "description" => "Optional tool call that refreshes the panel's fields",
            "properties" =>
              Map.put(call_properties, "interval", %{
                "type" => "integer",
                "description" => "Seconds between runs",
                "default" => 30,
                "minimum" => 5,
                "maximum" => 3600
              }),
            "required" => ["tool"]
          },
          "actions" => %{
            "type" => "array",
            "description" => "Optional user-run tool calls with unique names",
            "maxItems" => 6,
            "items" => %{
              "type" => "object",
              "properties" =>
                Map.merge(call_properties, %{
                  "name" => %{"type" => "string", "pattern" => "^[a-z][a-z0-9_-]{0,31}$"},
                  "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 40}
                }),
              "required" => ["name", "label", "tool"]
            }
          },
          "scope" => %{"type" => "string", "enum" => ~w(project global), "default" => "project"},
          "values" => %{"type" => "object", "description" => "Field name to value"}
        },
        "required" => ["action"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(arguments, %{server: server} = context) do
    target = Map.get(context, :ui_server) || server
    by = Map.get(context, :handle) || "root"
    GenServer.call(target, {:panel, arguments, by}, wait(context))
  end

  defp wait(%{deadline_ms: deadline}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp wait(_context), do: @default_wait
end
