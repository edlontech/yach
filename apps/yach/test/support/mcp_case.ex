defmodule Yach.MCPCase do
  @moduledoc """
  Helpers for tests that run `test/support/fake_mcp_server.exs` as a real
  stdio MCP server through `elixir`.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      import Yach.MCPCase
    end
  end

  @script Path.expand("fake_mcp_server.exs", __DIR__)

  @doc """
  A declaration for the fake server with id `"fake"`. Every declaration field
  can be overridden; `args:` are extra script arguments, `env:` the stdio env
  and `pid_file:` makes the script write its OS pid there.
  """
  def fake_declaration(opts \\ []) do
    {pid_file, opts} = Keyword.pop(opts, :pid_file)
    {extra, opts} = Keyword.pop(opts, :args, [])
    {env, opts} = Keyword.pop(opts, :env, %{})
    args = [@script | if(pid_file, do: ["--pid-file", pid_file], else: [])] ++ extra

    declaration =
      Map.merge(
        %{
          id: "fake",
          transport: {:stdio, %{command: "elixir", args: args, env: env, cwd: nil}},
          direct_tools: [],
          confirm: :destructive,
          lifecycle: :lazy,
          idle_timeout: 600_000,
          call_timeout: 60_000,
          start_timeout: 30_000
        },
        Map.new(opts)
      )

    digest = :crypto.hash(:sha256, :erlang.term_to_binary(declaration, [:deterministic]))
    Map.put(declaration, :digest, Base.encode16(digest, case: :lower))
  end

  @doc "A scope key no other test uses, so owner names never collide."
  def unique_scope_key, do: "test:#{System.unique_integer([:positive])}"

  @doc "Starts an owner under `Yach.MCP.ServerSupervisor`, stopped when the test exits."
  def start_owner!(declaration, scope_key \\ unique_scope_key()) do
    {:ok, pid} =
      DynamicSupervisor.start_child(
        Yach.MCP.ServerSupervisor,
        {Yach.MCP.Server, declaration: declaration, scope_key: scope_key}
      )

    on_exit(fn -> DynamicSupervisor.terminate_child(Yach.MCP.ServerSupervisor, pid) end)
    Yach.MCP.Server.name(scope_key, declaration.id)
  end

  @doc "Forwards the given telemetry events to the test process as `{:telemetry, event, meta}`."
  def forward_telemetry(events) do
    test = self()
    id = "mcp-test-#{System.unique_integer([:positive])}"
    :telemetry.attach_many(id, events, &__MODULE__.forward/4, test)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward(event, _measurements, meta, test), do: send(test, {:telemetry, event, meta})
end
