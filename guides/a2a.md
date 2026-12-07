# A2A Agents

Yach can hand work to remote agents that speak the
[A2A protocol](https://a2a-protocol.org) (Agent2Agent), version 1.0, over its
JSON-RPC binding. Where an MCP tool does one step, an A2A agent takes a whole
task, works on it, and may ask follow-up questions before it answers.

## Configuring agents

Agents are read from two files:

- global: `~/.yach/a2a.exs`,
- project: `<project>/.yach/a2a.exs`, once the project is trusted.

A project agent replaces a global one with the same id. The file returns a
map:

```elixir
%{
  agents: [
    research: [
      url: "https://agent.example.com",
      headers: %{"x-api-key" => {:env, "RESEARCH_KEY"}},
      confirm: :none
    ]
  ]
}
```

`url` is the agent's address; Yach reads its card from
`/.well-known/agent-card.json` there. A URL ending in `.json` is used as the
card's address instead. Values written as `{:env, "NAME"}` (or
`{:env, "NAME", "default"}`) are read from the environment when a request is
made.

### Options

| Option | Default | Meaning |
|---|---|---|
| `url` | required | the agent's address or the URL of its card |
| `headers` | `%{}` | headers sent with every request, such as an API key |
| `confirm` | `:send` | `:send` asks before sending a message or cancelling a task; `:none` does not ask by default |
| `cross_origin` | `false` | allow sending the headers to an endpoint the card puts on another origin |
| `call_timeout` | `120_000` | milliseconds a `send`, `get` or `cancel` may take once the agent's card is known (fetching a card takes at most 10 s), capped by the session's tool timeout |

The card names the endpoint Yach talks to. If that endpoint is on a different
origin than `url`, Yach refuses to send your headers there unless the agent
sets `cross_origin: true`. `a2a-version`, `content-type` and `accept` are
always set by Yach.

An entry with a bad id, a missing `url` or an invalid value is skipped with a
warning; an unknown option is ignored with a warning. Warnings never include
option values.

## The a2a tool

The model uses one `a2a` tool with an `action`:

- `list`: the agents, each with its card's name and skill count, or why its
  card could not be read,
- `card`: an agent's description, capabilities and skills,
- `send`: a `message` to an agent, optionally with `task_id` and
  `context_id` to continue a task, and `background: true` to run it as a job,
- `get`: a task by `task_id`; `wait: true` waits until it ends,
- `cancel`: stop a task by `task_id`.

A `send` waits until the task finishes or the agent needs input, then
returns the agent's output with the task and context ids. When an agent asks
a question, the model answers with another `send` carrying the same
`task_id` and `context_id`. If the tool call's time runs out first, the
result says the task is still working and gives its id: the task keeps running
on the agent, and `get` picks it up later. Agents that do not stream are
polled every 1 to 10 seconds.

Some agents answer a `send` with a plain reply instead of a task; that reply
has no task id. If the time runs out before Yach receives a task id, the
`send` fails with a timeout: the agent may still be working, but there is no
id to resume with. A `get`
with `wait: true` stops like a `send`: when the task ends, needs input, or the
time runs out.

### Background sends

With `background: true`, a `send` returns a job id at once and the task is
followed as a [background job](background-jobs.md) for up to `jobs.timeout`.
The job's output shows each state the task reaches, starting with its id, and
ends with the agent's result; a finish notice arrives like for any job. If the
stream breaks, the job keeps checking the task, retrying a check that fails up
to five times. Killing the job with `jobs
kill`, or reaching `jobs.timeout`, cancels the task on the agent. Ending the
session (or a restart) stops the job without cancelling the remote task.

Files an agent returns appear as `[file <name> <type>]`; their contents and
URLs are not shown to the model.

## Permissions

Sending a message or cancelling a task is a call named `a2a__<id>` for
permission prompts, hooks, Cedar rules and the transcript. It asks unless the
agent has `confirm: :none`; "Always allow" (ask mode) or "Remember for this
project" (auto mode) saves a rule that allows that agent in this project.
`list`, `card` and `get` do not ask unless a hook or one of your rules says
so. A hook may change a call's arguments but not which agent it reaches. Plugin
tools cannot be named `a2a` or `a2a__*`.

An agent defined for a team may use A2A agents listed in its `tools` as
`a2a__<id>` or `a2a__*`; see [Agents](agents.md).

## Signing in

Agents whose card asks for OAuth (an OAuth 2.0 authorization-code flow or
OpenID Connect) need a sign-in. Until then their calls fail with
`sign-in required, run /a2a login <id>`, and `/a2a` and `list` say the agent
needs a sign-in. Yach never opens a browser on its own.

`/a2a login <id>` opens the authorization page and prints its URL. Yach
registers itself when the agent's authorization server allows it, uses PKCE,
and waits up to 10 minutes for the redirect. Over SSH, open the URL anywhere
and paste the final address with `/a2a login <id> <url>`. For a server
without client registration, set a client in the agent's options:

```elixir
research: [url: "...", oauth: [client_id: "...", client_secret: {:env, "SECRET"}]]
```

and register `http://127.0.0.1/auth/callback` (any port) as its redirect URI.

Tokens go to the OS keychain, one per agent endpoint, and refresh on their
own; a token the agent rejects is refreshed once and the call retried. If
that fails too, the agent needs a sign-in again. `/a2a logout <id>` deletes
the sign-in. An agent with its own `authorization` header never uses OAuth.

Only these flows are supported; agents that require client credentials or
the device code flow cannot be signed in yet.

## Managing agents

- `/a2a` lists each agent with its scope and card (and whether it needs a
  sign-in), or the error that kept the card from loading, followed by config
  warnings.
- `/a2a login <id> [<url>]` and `/a2a logout <id>` sign in and out; see above.
- `/a2a reload` re-reads both files, drops the cached cards and lists the
  config warnings. Sessions load the files when they start, and `/mcp reload`
  reloads them too.

Cards are cached in memory until `/a2a reload` or until the agent's entry
changes.
