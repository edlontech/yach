defmodule YachTui.Picker do
  @moduledoc """
  A modal list of `{label, value}` items: sessions for `/resume`, persisted
  messages for `/fork`.
  """

  defstruct title: "", items: [], selected: 0, kind: nil

  @type t :: %__MODULE__{
          title: String.t(),
          items: [{String.t(), String.t()}],
          selected: non_neg_integer(),
          kind: :sessions | :messages | nil
        }

  @doc "Builds a session picker from `Yach.Sessions.list/0`, keeping its order."
  @spec sessions([map()]) :: t()
  def sessions(sessions) do
    items =
      for s <- sessions do
        updated = Calendar.strftime(s.updated_at, "%Y-%m-%d %H:%M")
        {"#{String.slice(s.id, 0, 8)}  #{s.model}  #{updated}", s.id}
      end

    %__MODULE__{title: "resume session", items: items, kind: :sessions}
  end

  @doc "Builds a fork picker from `YachTui.Transcript.fork_candidates/1`, selecting the newest."
  @spec messages([{String.t(), String.t()}]) :: t()
  def messages(candidates) do
    %__MODULE__{
      title: "fork from message",
      items: candidates,
      selected: max(length(candidates) - 1, 0),
      kind: :messages
    }
  end

  @spec move(t(), :up | :down) :: t()
  def move(picker, :up), do: %{picker | selected: max(picker.selected - 1, 0)}

  def move(picker, :down),
    do: %{picker | selected: min(picker.selected + 1, max(length(picker.items) - 1, 0))}

  @spec selected_value(t()) :: String.t() | nil
  def selected_value(picker) do
    case Enum.at(picker.items, picker.selected) do
      {_label, value} -> value
      nil -> nil
    end
  end
end
