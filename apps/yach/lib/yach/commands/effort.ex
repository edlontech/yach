defmodule Yach.Commands.Effort do
  @moduledoc """
  `/effort [none|minimal|low|medium|high|xhigh|default]`: sets the reasoning
  effort, or cycles it with no argument. `default` sends no effort.
  """
  @behaviour Yach.Command

  @impl true
  def name, do: "effort"

  @impl true
  def description, do: "set the reasoning effort: none to xhigh, or default"

  @impl true
  def call(args, context) do
    parsed =
      case String.trim(args) do
        "" -> {:ok, next(Yach.Session.info(context.session_id).reasoning_effort)}
        "default" -> {:ok, nil}
        text -> parse(text)
      end

    case parsed do
      {:ok, effort} -> Yach.Session.set_effort(context.session_id, effort)
      :error -> {:error, "unknown effort #{args}; use #{Enum.join(names(), ", ")} or default"}
    end
  end

  defp parse(text) do
    case Enum.find(Yach.Session.reasoning_efforts(), &(Atom.to_string(&1) == text)) do
      nil -> :error
      effort -> {:ok, effort}
    end
  end

  defp next(effort) do
    cycle = [nil | Yach.Session.reasoning_efforts()]
    index = Enum.find_index(cycle, &(&1 == effort)) || 0
    Enum.at(cycle, rem(index + 1, length(cycle)))
  end

  defp names, do: Enum.map(Yach.Session.reasoning_efforts(), &Atom.to_string/1)
end
