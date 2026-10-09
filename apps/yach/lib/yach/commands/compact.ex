defmodule Yach.Commands.Compact do
  @moduledoc "`/compact`: summarizes older history, optionally guided by instructions."
  @behaviour Yach.Command

  @impl true
  def name, do: "compact"

  @impl true
  def description, do: "summarize older history to free context"

  @impl true
  def call(args, context) do
    instructions =
      case String.trim(args) do
        "" -> nil
        text -> text
      end

    Yach.Session.compact(context.session_id, instructions)
  end
end
