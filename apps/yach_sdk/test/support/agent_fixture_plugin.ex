defmodule Yach.SDK.AgentFixturePlugin do
  @moduledoc false
  @behaviour Yach.Plugin

  @impl true
  def manifest, do: %{agents: ["agents"]}
end
