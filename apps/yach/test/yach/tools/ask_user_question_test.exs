defmodule Yach.Tools.AskUserQuestionTest do
  use Yach.DataCase

  alias Yach.Command.Entry
  alias Yach.Session
  alias Yach.Tools.AskUserQuestion

  @ctx %{session_id: "s", tool_call_id: "c", cwd: "."}
  @db %{
    "question" => "Which database?",
    "header" => "DB",
    "options" => [
      %{"label" => "Postgres", "description" => "Managed"},
      %{"label" => "SQLite", "description" => "Zero ops"}
    ]
  }
  @features %{
    "question" => "Which features?",
    "header" => "Features",
    "multiSelect" => true,
    "options" => [
      %{"label" => "Caching", "description" => "HTTP cache"},
      %{"label" => "Metrics", "description" => "Prometheus"}
    ]
  }

  test "is a registered built-in" do
    assert AskUserQuestion in Yach.Tools.builtins()
    assert AskUserQuestion.spec().name == "ask_user_question"
  end

  test "rejects bad arguments before opening a dialog" do
    assert {:error, "missing questions"} = AskUserQuestion.call(%{}, @ctx)
    assert {:error, "questions must have 1 to 4 entries"} = call([])
    assert {:error, "questions must have 1 to 4 entries"} = call(List.duplicate(@db, 5))

    assert {:error, "question 1: question must be a non-empty string"} =
             call([%{@db | "question" => ""}])

    assert {:error, "question 1: question must be a non-empty string"} =
             call([Map.delete(@db, "question")])

    assert {:error, "question 1: header must be a string of at most 16 characters"} =
             call([Map.delete(@db, "header")])

    assert {:error, "question 1: options must have 2 to 4 entries"} =
             call([Map.put(@db, "options", "none")])

    assert {:error, "question 2: header must be a string of at most 16 characters"} =
             call([@db, %{@db | "header" => "seventeen chars!!"}])

    assert {:error, "question 1: options must have 2 to 4 entries"} =
             call([%{@db | "options" => [hd(@db["options"])]}])

    assert {:error, "question 1: option 2: label must be a string of 1 to 60 characters"} =
             call([put_in(@db, ["options", Access.at(1), "label"], "")])

    assert {:error, "question 1: option 1: description must be a string"} =
             call([put_in(@db, ["options", Access.at(0), "description"], nil)])

    assert {:error, "question 1: duplicate option labels"} =
             call([put_in(@db, ["options", Access.at(1), "label"], "Postgres")])
  end

  describe "with a session" do
    setup do
      {:ok, id} = Yach.Sessions.start(model: "fake:m")
      on_exit(fn -> Yach.Sessions.stop(id) end)
      :ok = Session.subscribe(id)
      %{id: id}
    end

    test "asks one dialog per question and reports the answers", %{id: id} do
      {:ok, _} = Session.attach_client(id)
      ask(id, [@db, @features])

      assert_receive %Yach.Event{
        type: :ui_request,
        data: %{
          request_id: ref,
          kind: :select,
          prompt: "DB: Which database?",
          multi: false,
          options: [
            %{label: "Postgres", description: "Managed"},
            %{label: "SQLite", description: "Zero ops"}
          ]
        }
      }

      :ok = Session.ui_reply(id, ref, {:ok, ["Postgres"]})

      assert_receive %Yach.Event{
        type: :ui_request,
        data: %{request_id: ref2, prompt: "Features: Which features?", multi: true}
      }

      :ok = Session.ui_reply(id, ref2, {:ok, ["Caching", "Metrics"]})

      assert_receive {:tool_result,
                      {:ok,
                       "Q: Which database?\nA: Postgres\n\nQ: Which features?\nA: Caching, Metrics"}}
    end

    test "a cancel fails the whole call and stops asking", %{id: id} do
      {:ok, _} = Session.attach_client(id)
      ask(id, [@db, @features, @db])
      assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref}}
      :ok = Session.ui_reply(id, ref, {:ok, ["SQLite"]})
      assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref2}}
      :ok = Session.ui_reply(id, ref2, {:error, :cancelled})
      assert_receive {:tool_result, {:error, "cancelled by user"}}
      refute_receive %Yach.Event{type: :ui_request}, 100
    end

    test "no client and an expired deadline are errors", %{id: id} do
      ask(id, [@db])
      assert_receive {:tool_result, {:error, "no client attached"}}

      {:ok, _} = Session.attach_client(id)
      ask(id, [@db], deadline_ms: System.monotonic_time(:millisecond) - 1)
      assert_receive {:tool_result, {:error, "timed out waiting for the user"}}
      refute_receive %Yach.Event{type: :ui_request}, 100
    end
  end

  defp call(questions), do: AskUserQuestion.call(%{"questions" => questions}, @ctx)

  defp ask(id, questions, extra \\ []) do
    name = "ask_#{System.unique_integer([:positive])}"

    :ok =
      Yach.Command.Registry.register(%Entry{
        name: name,
        description: "t",
        dispatch: {__MODULE__, :run, [questions, Map.new(extra), self()]}
      })

    :ok = Session.command(id, name, "")
  end

  @doc false
  def run(questions, extra, owner, _args, ctx) do
    ctx = Map.merge(Map.put(ctx, :tool_call_id, "c"), extra)
    send(owner, {:tool_result, AskUserQuestion.call(%{"questions" => questions}, ctx)})
    :ok
  end
end
