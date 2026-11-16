defmodule Yach.Session.History do
  @moduledoc "Loads a session's parent chain and identifies tool calls without results."
  import Ecto.Query

  alias Yach.Repo
  alias Yach.Store.Message

  # Rows read from the start of a chain to find its first typed prompt.
  @first_prompt_window 20

  @doc "Loads the chain ending at message `head_id`, oldest first."
  @spec load(String.t() | nil) :: [Message.t()]
  def load(nil), do: []
  def load(head_id), do: head_id |> chain() |> Repo.all()

  @doc """
  The first prompt the user typed in the chain ending at `head_id`, or nil.
  Only the oldest rows of the chain are read.
  """
  @spec first_prompt(String.t() | nil) :: String.t() | nil
  def first_prompt(nil), do: nil

  def first_prompt(head_id) do
    head_id
    |> chain()
    |> limit(@first_prompt_window)
    |> Repo.all()
    |> Enum.find_value(&typed_prompt/1)
  end

  @doc """
  The text the user typed for a message row, or nil when the row is not a
  typed prompt: job, agent and team notices and compaction markers carry
  metadata of their own and are left out. A prompt sent with armed skills
  gives its text without the skill blocks.
  """
  @spec typed_prompt(Message.t()) :: String.t() | nil
  def typed_prompt(%{message: %{role: :user, metadata: %{"prompt" => text}}}), do: text

  def typed_prompt(%{message: %{role: :user, metadata: meta, content: text}})
      when meta == %{} and is_binary(text),
      do: text

  def typed_prompt(%{message: %{role: :user, metadata: meta, content: [%{text: text} | _]}})
      when meta == %{} and is_binary(text),
      do: text

  def typed_prompt(_row), do: nil

  defp chain(head_id) do
    chain =
      from m in Message,
        where: m.id == ^head_id,
        select: %{id: m.id, parent_id: m.parent_id, depth: 0}

    recursion =
      from m in Message,
        join: c in "chain",
        on: m.id == c.parent_id,
        select: %{id: m.id, parent_id: m.parent_id, depth: fragment("? + 1", c.depth)}

    from(m in Message, join: c in "chain", on: m.id == c.id, order_by: [desc: c.depth])
    |> recursive_ctes(true)
    |> with_cte("chain", as: ^union_all(chain, ^recursion))
  end

  @doc "Returns tool calls without matching results in the supplied chronological message history."
  @spec orphaned_tool_calls([Message.t()]) :: [Sycophant.ToolCall.t()]
  def orphaned_tool_calls(rows) do
    {open, orphans} =
      Enum.reduce(rows, {[], []}, fn
        %{message: %{role: :assistant, tool_calls: calls}}, {open, orphans} ->
          {calls || [], orphans ++ open}

        %{message: %{role: :tool_result, tool_call_id: id}}, {open, orphans} ->
          {Enum.reject(open, &(&1.id == id)), orphans}

        _row, state ->
          state
      end)

    orphans ++ open
  end

  @doc "Ids of background jobs started in `rows` that never got a notice or a closing `jobs` call."
  @spec orphaned_jobs([Message.t()]) :: [String.t()]
  def orphaned_jobs(rows) do
    Enum.reduce(rows, [], fn
      %{message: %{role: :tool_result, metadata: %{"job" => id}}}, open when is_binary(id) ->
        open ++ [id]

      %{message: %{role: :tool_result, metadata: %{"job_closed" => id}}}, open
      when is_binary(id) ->
        List.delete(open, id)

      %{message: %{role: :user, metadata: %{"job" => %{"id" => id}}}}, open ->
        List.delete(open, id)

      _row, open ->
        open
    end)
  end

  @doc """
  Handles of agents spawned in `rows` whose result never arrived: no result
  notice and no `wait` result closing them.
  """
  @spec orphaned_agents([Message.t()]) :: [String.t()]
  def orphaned_agents(rows) do
    Enum.reduce(rows, [], fn
      %{message: %{role: :tool_result, metadata: %{"agent" => handle}}}, open
      when is_binary(handle) ->
        open ++ [handle]

      %{message: %{role: :tool_result, metadata: %{"agent_closed" => handles}}}, open
      when is_list(handles) ->
        open -- handles

      %{message: %{role: :user, metadata: %{"agent_result" => %{"handle" => handle}}}}, open ->
        List.delete(open, handle)

      _row, open ->
        open
    end)
  end
end
