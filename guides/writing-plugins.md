# Writing Plugins

A Yach plugin is a regular Mix project that depends on `yach_sdk`. It can add
tools the model calls, slash commands you type, hooks that check or rewrite
actions before they happen, listeners that react after they happen, and
bundled skills and agents.

Plugins never run inside the Yach VM. Yach compiles each one into an artifact
and boots it on its own BEAM node. Only plain data crosses between the two, so
a plugin that crashes, hangs or leaks memory takes down its own node and
nothing else, and it can use any version of its own dependencies. The node is
not a sandbox: a plugin is trusted code with the user's permissions. See
[Plugins](plugins.md) for how users install and manage them.

This guide builds a small plugin called `hello_yach` with one of each piece.

## Create the project

```sh
mix new hello_yach
```

Point `mix.exs` at the SDK and name your manifest module in the application
environment. The SDK is not on Hex yet, so depend on it from git or from a
local checkout:

```elixir
defmodule HelloYach.MixProject do
  use Mix.Project

  def project do
    [app: :hello_yach, version: "0.1.0", elixir: "~> 1.20", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], env: [yach_plugin: HelloYach]]
  end

  defp deps do
    [
      {:yach_sdk, github: "edlontech/yach", sparse: "apps/yach_sdk"}
      # or: {:yach_sdk, path: "../yach/apps/yach_sdk"}
    ]
  end
end
```

The OTP application name is the plugin id. Users declare the plugin under
that same name, and the id `mcp` is reserved.

If your plugin needs its own processes (a cache, a connection pool), give it
an application callback with `mod:` as usual. Yach starts your application
when the node boots.

## The manifest

The manifest module implements `Yach.Plugin` and lists everything the plugin
contributes:

```elixir
defmodule HelloYach do
  @behaviour Yach.Plugin

  @impl true
  def manifest do
    %{
      tools: [HelloYach.CountLines],
      commands: [HelloYach.Hello],
      hooks: [
        %{id: "no_force_push", event: "before_tool_call", module: HelloYach.NoForcePush}
      ],
      listeners: [
        %{id: "context_meter", event: "turn_finished", module: HelloYach.ContextMeter}
      ],
      skills: ["skills"],
      settings: [
        %{key: "greeting", type: :string, default: "Hello", doc: "how /hello greets"}
      ]
    }
  end
end
```

Every key is optional. Hooks and listeners take an optional `timeout:` in
milliseconds (5000 by default).

The manifest is read once, at install time, and stored. If the manifest your
plugin reports at boot differs from the stored one, Yach refuses to start it,
so run `yach plugins update hello_yach` after changing it.

## Tools

A tool implements `Yach.Tool`. `spec/0` describes it to the model with a JSON
Schema for its arguments, and `call/2` runs it:

```elixir
defmodule HelloYach.CountLines do
  @behaviour Yach.Tool

  @impl true
  def spec do
    %{
      name: "count_lines",
      description: "Counts the lines of a text file. Paths are relative to the project root.",
      parameters: %{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string", "description" => "File to count"}},
        "required" => ["path"]
      }
    }
  end

  @impl true
  def call(%{"path" => path}, context) do
    full = Path.expand(path, context.cwd)

    case File.read(full) do
      {:ok, text} -> {:ok, "#{path}: #{length(String.split(text, "\n", trim: true))} lines"}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  def call(_arguments, _context), do: {:error, "path is required"}
end
```

Arguments arrive as decoded JSON with string keys, exactly as the model sent
them. Yach does not check them against your schema, so keep a fallback clause.
Return `{:ok, text}` for the model to read, or `{:error, message}` to report a
failure. The model sees both. To also show the model pictures, return
`{:ok, text, images}` with each image as `%{media_type: "image/png", data: base64}`.
PNG, JPEG, GIF and WebP up to 5 MB are sent; others are dropped.

Keep a few things in mind:

- Tool names must be unique. Yach refuses to start a plugin whose tool or
  command names clash with a built-in, an MCP tool or another plugin visible
  in the same scope.
- The call is bounded by the session's tool timeout (`tools.timeout`, 5
  minutes by default). When `context` has `deadline_ms`, any timeouts you set
  yourself should end before it.
- Plugin tools pass through the user's permission rules like any other tool
  (with `kind == "plugin"` in the Cedar context), but the baseline allows them.
  If your tool touches files or runs commands, validate paths yourself. The
  permission check is a dispatch guard, not a sandbox.

## Commands

A command implements `Yach.Command`. The user types `/hello Ada`, and
`call/2` receives the rest of the line as a raw string:

```elixir
defmodule HelloYach.Hello do
  @behaviour Yach.Command

  @impl true
  def name, do: "hello"

  @impl true
  def description, do: "say hello and show the session's model"

  @impl true
  def call(args, context) do
    who = if String.trim(args) == "", do: "there", else: String.trim(args)
    Yach.UI.notify(context, "Hello, #{who}! This session runs #{context.model}.")
  end
end
```

Commands return `:ok` or `{:error, message}`. They show things through
`Yach.UI` instead of returning output. They run in their own process with a
60 second timeout, so a crash or a hang never reaches the session.

## Hooks

Hooks implement `Yach.Hook` and run before an action, in a blocking chain. A
hook can let the action through, change it, or stop it:

```elixir
defmodule HelloYach.NoForcePush do
  @behaviour Yach.Hook

  @impl true
  def call("before_tool_call", %{"tool" => "bash", "arguments" => %{"command" => command}}, _ctx) do
    if command =~ ~r/git\s+push\s+.*(--force|-f\b)/,
      do: {:deny, "force pushes are off limits in this project"},
      else: :ok
  end

  def call(_event, _payload, _ctx), do: :ok
end
```

The return values:

| Return | Effect |
|---|---|
| `:ok` | keep the payload as is |
| `{:continue, changes}` | replace the fields named in `changes` |
| `{:deny, reason}` | stop the action; the model sees the reason |
| `{:error, reason}`, a crash or a timeout | stop the action |

Hooks fail closed. If yours breaks, the action does not happen.

There are three events, and each lets you change only some fields:

| Event | Payload | You may change |
|---|---|---|
| `before_tool_call` | `tool`, `call_id`, `arguments` | `arguments` |
| `before_model_request` | `system_prompt`, `context`, `history`, `model`, `tools` | `system_prompt`, `context` |
| `before_compact` | `reason`, `model`, `history`, `first_kept_id`, `instructions`, `summary` | `instructions`, `summary` |

Return only the fields you change, not the whole payload:

```elixir
def call("before_tool_call", %{"tool" => "bash", "arguments" => arguments}, _ctx) do
  {:continue, %{"arguments" => Map.update!(arguments, "command", &("nice " <> &1))}}
end
```

A `changes` map that names any other field fails the action. New tool
arguments must still match the tool's schema. For proxied MCP calls, `tool`
is the inner `<server>__<tool>` name, not `mcp`.

Some ideas: rewrite a `bash` command to run through a wrapper, append a
context block to every model request (`context` is a list of strings), or
provide your own compaction summary by setting `summary`.

Hooks run in declaration order: global plugins first, then project plugins.
Yach's own permission check runs last on `before_tool_call`. Users can turn
off one of your hooks with `disable_hooks:` in their `plugins.exs`.

A plugin that declares hooks gates the session. Until it is ready, tool calls
and model requests fail instead of running without your checks.

## Listeners

Listeners implement `Yach.Listener` and run after something happened. They
cannot change or stop anything, and their return value is ignored. Use them
to react to events, usually by updating the status line:

```elixir
defmodule HelloYach.ContextMeter do
  @behaviour Yach.Listener

  @impl true
  def call("turn_finished", %{"context_tokens" => tokens}, context) when is_integer(tokens) do
    Yach.UI.segment(context, "ctx", "ctx #{div(tokens, 1000)}k", color: :cyan, align: :right)
  end

  def call(_event, _payload, _context), do: :ok
end
```

The events are `session_started`, `turn_finished`, `model_changed` and
`tool_call_finished`; `Yach.Listener` documents each payload.

Listeners run concurrently, so two of them can see events out of order. Work
from current state, not from the order events arrive in. A listener that
crashes or times out is only logged.

`session_started` is the place to set initial status-line segments. It fires
when the session server starts and again when your plugin becomes ready while
the session is running, for example after a restart.

## Talking to the user

`Yach.UI` works from tools, commands, hooks and listeners:

- `Yach.UI.notify/2` shows a one-off notice in the transcript.
- `Yach.UI.segment/4` sets a piece of the status line. Segments are keyed per
  plugin, so you cannot overwrite another plugin's.
- `Yach.UI.panel/3` shows and updates one of your [panels](#panels).
- `Yach.UI.confirm/3`, `Yach.UI.input/3` and `Yach.UI.select/4` ask the user
  and wait for an answer. A declined confirm is `{:ok, false}`; no client,
  cancellation and timeouts are errors. Avoid them in listeners, since the
  listener timeout cuts them short.
- `Yach.UI.open_url/2` asks the client to open a link in the browser.

`Yach.SDK.Session.info/1` returns the session id, root session id, model and
working directory.

`Yach.SDK.Auth.credential/2` lends you a credential Yach holds, so you can
call a provider without asking the user for another key. `:chatgpt` is the
ChatGPT plan access token for `POST https://api.openai.com/v1/responses`
(requests must stream and set `store: false`), `:claude` is the Claude
Pro/Max plan token, and an API-key provider id such as `:openai` returns the
key from `/login` or the environment variable. Yach refreshes plan tokens, so
ask before each request instead of keeping one. Without a sign-in it returns
an error such as `{:error, %Yach.Error.Provider.ChatGPT{reason: :signed_out}}`,
and `{:error, :not_found}` when no key is set.

## The context

Every callback gets a context map. Only these keys cross to your node:
`session_id`, `cwd`, `tool_call_id` (tools only), `server`, `model`,
`source` (your plugin id, which `Yach.UI` uses to attribute what you show),
`settings` (the current values of your [settings](#settings)),
and for a team member `ui_server` and `handle`, which let `Yach.UI` ask the
user through the root session. Pass the whole map to `Yach.UI`,
`Yach.SDK.Session` and `Yach.SDK.Auth` rather than picking it apart.

## Settings

`settings:` lists values the user can change from `/plugins` or `/settings`
without touching your code:

```elixir
settings: [
  %{key: "greeting", type: :string, default: "Hello", doc: "how /hello greets"},
  %{key: "max_lines", type: :pos_integer, default: 1000, doc: "largest file counted"},
  %{key: "style", type: {:enum, ["short", "long"]}, default: "short", doc: "answer length"},
  %{key: "wait", type: :duration, default: "30s", doc: "how long to wait for the API"},
  %{key: "token", type: :secret, doc: "API token"}
]
```

A `key` is lowercase letters, digits and underscores. The types are
`:boolean`, `:pos_integer`, `:non_neg_integer`, `:fraction` (between 0 and
1), `:duration`, `:duration_or_zero`, `:model`, `:string`, `:secret` and
`{:enum, [values]}`. Write a `default` the way a user would type it, so a
duration is `"30s"`. A default that is not a value of its type fails the
install. Without a default the setting is `nil` until the user sets it.

Read the current values from the context, keyed by `key`:

```elixir
def call(_args, context) do
  Yach.UI.notify(context, "#{context.settings["greeting"]} from hello_yach")
end
```

Every call gets fresh values, so a change applies on the next one. Durations
arrive in milliseconds. Settings only exist in callbacks: a process your
application starts on its own does not see them.

A `:secret` is stored in the user's OS keychain, takes no default and is
entered in a masked dialog. It arrives in `context.settings` as a plain
string, or `nil` when unset, so do not log the context.

## Panels

`panels:` declares status boards your plugin brings, drawn above the input
like the model's own [panels](panels.md). Each one is a structure with a
`name`, a `title`, an optional `instruction` for the model, 1 to 12 typed
`fields`, and `writers`, which says who may set its values:

```elixir
panels: [
  %{
    name: "build",
    title: "CI build",
    instruction: "Note what the failing job needs.",
    writers: :both,
    fields: [
      %{name: "state", type: :status},
      %{name: "jobs", type: :progress},
      %{name: "note", type: :text}
    ]
  }
]
```

The field types and limits are those of the `panel` tool, listed in the
[panels guide](panels.md#structures). `writers` is `:plugin` (the default),
`:model` or `:both`. A panel that breaks the rules fails the install.

In a session your panel is named `<plugin id>/<name>`, here
`hello_yach/build`, so it never collides with another one. Show it and set
values with `Yach.UI.panel/3`, for example from a `session_started`
listener. Values use the `panel` tool's shape, with string keys:

```elixir
Yach.UI.panel(context, "build", %{"state" => "pending", "jobs" => %{"current" => 0, "total" => 4}})
```

The first call activates the panel. Fields you leave out keep their values,
and `nil` clears one. An empty map only activates the panel, and `nil`
instead of a map removes it. Setting values needs `writers` to be `:plugin`
or `:both`. Errors come back as `{:error, message}`.

The model and the user can activate your panels too, from the `panel` tool
and `/panels`. The model may set values only when `writers` is `:model` or
`:both`, and only those panels are described in its system prompt.

While your plugin is stopped or restarting, its panels are hidden. They come
back with their last values once it is ready again, also after `/resume`.

## Skills and agents

`skills:` and `agents:` list directories relative to your project root. Skill
directories hold folders with a `SKILL.md`; agent directories hold agent
definition files. Both use the same format as user skills and agents (see
[Agents](agents.md)):

```
hello_yach/
  skills/
    release-notes/
      SKILL.md
```

Yach copies them into the artifact at install time. Paths must stay inside
the project and may not contain symlinks. Plugin skills and agents rank below
the user's own: project, then home, then plugins.

## Try it locally

Add the plugin by path and start a session (from a checkout, use
`mix yach plugins ...` and `mix yach`):

```sh
yach plugins add hello_yach --path ~/code/hello_yach
yach
```

`/plugins` lists `hello_yach (global): ready`. The command wrote this to
`~/.yach/plugins.exs`, which you can also edit by hand:

```elixir
%{plugins: [{:hello_yach, [path: "/home/you/code/hello_yach"]}]}
``` Try `/hello`, ask the
model to count the lines of `mix.exs`, or ask it to force push.

After changing the code, rebuild with `yach plugins update hello_yach`, then
run `/plugins reload` in a running session. Path sources and the compiled
code of path dependencies are fingerprinted, so every change produces a
fresh artifact. `/plugins restart hello_yach` restarts the node without
rebuilding.

## Testing

Your callbacks are plain modules, so test them with ExUnit by calling them
directly with a context map:

```elixir
test "counts lines" do
  context = %{session_id: "s1", cwd: File.cwd!(), tool_call_id: "c1", server: nil}
  assert {:ok, "mix.exs: " <> _} = HelloYach.CountLines.call(%{"path" => "mix.exs"}, context)
end

test "refuses force pushes" do
  payload = %{"tool" => "bash", "call_id" => "c1", "arguments" => %{"command" => "git push -f"}}
  assert {:deny, _} = HelloYach.NoForcePush.call("before_tool_call", payload, %{})
end
```

Without a `server` in the context, `Yach.UI.notify/2`, `Yach.UI.segment/4`
and `Yach.UI.panel/3` do nothing and return `:ok`, and the interactive calls return
`{:error, :no_session}`. That keeps command and listener tests simple.

## Versions

The host checks two versions at install time: the SDK version, which must
match `~> 0.1.0`, and the wire protocol version (`Yach.SDK.wire_version/0`).
A plugin built against an SDK the host does not speak is refused with a
message saying which one. The wire version is checked again every time the
node boots, so a plugin installed by an older Yach keeps working until the
protocol changes, and then asks for `yach plugins update`.
