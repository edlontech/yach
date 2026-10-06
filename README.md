# Yach

Yach is a headless, supervised session runtime for AI-assisted development. Its north star is resilient, resumable sessions with isolated tools and clients that subscribe to events instead of owning the runtime.

## Tests

```sh
mix test
ANTHROPIC_API_KEY=... OPENAI_API_KEY=... mix test --only integration
```

Live integration tests are skipped for providers without a configured key. They call paid provider APIs; the default suite uses Mimic and needs no network.

## IEx walkthrough

Start with `ANTHROPIC_API_KEY` or `OPENAI_API_KEY` exported, then run `iex --sname yach -S mix` from the repository root:

```elixir
{:ok, id} = Yach.Sessions.start(model: "openai:gpt-4o-mini", cwd: File.cwd!())
:ok = Yach.Session.subscribe(id)
:ok = Yach.Session.prompt(id, "Read README.md and summarize the first line")
flush()
Yach.Session.history(id)
Yach.Session.status(id)
```

Use `"anthropic:claude-haiku-4-5-20251001"` instead if you have an Anthropic key. To test task isolation, send `Yach.Session.prompt(id, "Use bash to run sleep 30")` in the first shell. Connect a second shell with `iex --sname observer --remsh yach@HOST`, using the host shown by `node()` in the first shell. Paste the `id` from the first shell into the second and check the state before killing a tool:

```elixir
id = "session-id-from-first-shell"
if Yach.Session.status(id) == :running_tools do
  tasks = Yach.Session.Registry.whereis({:tasks, id})
  case Task.Supervisor.children(tasks) do
    [pid | _] -> Process.exit(pid, :kill)
    [] -> :tool_already_finished
  end
end
Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
```

Back in the first shell, `flush()` shows results and recovery events. To inspect and branch a saved session:

```elixir
{:ok, ^id} = Yach.Sessions.resume(id)
message_id = Yach.Session.history(id) |> Enum.at(1) |> Map.fetch!(:id)
{:ok, fork_id} = Yach.Sessions.fork(id, message_id)
Yach.Session.history(fork_id)
Yach.Sessions.list()
```

Attach telemetry before sending a prompt to observe completed turns:

```elixir
:telemetry.attach("yach-turn", [:yach, :turn, :stop], fn event, measurements, metadata, _ ->
  IO.inspect({event, measurements, metadata})
end, nil)
```

Use `Yach.Session.cancel(id)` to stop an active turn, `Yach.Session.unsubscribe(id)` to stop receiving events, and `Yach.Sessions.stop(id)` to stop the session process without deleting its history.
