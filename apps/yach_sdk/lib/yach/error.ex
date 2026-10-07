defmodule Yach.Error do
  @moduledoc "Categorized errors for session, tool, command, and provider failures."

  use Splode,
    error_classes: [
      invalid: Yach.Error.Invalid,
      tool: Yach.Error.Tool,
      command: Yach.Error.Command,
      provider: Yach.Error.Provider,
      plugin: Yach.Error.Plugin,
      hook: Yach.Error.Hook,
      unknown: Yach.Error.Unknown
    ],
    unknown_error: Yach.Error.Unknown.Unknown
end
