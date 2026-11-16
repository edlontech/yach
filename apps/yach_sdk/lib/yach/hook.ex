defmodule Yach.Hook do
  @moduledoc """
  A blocking callback that runs before an action and may transform or deny it.

  `before_tool_call` receives `%{"tool", "call_id", "arguments"}` and may
  replace `"arguments"`. `before_model_request` receives
  `%{"system_prompt", "context", "history", "model", "tools"}` and may replace
  `"system_prompt"` and `"context"`. `before_compact` receives
  `%{"reason", "model", "history", "first_kept_id", "instructions", "summary"}`.
  Setting `"summary"` replaces the built-in summary; `"instructions"` steers it,
  and `{:deny, reason}` skips the compaction.

  `{:continue, changes}` returns only the fields to replace, for example
  `{:continue, %{"arguments" => new_arguments}}`. Every other field is
  read-only; a `changes` map that names one fails the action.

  `:ok` keeps the payload, `{:deny, reason}` stops the action, and `{:error,
  reason}`, a crash or a timeout also stop it. Hooks fail closed.
  """

  @callback call(event :: String.t(), payload :: map(), context :: map()) ::
              :ok | {:continue, map()} | {:deny, String.t()} | {:error, term()}

  @events [
    {"before_tool_call", ["arguments"]},
    {"before_model_request", ["system_prompt", "context"]},
    {"before_compact", ["summary", "instructions"]}
  ]

  @doc "The closed table of hook events."
  @spec events() :: [String.t()]
  def events, do: Enum.map(@events, &elem(&1, 0))

  @doc "The payload fields a `{:continue, changes}` may hold for `event`."
  @spec mutable_fields(String.t()) :: [String.t()]
  def mutable_fields(event), do: @events |> List.keyfind!(event, 0) |> elem(1)
end
