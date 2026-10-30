defmodule Yach.Error.Invalid.AgentLimit do
  @moduledoc """
  A spawn was refused: the new agent would exceed the team's depth (`:depth`)
  or live (`:live`) cap, the caller may not spawn that agent (`:not_allowed`),
  or it needs workspace isolation, which is not available yet
  (`:isolation_unavailable`).
  """
  use Splode.Error, fields: [:reason], class: :invalid

  @type t() :: Exception.t()

  def message(%{reason: :depth}), do: "Agent limit: the team is already at its maximum depth"
  def message(%{reason: :live}), do: "Agent limit: the team already runs its maximum of agents"
  def message(%{reason: :not_allowed}), do: "Agent limit: this agent may not spawn that agent"

  def message(%{reason: :isolation_unavailable}),
    do: "Agent limit: workspace isolation is not available yet (milestone 3)"
end
