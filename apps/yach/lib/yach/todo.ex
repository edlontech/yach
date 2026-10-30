defmodule Yach.Todo do
  @moduledoc """
  Pure task-list state behind the `todo` tool. No IO.

  The state is a JSON-shaped map, `%{"next_id" => pos_integer(), "tasks" =>
  [task()]}`, so it is stored in message metadata exactly as it is kept in
  memory. Tasks keep creation order and ids are never reused, even after a
  `clear`. A failed action never changes the state.

  A task is blocked while any task in its `blockedBy` is neither completed
  nor deleted.
  """

  @type task :: %{String.t() => term()}
  @type t :: %{String.t() => term()}

  @statuses ~w(pending in_progress completed deleted)
  @marks %{"pending" => " ", "in_progress" => ">", "completed" => "x", "deleted" => "-"}
  @update_fields ~w(subject description activeForm status addBlockedBy removeBlockedBy metadata)
  @widget_rows 5

  @doc "An empty list whose first task gets id 1."
  @spec new() :: t()
  def new, do: %{"next_id" => 1, "tasks" => []}

  @doc """
  Applies one `todo` tool call, given its raw arguments with string keys.

  Returns the new state and the reply for the model, or an error message with
  the state left as it was.
  """
  @spec apply(t(), map()) :: {:ok, t(), String.t()} | {:error, String.t()}
  def apply(todo, %{"action" => "create"} = args) do
    with {:ok, subject} <- subject(args["subject"]),
         {:ok, description} <- text(args, "description"),
         {:ok, active_form} <- text(args, "activeForm"),
         {:ok, blocked_by} <- ids(args, "blockedBy"),
         :ok <- known(todo, blocked_by, "blockedBy"),
         {:ok, metadata} <- metadata(%{}, args["metadata"]) do
      id = todo["next_id"]

      task = %{
        "id" => id,
        "subject" => subject,
        "description" => description,
        "activeForm" => active_form,
        "status" => "pending",
        "blockedBy" => Enum.uniq(blocked_by),
        "metadata" => metadata
      }

      {:ok, %{"next_id" => id + 1, "tasks" => todo["tasks"] ++ [task]}, "##{id} created"}
    end
  end

  def apply(todo, %{"action" => "update"} = args) do
    with {:ok, old} <- fetch(todo, args["id"]),
         :ok <- changes?(args),
         {:ok, task} <- put_subject(old, args),
         {:ok, task} <- put_text(task, args, "description"),
         {:ok, task} <- put_text(task, args, "activeForm"),
         {:ok, task} <- put_status(task, args),
         {:ok, add} <- ids(args, "addBlockedBy"),
         {:ok, remove} <- ids(args, "removeBlockedBy"),
         {:ok, task} <- update_blocked_by(todo["tasks"], task, add, remove),
         {:ok, metadata} <- metadata(task["metadata"], args["metadata"]) do
      task = %{task | "metadata" => metadata}

      reply =
        if task["status"] == old["status"],
          do: "##{task["id"]} updated",
          else: "##{task["id"]} updated (#{old["status"]} → #{task["status"]})"

      {:ok, replace(todo, task), reply}
    end
  end

  def apply(todo, %{"action" => "delete"} = args) do
    with {:ok, task} <- fetch(todo, args["id"]) do
      {:ok, replace(todo, %{task | "status" => "deleted"}), "##{task["id"]} deleted"}
    end
  end

  def apply(todo, %{"action" => "clear"}), do: {:ok, %{todo | "tasks" => []}, "cleared"}

  def apply(todo, %{"action" => "list"} = args) do
    status = args["status"]

    if is_nil(status) or status in @statuses do
      tasks = todo["tasks"]

      case Enum.filter(tasks, &visible?(&1, status, args["includeDeleted"] == true)) do
        [] -> {:ok, todo, "no tasks"}
        visible -> {:ok, todo, Enum.map_join(visible, "\n", &line(&1, tasks))}
      end
    else
      {:error, "status must be one of #{Enum.join(@statuses, ", ")}"}
    end
  end

  def apply(todo, %{"action" => "get"} = args) do
    with {:ok, task} <- fetch(todo, args["id"]) do
      details = [
        line(task, todo["tasks"]),
        task["description"] && "description: #{task["description"]}",
        task["activeForm"] && "activeForm: #{task["activeForm"]}",
        task["metadata"] != %{} && "metadata: #{JSON.encode!(task["metadata"])}"
      ]

      {:ok, todo, details |> Enum.filter(&is_binary/1) |> Enum.join("\n")}
    end
  end

  def apply(_todo, %{"action" => action}),
    do: {:error, "unknown action: #{inspect(action)}"}

  def apply(_todo, _args), do: {:error, "missing action"}

  @doc "The non-deleted tasks as `list` shows them, or `\"\"` when there are none."
  @spec render(t()) :: String.t()
  def render(todo) do
    tasks = todo["tasks"]
    tasks |> live() |> Enum.map_join("\n", &line(&1, tasks))
  end

  @doc """
  Up to five widget lines: a progress header, tasks in progress, pending tasks
  that are not blocked, then completed tasks. `nil` when no task is left, which
  removes the widget.
  """
  @spec widget_lines(t()) :: [String.t()] | nil
  def widget_lines(todo) do
    tasks = todo["tasks"]

    case live(tasks) do
      [] ->
        nil

      live ->
        done = Enum.count(live, &(&1["status"] == "completed"))

        active =
          for t <- live,
              t["status"] == "in_progress",
              do: "\u25B8 ##{t["id"]} #{t["activeForm"] || t["subject"]}"

        next =
          for t <- live,
              t["status"] == "pending",
              open_blockers(t, tasks) == [],
              do: "\u25CB ##{t["id"]} #{t["subject"]}"

        finished =
          for t <- live,
              t["status"] == "completed",
              do: "\u2713 ##{t["id"]} #{t["subject"]}"

        Enum.take(
          ["tasks #{done}/#{length(live)} done" | active ++ next ++ finished],
          @widget_rows
        )
    end
  end

  @doc "The snapshot in the last row carrying `metadata[\"todo\"]`, or `new/0`."
  @spec from_history([Yach.Store.Message.t()]) :: t()
  def from_history(rows) do
    rows
    |> Enum.reverse()
    |> Enum.find_value(new(), fn
      %{message: %{metadata: %{"todo" => todo}}} when is_map(todo) -> todo
      _row -> nil
    end)
  end

  defp visible?(task, nil, include_deleted?), do: include_deleted? or task["status"] != "deleted"
  defp visible?(task, status, _include_deleted?), do: task["status"] == status

  defp live(tasks), do: Enum.reject(tasks, &(&1["status"] == "deleted"))

  defp subject(subject) when is_binary(subject) and subject != "", do: {:ok, subject}
  defp subject(_subject), do: {:error, "subject must be a non-empty string"}

  defp text(args, key) do
    case args[key] do
      value when is_nil(value) or is_binary(value) -> {:ok, value}
      _other -> {:error, "#{key} must be a string"}
    end
  end

  defp ids(args, key) do
    case args[key] do
      nil ->
        {:ok, []}

      ids when is_list(ids) ->
        if Enum.all?(ids, &is_integer/1), do: {:ok, ids}, else: bad_ids(key)

      _other ->
        bad_ids(key)
    end
  end

  defp bad_ids(key), do: {:error, "#{key} must be a list of task ids"}

  defp known(todo, ids, key) do
    existing = MapSet.new(todo["tasks"], & &1["id"])

    case Enum.reject(ids, &(&1 in existing)) do
      [] -> :ok
      [id | _] -> {:error, "unknown task ##{id} in #{key}"}
    end
  end

  defp metadata(current, nil), do: {:ok, current}

  defp metadata(current, changes) when is_map(changes) do
    {deleted, set} = Enum.split_with(changes, fn {_key, value} -> is_nil(value) end)
    {:ok, current |> Map.drop(Enum.map(deleted, &elem(&1, 0))) |> Map.merge(Map.new(set))}
  end

  defp metadata(_current, _changes), do: {:error, "metadata must be an object"}

  defp fetch(todo, id) when is_integer(id) do
    case Enum.find(todo["tasks"], &(&1["id"] == id)) do
      nil -> {:error, "unknown task ##{id}"}
      task -> {:ok, task}
    end
  end

  defp fetch(_todo, _id), do: {:error, "id must be a task id"}

  defp changes?(args) do
    if Enum.any?(@update_fields, &Map.has_key?(args, &1)),
      do: :ok,
      else: {:error, "nothing to update; give one of #{Enum.join(@update_fields, ", ")}"}
  end

  defp put_subject(task, %{"subject" => subject}) do
    with {:ok, subject} <- subject(subject), do: {:ok, %{task | "subject" => subject}}
  end

  defp put_subject(task, _args), do: {:ok, task}

  defp put_text(task, args, key) do
    if Map.has_key?(args, key) do
      with {:ok, value} <- text(args, key), do: {:ok, %{task | key => value}}
    else
      {:ok, task}
    end
  end

  defp put_status(task, %{"status" => status}) when status in @statuses,
    do: {:ok, %{task | "status" => status}}

  defp put_status(_task, %{"status" => _status}),
    do: {:error, "status must be one of #{Enum.join(@statuses, ", ")}"}

  defp put_status(task, _args), do: {:ok, task}

  defp update_blocked_by(_tasks, task, [], []), do: {:ok, task}

  defp update_blocked_by(tasks, task, add, remove) do
    existing = MapSet.new(tasks, & &1["id"])

    cond do
      Enum.any?(add, &(&1 not in existing)) ->
        {:error, "unknown task in addBlockedBy"}

      task["id"] in add ->
        {:error, "a task cannot block itself"}

      true ->
        blocked_by = Enum.uniq((task["blockedBy"] -- remove) ++ add)

        if reaches?(tasks, blocked_by, task["id"]),
          do: {:error, "dependency cycle"},
          else: {:ok, %{task | "blockedBy" => blocked_by}}
    end
  end

  defp reaches?(tasks, frontier, target) do
    edges = Map.new(tasks, &{&1["id"], &1["blockedBy"]})
    walk(edges, frontier, target, %{})
  end

  defp walk(_edges, [], _target, _seen), do: false
  defp walk(_edges, [target | _rest], target, _seen), do: true

  defp walk(edges, [id | rest], target, seen) do
    if Map.has_key?(seen, id),
      do: walk(edges, rest, target, seen),
      else: walk(edges, Map.get(edges, id, []) ++ rest, target, Map.put(seen, id, true))
  end

  defp replace(todo, task) do
    %{todo | "tasks" => Enum.map(todo["tasks"], &if(&1["id"] == task["id"], do: task, else: &1))}
  end

  defp open_blockers(task, tasks) do
    open =
      for t <- tasks, t["status"] not in ["completed", "deleted"], into: MapSet.new(), do: t["id"]

    Enum.filter(task["blockedBy"], &(&1 in open))
  end

  defp line(task, tasks) do
    base = "##{task["id"]} [#{@marks[task["status"]]}] #{task["subject"]}"

    case open_blockers(task, tasks) do
      [] -> base
      ids -> base <> " (blocked by " <> Enum.map_join(ids, ", ", &"##{&1}") <> ")"
    end
  end
end
