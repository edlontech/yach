defmodule Yach.Tools.PanelTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Panel

  defp reply(result) do
    receive do
      {:"$gen_call", from, message} ->
        GenServer.reply(from, result)
        message
    after
      500 -> flunk("no call received")
    end
  end

  test "forwards to ui_server with the handle when present" do
    other = spawn(fn -> :ok end)
    context = %{ui_server: self(), server: other, handle: "reviewer", tool_call_id: "c1"}
    args = %{"action" => "set", "name" => "board", "values" => %{"x" => "y"}}

    task = Task.async(fn -> Panel.call(args, context) end)
    assert {:panel, ^args, "reviewer"} = reply({:ok, "done"})
    assert {:ok, "done"} = Task.await(task)
  end

  test "falls back to server and root without ui_server or handle" do
    context = %{server: self(), tool_call_id: "c1"}
    task = Task.async(fn -> Panel.call(%{"action" => "list"}, context) end)
    assert {:panel, %{"action" => "list"}, "root"} = reply({:ok, "no active panels"})
    assert {:ok, "no active panels"} = Task.await(task)
  end

  test "the spec names the five actions and the field types" do
    %Sycophant.Tool{name: "panel", parameters: params, strict: false} = Panel.spec()
    assert params["properties"]["action"]["enum"] == ~w(define activate deactivate set list)

    assert params["properties"]["fields"]["items"]["properties"]["type"]["enum"] ==
             ~w(text number status progress list gauge sparkline bar_chart table)

    assert params["properties"]["scope"]["enum"] == ~w(project global)
    assert params["required"] == ["action"]
  end

  test "the spec exposes up to six user-run actions with exact calls" do
    %Sycophant.Tool{description: description, parameters: params} = Panel.spec()

    assert %{
             "type" => "array",
             "maxItems" => 6,
             "items" => %{
               "type" => "object",
               "required" => ["name", "label", "tool"],
               "properties" => %{
                 "name" => %{"type" => "string", "pattern" => "^[a-z][a-z0-9_-]{0,31}$"},
                 "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 40},
                 "tool" => %{"type" => "string"},
                 "arguments" => %{"type" => "object", "default" => %{}}
               }
             }
           } = params["properties"]["actions"]

    assert description =~ "run by the user"
    assert description =~ "results never reach the model"
  end

  test "the spec tells the model to create panels only when the user asks" do
    %Sycophant.Tool{description: description} = Panel.spec()

    assert description =~ "Only define or activate a panel when the user asks for one"
    refute description =~ "deserves a board"
  end

  test "the spec exposes an optional source with an exact call and polling interval" do
    %Sycophant.Tool{parameters: params} = Panel.spec()

    assert %{
             "type" => "object",
             "required" => ["tool"],
             "properties" => %{
               "tool" => %{"type" => "string"},
               "arguments" => %{"type" => "object", "default" => %{}},
               "interval" => %{
                 "type" => "integer",
                 "default" => 30,
                 "minimum" => 5,
                 "maximum" => 3600
               }
             }
           } = params["properties"]["source"]
  end
end
