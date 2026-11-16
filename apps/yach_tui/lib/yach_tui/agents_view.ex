defmodule YachTui.AgentsView do
  @moduledoc """
  The `/agents-view` grid: one tile per live teammate, each with its own
  transcript, status and input box.

  Tiles follow the team roster: `add/3` takes members loaded by `YachTui.App`
  and `remove/2` drops stopped ones. `apply_event/3` updates the tile whose
  session sent the event and ignores the rest. `rects/2` lays the tiles out
  in a grid of `ceil(sqrt(n))` columns, the last row spreading its tiles
  across the full width; `YachTui.Model` sizes the transcripts with it and
  `YachTui.View` draws with it.

  Pure, except for each tile's `Textarea` NIF reference.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias YachTui.Transcript

  # Rows of a tile's bordered input box.
  @input_rows 3

  defstruct tiles: [], focused: 0, reasoning?: true

  @type tile :: %{
          session_id: String.t(),
          handle: String.t(),
          color: String.t() | nil,
          status: atom(),
          transcript: Transcript.t(),
          textarea: reference()
        }
  @type t :: %__MODULE__{tiles: [tile()], focused: non_neg_integer(), reasoning?: boolean()}

  @typedoc "A roster member with its session's status, history and a fresh textarea."
  @type loaded :: %{
          member: %{
            required(:handle) => String.t(),
            required(:session_id) => String.t(),
            required(:color) => String.t() | nil,
            optional(atom()) => term()
          },
          status: atom(),
          history: [Yach.Store.Message.t()],
          textarea: reference()
        }

  @doc "An empty grid whose transcripts show reasoning when `reasoning?`."
  @spec new(boolean()) :: t()
  def new(reasoning?), do: %__MODULE__{reasoning?: reasoning?}

  @doc "Session ids of the tiles."
  @spec session_ids(t()) :: [String.t()]
  def session_ids(view), do: Enum.map(view.tiles, & &1.session_id)

  @doc "The focused tile."
  @spec focused(t()) :: tile() | nil
  def focused(view), do: Enum.at(view.tiles, view.focused)

  @doc "Moves focus by `step` tiles, wrapping around."
  @spec cycle(t(), integer()) :: t()
  def cycle(%__MODULE__{tiles: []} = view, _step), do: view

  def cycle(view, step),
    do: %{view | focused: Integer.mod(view.focused + step, length(view.tiles))}

  @doc "Applies `fun` to the focused tile."
  @spec update_focused(t(), (tile() -> tile())) :: t()
  def update_focused(view, fun),
    do: %{view | tiles: List.update_at(view.tiles, view.focused, fun)}

  @doc "Appends tiles for `loaded` members, then fits every tile to `area`."
  @spec add(t(), [loaded()], Rect.t()) :: t()
  def add(view, loaded, area) do
    count = length(view.tiles) + length(loaded)
    slots = count |> rects(area) |> Enum.drop(length(view.tiles))

    tiles =
      Enum.zip_with(loaded, slots, fn %{member: member} = l, rect ->
        {width, viewport} = transcript_size(rect)

        %{
          session_id: member.session_id,
          handle: member.handle,
          color: member.color,
          status: l.status,
          textarea: l.textarea,
          transcript:
            l.history
            |> Transcript.from_history(width, viewport, l.status == :idle)
            |> Transcript.set_reasoning(view.reasoning?)
        }
      end)

    resize(%{view | tiles: view.tiles ++ tiles}, area)
  end

  @doc "Drops the tiles of `session_ids`, keeping focus in range."
  @spec remove(t(), [String.t()]) :: t()
  def remove(view, session_ids) do
    focused = focused(view)[:session_id]
    tiles = Enum.reject(view.tiles, &(&1.session_id in session_ids))

    index =
      Enum.find_index(tiles, &(&1.session_id == focused)) || min(view.focused, length(tiles) - 1)

    %{view | tiles: tiles, focused: max(index, 0)}
  end

  @doc "Fits every tile's transcript to its slot in `area`."
  @spec resize(t(), Rect.t()) :: t()
  def resize(view, area) do
    tiles =
      Enum.zip_with(view.tiles, rects(length(view.tiles), area), fn tile, rect ->
        {width, viewport} = transcript_size(rect)
        t = tile.transcript

        if {t.width, t.viewport} == {width, viewport},
          do: tile,
          else: %{tile | transcript: Transcript.resize(t, width, viewport)}
      end)

    %{view | tiles: tiles}
  end

  @doc """
  The slots of `count` tiles in `area`: `ceil(sqrt(count))` columns, rows
  filled left to right, and a short last row spread across the width.
  """
  @spec rects(non_neg_integer(), Rect.t()) :: [Rect.t()]
  def rects(0, _area), do: []

  def rects(count, area) do
    columns = ceil(:math.sqrt(count))

    1..count
    |> Enum.chunk_every(columns)
    |> then(fn rows -> Enum.zip(rows, split(area, :vertical, length(rows))) end)
    |> Enum.flat_map(fn {row, rect} -> split(rect, :horizontal, length(row)) end)
  end

  defp split(area, direction, count),
    do: Layout.split(area, direction, List.duplicate({:ratio, 1, count}, count))

  @doc "A tile's transcript and input rects inside its bordered `slot`."
  @spec parts(Rect.t()) :: {Rect.t(), Rect.t()}
  def parts(%Rect{} = slot) do
    inner = %Rect{
      x: slot.x + 1,
      y: slot.y + 1,
      width: max(slot.width - 2, 0),
      height: max(slot.height - 2, 0)
    }

    transcript_rows = max(inner.height - @input_rows, 0)

    {%Rect{inner | height: transcript_rows},
     %Rect{inner | y: inner.y + transcript_rows, height: inner.height - transcript_rows}}
  end

  defp transcript_size(slot) do
    {transcript, _input} = parts(slot)
    {transcript.width, transcript.height}
  end

  @doc """
  Applies a session event to the tile of its session; events from other
  sessions leave the view unchanged. `quiet?` marks the end of a burst, when
  streamed entries are measured.
  """
  @spec apply_event(t(), Yach.Event.t(), boolean()) :: t()
  def apply_event(view, %Yach.Event{session_id: id, type: type, data: data}, quiet?) do
    tiles =
      Enum.map(view.tiles, fn
        %{session_id: ^id} = tile -> tile |> event(type, data) |> measure(quiet?)
        tile -> tile
      end)

    %{view | tiles: tiles}
  end

  defp measure(tile, true), do: transcript(tile, &Transcript.measure_dirty/1)
  defp measure(tile, false), do: tile

  defp event(tile, :status_changed, %{status: status}), do: %{tile | status: status}

  defp event(tile, :message, %{message: row}),
    do: transcript(tile, &Transcript.replace_open(&1, row))

  defp event(%{status: :idle} = tile, delta, _data) when delta in [:text_delta, :reasoning_delta],
    do: tile

  defp event(tile, :text_delta, %{text: text}),
    do: transcript(tile, &Transcript.append_delta(&1, :assistant, text))

  defp event(tile, :reasoning_delta, %{text: text}),
    do: transcript(tile, &Transcript.append_delta(&1, :reasoning, text))

  defp event(tile, :tool_call_started, %{tool_call: call}),
    do: transcript(tile, &Transcript.tool_started(&1, call))

  defp event(tile, :tool_call_prepared, %{tool_call_id: id, arguments: arguments} = data),
    do: transcript(tile, &Transcript.tool_prepared(&1, id, data[:name], arguments))

  defp event(tile, :tool_call_finished, %{tool_call: call, result: result}),
    do: transcript(tile, &Transcript.tool_finished(&1, call, result))

  defp event(tile, :turn_finished, %{outcome: outcome}) do
    tile = transcript(tile, &Transcript.finalize_turn/1)

    case outcome do
      :cancelled -> transcript(tile, &Transcript.notice(&1, "cancelled"))
      :error -> transcript(tile, &Transcript.notice(&1, "turn failed"))
      _ -> tile
    end
  end

  defp event(tile, :error, %{error: error}),
    do: transcript(tile, &Transcript.error(&1, message(error)))

  defp event(tile, :ui_notify, %{text: text}),
    do: transcript(tile, &Transcript.notice(&1, text))

  defp event(tile, :skill_loaded, %{name: name, source: source}),
    do: transcript(tile, &Transcript.skill_loaded(&1, name, source))

  defp event(tile, _type, _data), do: tile

  defp transcript(tile, fun), do: %{tile | transcript: fun.(tile.transcript)}

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)
end
