defmodule YachTui.Pastes do
  @moduledoc """
  Short placeholders for pasted content in the input box, so a long paste does
  not bury the prompt.

  A paste with a line break or over #{200} characters goes in as
  `[text #1 (120 tokens)]`, and one that names an existing image file (as a
  dropped file does) as `[image #1]`. The map from placeholder to the pasted
  text lives in the model; `expand/2` puts the pasted text back before the
  prompt is sent. A placeholder edited by hand is plain text from then on.
  """

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Widgets.Textarea
  alias Yach.Prompt.Images
  alias YachTui.UsageView

  @max_inline 200

  @type t :: %{String.t() => String.t()}

  @doc """
  The text to insert for pasted `content` and `pastes` with its placeholder
  added. Short single-line text that is not an image path goes in unchanged.
  """
  @spec collapse(t(), String.t(), Path.t() | nil) :: {String.t(), t()}
  def collapse(pastes, content, cwd) do
    cond do
      image?(content, cwd) ->
        add(pastes, "[image ##{count(pastes, "[image") + 1}]", content)

      String.contains?(content, "\n") or String.length(content) > @max_inline ->
        text(pastes, content)

      true ->
        {content, pastes}
    end
  end

  @doc "`text` with every placeholder replaced by the pasted text it stands for."
  @spec expand(String.t(), t()) :: String.t()
  def expand(text, pastes) do
    Enum.reduce(pastes, text, fn {marker, content}, text ->
      String.replace(text, marker, content)
    end)
  end

  @doc """
  The cells of `area`, the inside of the input box, that show placeholders in
  `value`, as one-row rects. The layout comes from drawing `value` into a
  headless terminal, so it matches the textarea's wrapping. Empty when the
  text overflows `area`, since the textarea's scroll offset is not known.
  """
  @spec cells(String.t(), t(), Rect.t()) :: [Rect.t()]
  def cells(_value, pastes, _area) when map_size(pastes) == 0, do: []

  def cells(value, pastes, %Rect{width: width, height: height} = area)
      when width > 0 and height > 0 do
    case marked(value, pastes) do
      [] -> []
      marked -> value |> layout(width, height + 1) |> runs(marked, area, height)
    end
  end

  def cells(_value, _pastes, _area), do: []

  defp text(pastes, content) do
    tokens = content |> byte_size() |> div(4) |> max(1) |> UsageView.format_tokens()
    add(pastes, "[text ##{count(pastes, "[text") + 1} (#{tokens} tokens)]", content)
  end

  defp add(pastes, marker, content), do: {marker, Map.put(pastes, marker, content)}

  defp count(pastes, prefix), do: Enum.count(Map.keys(pastes), &String.starts_with?(&1, prefix))

  defp image?(_content, nil), do: false

  defp image?(content, cwd) do
    path =
      case String.trim(content) do
        <<q, rest::binary>> when q in [?", ?'] -> String.trim_trailing(rest, <<q>>)
        path -> String.replace(path, "\\ ", " ")
      end

    not String.contains?(path, "\n") and Images.media_type(path) != nil and
      File.regular?(Path.expand(path, cwd))
  end

  # Whether each non-whitespace character of `value`, in order, is part of a
  # placeholder; empty when no placeholder is in `value`.
  defp marked(value, pastes) do
    ranges =
      for marker <- Map.keys(pastes),
          {start, length} <- :binary.matches(value, marker),
          do: start..(start + length - 1)//1

    if ranges == [] do
      []
    else
      value
      |> String.graphemes()
      |> Enum.map_reduce(0, fn g, offset ->
        {{g, Enum.any?(ranges, &(offset in &1))}, offset + byte_size(g)}
      end)
      |> elem(0)
      |> Enum.reject(fn {g, _} -> String.trim(g) == "" end)
      |> Enum.map(&elem(&1, 1))
    end
  end

  # `{row, col}` of each non-whitespace character as the textarea draws
  # `value`. Wrapping only moves whitespace and line breaks, so the drawn
  # characters come in the same order as in `value`.
  defp layout(value, width, rows) do
    state = ExRatatui.textarea_new()
    ExRatatui.textarea_insert_str(state, value)
    terminal = ExRatatui.init_test_terminal(width, rows)
    widget = %Textarea{state: state, wrap_mode: :word_or_glyph}
    :ok = ExRatatui.draw(terminal, [{widget, %Rect{x: 0, y: 0, width: width, height: rows}}])

    for {line, row} <-
          terminal |> ExRatatui.get_buffer_content() |> String.split("\n") |> Enum.with_index(),
        {g, col} <- line |> String.graphemes() |> Enum.with_index(),
        String.trim(g) != "",
        do: {row, col}
  end

  defp runs(positions, marked, area, height) do
    if Enum.any?(positions, fn {row, _} -> row >= height end) do
      []
    else
      positions
      |> Enum.zip(marked)
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))
      |> Enum.chunk_while([], &chunk/2, &{:cont, Enum.reverse(&1), []})
      |> Enum.map(fn [{row, col} | _] = run ->
        {_, last} = List.last(run)
        %Rect{x: area.x + col, y: area.y + row, width: last - col + 1, height: 1}
      end)
    end
  end

  defp chunk(pos, []), do: {:cont, [pos]}

  defp chunk({row, col} = pos, [{row, prev} | _] = acc) when col <= prev + 2,
    do: {:cont, [pos | acc]}

  defp chunk(pos, acc), do: {:cont, Enum.reverse(acc), [pos]}
end
