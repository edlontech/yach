defmodule YachTui.Completion do
  @moduledoc """
  The slash command menu shown while the input is a single `/word`.

  `items` are the `{word, description}` commands whose word starts with the
  input; it may be empty, in which case nothing is shown and keys are not
  intercepted. The selection starts on an exact match when there is one.
  """

  defstruct items: [], selected: 0

  @type item :: {String.t(), String.t()}
  @type t :: %__MODULE__{items: [item()], selected: non_neg_integer()}

  @doc "Matches `input` against `commands`; `nil` unless `input` is a `/` followed by no whitespace."
  @spec match([item()], String.t()) :: t() | nil
  def match(commands, "/" <> _ = input) do
    if input =~ ~r/\s/u do
      nil
    else
      items = Enum.filter(commands, fn {word, _} -> String.starts_with?(word, input) end)
      selected = Enum.find_index(items, fn {word, _} -> word == input end) || 0
      %__MODULE__{items: items, selected: selected}
    end
  end

  def match(_commands, _input), do: nil

  @doc "Returns the completion menu with its selection moved up or down, without wrapping."
  @spec move(t(), :up | :down) :: t()
  def move(completion, :up), do: %{completion | selected: max(completion.selected - 1, 0)}

  def move(completion, :down),
    do: %{completion | selected: min(completion.selected + 1, length(completion.items) - 1)}

  @doc "The selected command word."
  @spec selected(t()) :: String.t()
  def selected(completion), do: completion.items |> Enum.at(completion.selected) |> elem(0)
end
