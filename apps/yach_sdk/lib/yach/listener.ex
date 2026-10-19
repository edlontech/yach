defmodule Yach.Listener do
  @moduledoc """
  A non-blocking callback that runs after a session event, to observe it.

  Unlike a `Yach.Hook`, a listener cannot change or stop what happened: its
  return value is ignored, and a crash, bad return or timeout is only logged
  by the host. Listeners run concurrently and may see events out of order (two
  parallel tool calls, or a tool call and the turn that contains it), so
  compute what you show from current state rather than from event order. The
  context carries `:server`, so `Yach.UI.segment/4` and `Yach.UI.notify/2`
  work; `Yach.UI.confirm/3` and `Yach.UI.input/3` are discouraged because the
  listener's timeout ends them.

  Payloads are string-keyed maps:

    * `session_started`: `%{"recovered" => boolean()}`, where `"recovered"`
      means the session has prior history. It reaches each listener once per
      plugin node lifetime per session: when the session server starts (new,
      resumed or recovered) or when the plugin becomes ready while the
      session runs, including after a restart. Set initial segments here.
    * `turn_finished`: `%{"turn_id", "outcome", "model", "usage",
      "context_tokens"}`. `"outcome"` is `"completed"`, `"error"`,
      `"cancelled"` or `"review_breaker"` (repeated auto-review denials), `"usage"` is the latest assistant usage map (or `%{}`) and
      `"context_tokens"` an integer or `nil`.
    * `model_changed`: `%{"model" => String.t()}`.
    * `tool_call_finished`: `%{"tool", "call_id", "ok"}`. `"tool"` is the name
      the model called (`mcp` for proxied MCP calls) and `"ok"` a boolean.
  """

  @events ~w(session_started turn_finished model_changed tool_call_finished)

  @callback call(event :: String.t(), payload :: map(), context :: map()) :: :ok

  @doc "The closed table of listener events."
  @spec events() :: [String.t()]
  def events, do: @events
end
