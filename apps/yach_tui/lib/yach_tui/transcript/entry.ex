defmodule YachTui.Transcript.Entry do
  @moduledoc """
  One transcript block: a user or assistant message, a reasoning block, a tool
  call with its result, a compaction marker, a loaded skill, or a notice.

  Compaction entries keep their collapsed label in `result`; skill entries keep
  the skill name in `text` and who loaded it (`:model` or `:user`) in `result`. A tool entry caches
  its result in `tail` as the line count and up to the last 200 lines, newest
  first, so rendering never splits the whole result again.

  A user entry keeps the pictures attached to its prompt, and a notice the
  pictures a tool returned, in `images` as decoded `ExRatatui.Widgets.Image`
  widgets with the rows each takes at the current width; `height` includes them.

  `height` memoizes the measured row count (0 for hidden reasoning), and `rows`
  the rows of each widget the entry's text renders as; `dirty?` marks text
  that changed without being re-measured yet.
  """

  defstruct id: nil,
            row_id: nil,
            kind: nil,
            text: "",
            tool_call: nil,
            result: nil,
            tail: nil,
            images: [],
            status: nil,
            started_at: nil,
            duration_ms: nil,
            expanded?: false,
            height: 1,
            rows: [1],
            dirty?: false

  @type kind :: :user | :assistant | :reasoning | :tool | :compaction | :skill | :notice
  @type status :: :pending | :ok | :error | :interrupted | nil
  @type t :: %__MODULE__{
          id: integer() | String.t() | nil,
          row_id: String.t() | nil,
          kind: kind(),
          text: String.t(),
          tool_call: Sycophant.ToolCall.t() | nil,
          result: String.t() | :model | :user | nil,
          tail: {pos_integer(), [String.t()]} | nil,
          images: [{ExRatatui.Widgets.Image.t(), non_neg_integer()}],
          status: status(),
          started_at: integer() | nil,
          duration_ms: non_neg_integer() | nil,
          expanded?: boolean(),
          height: non_neg_integer(),
          rows: [non_neg_integer()],
          dirty?: boolean()
        }
end
