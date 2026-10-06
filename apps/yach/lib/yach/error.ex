defmodule Yach.Error do
  @moduledoc "Categorized errors for session, tool, and provider failures."

  use Splode,
    error_classes: [
      invalid: Yach.Error.Invalid,
      tool: Yach.Error.Tool,
      provider: Yach.Error.Provider,
      unknown: Yach.Error.Unknown
    ],
    unknown_error: Yach.Error.Unknown.Unknown
end
