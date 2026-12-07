defmodule Yach.A2A.RenderTest do
  use ExUnit.Case, async: true

  alias Yach.A2A.Render
  alias Yach.Tool.Output

  defp text(text), do: %{"text" => text}

  test "a task shows its id, state, context, status text and artifacts in order" do
    task = %{
      "id" => "t1",
      "contextId" => "c1",
      "status" => %{
        "state" => "TASK_STATE_COMPLETED",
        "message" => %{"role" => "ROLE_AGENT", "parts" => [text("All done.")]}
      },
      "artifacts" => [
        %{
          "artifactId" => "a1",
          "name" => "report",
          "parts" => [
            text("line one"),
            %{"data" => %{"score" => 3}},
            %{"raw" => "AAAA", "filename" => "chart.png", "mediaType" => "image/png"},
            %{"url" => "https://x/f.pdf", "mediaType" => "application/pdf"}
          ]
        }
      ]
    }

    assert Render.task(task) ==
             """
             task t1 completed
             context c1
             All done.
             [artifact report]
             line one
             {"score":3}
             [file chart.png image/png]
             [file ? application/pdf]\
             """

    assert Render.task(task, note: "still working") =~ ~r/\nstill working$/
    assert Render.task(task) == Render.task(task)
  end

  test "non-text ids, states and names render as placeholders" do
    task = %{
      "id" => %{"x" => 1},
      "contextId" => [1],
      "status" => %{"state" => 5},
      "artifacts" => [%{"name" => %{"y" => 2}, "parts" => []}]
    }

    assert Render.task(task) == "task ? unknown\ncontext ?\n[artifact ?]"

    assert Render.event(%{"statusUpdate" => %{"taskId" => 7, "status" => %{"state" => nil}}}) ==
             "task 7 unknown"
  end

  test "a message reply renders its parts without a task line" do
    message = %{"role" => "ROLE_AGENT", "parts" => [text("hi"), %{"data" => [1]}]}
    assert Render.message(message) == "hi\n[1]"
  end

  test "states classify as final or interrupted" do
    state = &%{"status" => %{"state" => "TASK_STATE_" <> &1}}

    for s <- ~w(COMPLETED FAILED CANCELED REJECTED),
        do: assert(Render.final?(state.(s)) and not Render.interrupted?(state.(s)))

    for s <- ~w(INPUT_REQUIRED AUTH_REQUIRED),
        do: assert(Render.interrupted?(state.(s)) and not Render.final?(state.(s)))

    for s <- ~w(SUBMITTED WORKING),
        do: refute(Render.final?(state.(s)) or Render.interrupted?(state.(s)))

    assert Render.state(state.("INPUT_REQUIRED")) == "input_required"
  end

  test "stream events become one status line or nothing" do
    status = %{
      "statusUpdate" => %{
        "taskId" => "t1",
        "status" => %{
          "state" => "TASK_STATE_WORKING",
          "message" => %{"parts" => [text("reading")]}
        }
      }
    }

    assert Render.event(status) == "task t1 working: reading"

    multiline =
      put_in(status, ["statusUpdate", "status", "message", "parts"], [
        text("Working\nApproval needed")
      ])

    assert Render.event(multiline) == "task t1 working: Working Approval needed"

    assert Render.event(%{"artifactUpdate" => %{"artifact" => %{"name" => "annual\nreport"}}}) ==
             "artifact annual report updated"

    assert Render.event(%{"artifactUpdate" => %{"artifact" => %{"name" => "report"}}}) ==
             "artifact report updated"

    assert Render.event(%{"artifactUpdate" => %{"artifact" => %{"name" => "Ångström\u2028x"}}}) ==
             "artifact Ångström x updated"

    assert Render.event(%{"artifactUpdate" => %{"artifact" => %{}}}) == "artifact ? updated"
    assert Render.event(%{"task" => %{"id" => "t1"}}) == nil
  end

  test "a card lists capabilities and skills" do
    card = %{
      "name" => "Research",
      "description" => "Finds papers",
      "capabilities" => %{"streaming" => true},
      "skills" => [
        %{
          "id" => "search",
          "name" => "Search",
          "description" => "Search papers",
          "tags" => ["papers"],
          "examples" => ["find RAG surveys"]
        }
      ]
    }

    rendered = Render.card(card)
    assert rendered =~ "Research: Finds papers"
    assert rendered =~ "streaming: yes"
    assert rendered =~ "search (Search): Search papers"
    assert rendered =~ "tags: papers"
    assert rendered =~ "example: find RAG surveys"
  end

  test "caps huge artifacts" do
    {_lines, max_bytes} = Output.limits()
    many_lines = String.duplicate("x" <> String.duplicate("y", 99) <> "\n", 50_000)
    one_line = String.duplicate("z", 5_000_000)

    for big <- [many_lines, one_line] do
      task = %{
        "id" => "t1",
        "status" => %{"state" => "TASK_STATE_COMPLETED"},
        "artifacts" => [%{"name" => "big", "parts" => [text(big)]}]
      }

      rendered = Render.task(task, note: "still working")
      assert byte_size(rendered) <= max_bytes
      assert rendered =~ ~r/^task t1 completed/
      assert rendered =~ ~r/\nstill working$/
    end
  end
end
