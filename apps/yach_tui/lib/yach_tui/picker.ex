defmodule YachTui.Picker do
  @moduledoc """
  A modal list of `{label, value}` items: sessions for `/resume`, persisted
  messages for `/fork`, models for `/models`.

  Typing narrows `items` to labels containing `query` (case-insensitive);
  `all` keeps the unfiltered list.
  """

  defstruct title: "", items: [], all: [], query: "", selected: 0, kind: nil

  @type item :: {String.t(), String.t()}
  @type t :: %__MODULE__{
          title: String.t(),
          items: [item()],
          all: [item()],
          query: String.t(),
          selected: non_neg_integer(),
          kind: :sessions | :messages | :models | nil
        }

  @doc "Builds a session picker from `Yach.Sessions.list/0`, keeping its order."
  @spec sessions([map()]) :: t()
  def sessions(sessions) do
    items =
      for s <- sessions do
        updated = Calendar.strftime(s.updated_at, "%Y-%m-%d %H:%M")
        {"#{String.slice(s.id, 0, 8)}  #{s.model}  #{updated}", s.id}
      end

    %__MODULE__{title: "resume session", items: items, all: items, kind: :sessions}
  end

  @doc "Builds a fork picker from `YachTui.Transcript.fork_candidates/1`, selecting the newest."
  @spec messages([item()]) :: t()
  def messages(candidates) do
    %__MODULE__{
      title: "fork from message",
      items: candidates,
      all: candidates,
      selected: max(length(candidates) - 1, 0),
      kind: :messages
    }
  end

  @doc "Builds a model picker from `Yach.Models.available/0`, selecting `current` when listed."
  @spec models([%{spec: String.t(), name: String.t()}], String.t() | nil) :: t()
  def models(models, current) do
    items = for m <- models, do: {"#{m.spec}  #{m.name}", m.spec}
    selected = Enum.find_index(items, fn {_label, spec} -> spec == current end) || 0

    %__MODULE__{
      title: "select model",
      items: items,
      all: items,
      selected: selected,
      kind: :models
    }
  end

  @spec move(t(), :up | :down) :: t()
  def move(picker, :up), do: %{picker | selected: max(picker.selected - 1, 0)}

  def move(picker, :down),
    do: %{picker | selected: min(picker.selected + 1, max(length(picker.items) - 1, 0))}

  @doc "Appends `text` to the filter; `:backspace` drops the last character."
  @spec filter(t(), String.t() | :backspace) :: t()
  def filter(picker, :backspace),
    do: refilter(%{picker | query: String.slice(picker.query, 0..-2//1)})

  def filter(picker, text), do: refilter(%{picker | query: picker.query <> text})

  defp refilter(%__MODULE__{query: ""} = picker), do: %{picker | items: picker.all, selected: 0}

  defp refilter(picker) do
    query = String.downcase(picker.query)
    items = Enum.filter(picker.all, fn {label, _} -> String.downcase(label) =~ query end)
    %{picker | items: items, selected: 0}
  end

  @spec selected_value(t()) :: String.t() | nil
  def selected_value(picker) do
    case Enum.at(picker.items, picker.selected) do
      {_label, value} -> value
      nil -> nil
    end
  end
end
