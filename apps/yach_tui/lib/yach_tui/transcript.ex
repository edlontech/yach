defmodule YachTui.Transcript do
  @moduledoc """
  The on-screen conversation: entries derived from persisted history and live
  session events, each with a measured row height.

  The open entry is the trailing `:assistant` or `:reasoning` entry without a
  `row_id`; streamed deltas extend it until the persisted row replaces it.
  A reasoning entry opened by a delta starts expanded, so the block grows as
  the model thinks; toggling it folds it back to one line. Reasoning loaded
  from history starts folded. An entry is re-measured only when its text,
  `expanded?` or the width changes. `follow?` keeps the view pinned to the
  bottom until the user selects upward.

  User, assistant, reasoning, tool and skill entries each get their own background,
  one padding row above and below, and a blank gap row after them; a user
  entry opens with a rule that separates turns. An entry's `height` excludes
  the gap, while scrolling counts it. Assistant text and expanded reasoning render as markdown,
  except fenced code blocks: each renders as its own syntax-highlighted block on the code
  theme's background, labelled with its language, with the fence lines hidden.
  A collapsed tool entry keeps its header plus the tail of its result, while
  an expanded one adds the call arguments and up to 200 result lines.
  With `reasoning?`
  off, reasoning entries measure to height 0 and selection skips them.

  Images attached to a prompt render below its text, one list item each, as
  wide as the transcript and at most #{20} rows, through the image protocol the
  terminal supports (halfblocks otherwise). An image that fails to decode is
  listed in the text instead. Pictures a tool returned render the same way
  under a notice naming the tool, after that step's tool entries.
  """

  alias ExRatatui.Style
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.CodeBlock
  alias ExRatatui.Widgets.Markdown
  alias ExRatatui.Widgets.Paragraph
  alias Sycophant.Message.Content.Image
  alias Sycophant.Message.Content.Text
  alias Sycophant.Message.Content.Thinking
  alias Yach.Session.Compaction
  alias YachTui.Measure
  alias YachTui.Transcript.Entry
  alias YachTui.Transcript.Fences

  defstruct entries: [],
            selected: nil,
            scroll: 0,
            follow?: true,
            width: 0,
            viewport: 0,
            reasoning?: true

  @type t :: %__MODULE__{
          entries: [Entry.t()],
          selected: non_neg_integer() | nil,
          scroll: non_neg_integer(),
          follow?: boolean(),
          width: non_neg_integer(),
          viewport: non_neg_integer(),
          reasoning?: boolean()
        }

  @gap 1
  @boxed [:user, :assistant, :reasoning, :tool, :skill]
  @result_lines 200
  @image_rows 20
  @dim %Style{modifiers: [:dim]}

  # Truecolor backgrounds tuned for dark terminal themes.
  @user %Style{bg: {:rgb, 38, 46, 64}}
  @assistant %Style{bg: {:rgb, 28, 30, 34}}
  @reasoning %Style{fg: {:rgb, 160, 150, 175}, bg: {:rgb, 40, 32, 48}, modifiers: [:italic]}
  @tool_bg {:rgb, 30, 38, 34}
  # The background of CodeBlock's default base16-ocean.dark theme.
  @code %Style{bg: {:rgb, 43, 48, 59}}
  @code_label %Style{fg: {:rgb, 101, 115, 126}}
  @skill %Style{fg: {:rgb, 222, 196, 132}, bg: {:rgb, 44, 38, 26}}
  @error %Style{fg: :white, bg: {:rgb, 150, 30, 30}}
  @error_block %Block{padding: {1, 1, 0, 0}}
  @padded %Block{padding: {1, 1, 1, 1}}
  @turn_rule %Block{
    borders: [:top],
    border_style: %Style{bg: :reset, modifiers: [:dim]},
    padding: {1, 1, 1, 1}
  }

  @doc """
  Builds the transcript from persisted history. Tool calls without a result
  are shown as interrupted when the session is `idle?`; otherwise they are
  still running and stay pending.
  """
  @spec from_history(
          [Yach.Store.Message.t()],
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) :: t()
  def from_history(rows, width, viewport, idle?) do
    t = %__MODULE__{width: width, viewport: viewport}

    entries =
      rows
      |> Enum.reduce([], &history_entry/2)
      |> Enum.reverse()
      |> Enum.map(fn
        %Entry{kind: :tool, status: :pending} = e when idle? ->
          measure(%{e | status: :interrupted}, t)

        e ->
          measure(e, t)
      end)

    follow(%{t | entries: entries})
  end

  @doc "Shows or hides reasoning entries. A hidden selected entry clears the selection."
  @spec set_reasoning(t(), boolean()) :: t()
  def set_reasoning(t, on?) do
    t = %{t | reasoning?: on?}

    entries =
      Enum.map(t.entries, fn
        %Entry{kind: :reasoning} = e -> measure(e, t)
        e -> e
      end)

    t = %{t | entries: entries}

    case t.selected && Enum.at(entries, t.selected) do
      %Entry{height: 0} -> follow(%{t | selected: nil, follow?: true})
      _ -> scroll_into_view(t)
    end
  end

  @doc """
  Appends streamed text to the open entry of `kind`, opening one if needed.
  The entry is only marked dirty; `measure_dirty/1` measures it.
  """
  @spec append_delta(t(), :assistant | :reasoning, String.t()) :: t()
  def append_delta(t, kind, text) do
    t = ensure_open(t, kind)
    {last, rest} = List.pop_at(t.entries, -1)
    follow(%{t | entries: rest ++ [%{last | text: last.text <> text, dirty?: true}]})
  end

  @doc "Measures every dirty entry."
  @spec measure_dirty(t()) :: t()
  def measure_dirty(t) do
    entries =
      Enum.map(t.entries, fn
        %Entry{dirty?: true} = e -> measure(e, t)
        e -> e
      end)

    follow(%{t | entries: entries})
  end

  @doc """
  Applies a persisted row: user rows append an entry, assistant rows replace
  the open streamed entry. Rows already shown and tool results are ignored.
  """
  @spec replace_open(t(), Yach.Store.Message.t()) :: t()
  def replace_open(t, %{id: id, message: message} = row) do
    cond do
      Enum.any?(t.entries, &(&1.row_id == id)) -> t
      message.metadata["meter"] -> t
      message.role == :user -> append(t, user_entry(row))
      message.role == :assistant -> replace_assistant(t, id, assistant_text(message.content))
      true -> t
    end
  end

  @doc """
  Appends a pending tool entry for a started call. A call already shown,
  because history loaded after the event was queued, keeps its one entry.
  """
  @spec tool_started(t(), Sycophant.ToolCall.t()) :: t()
  def tool_started(t, %{id: id} = call) do
    now = System.monotonic_time(:millisecond)

    if Enum.any?(t.entries, &match?(%Entry{kind: :tool, tool_call: %{id: ^id}}, &1)),
      do: update_tool(t, id, &%{&1 | started_at: &1.started_at || now}),
      else: append(t, %{tool_entry(call) | started_at: now})
  end

  @doc "Records a finished call's result, status and duration."
  @spec tool_finished(t(), Sycophant.ToolCall.t(), {:ok, String.t()} | {:error, Exception.t()}) ::
          t()
  def tool_finished(t, call, result) do
    {status, text} =
      case result do
        {:ok, text} -> {:ok, text}
        {:error, %Yach.Error.Tool.Interrupted{} = e} -> {:interrupted, Exception.message(e)}
        {:error, e} -> {:error, Exception.message(e)}
      end

    update_tool(t, call.id, fn e ->
      duration = e.started_at && System.monotonic_time(:millisecond) - e.started_at
      %{e | status: status, result: text, tail: tail(text), duration_ms: duration}
    end)
  end

  @doc """
  Shows the tool a hook-approved call actually runs (the inner tool of an
  `mcp` proxy call) and the effective arguments it runs with. A `nil` name
  keeps the requested one.
  """
  @spec tool_prepared(t(), String.t(), String.t() | nil, map()) :: t()
  def tool_prepared(t, call_id, name, arguments) do
    update_tool(t, call_id, fn e ->
      %{e | tool_call: %{e.tool_call | name: name || e.tool_call.name, arguments: arguments}}
    end)
  end

  @doc "Ends a turn: measures pending entries."
  @spec finalize_turn(t()) :: t()
  def finalize_turn(t), do: t |> measure_dirty() |> scroll_into_view()

  @doc "Appends a system notice."
  @spec notice(t(), String.t()) :: t()
  def notice(t, text), do: append(t, new(:notice, text))

  @doc "Appends an error notice, shown on a red background."
  @spec error(t(), String.t()) :: t()
  def error(t, text), do: append(t, new(:notice, text, status: :error))

  @doc "Drops the open streamed entries, whose text a failed request discarded."
  @spec drop_open(t()) :: t()
  def drop_open(t) do
    entries =
      t.entries
      |> Enum.reverse()
      |> Enum.drop_while(&(&1.kind in [:assistant, :reasoning] and &1.row_id == nil))
      |> Enum.reverse()

    selected = if t.selected && t.selected < length(entries), do: t.selected
    follow(%{t | entries: entries, selected: selected})
  end

  @doc "Appends a skill-loaded entry; `source` is who loaded it."
  @spec skill_loaded(t(), String.t(), :model | :user) :: t()
  def skill_loaded(t, name, source), do: append(t, new(:skill, name, result: source))

  @doc "Expands or collapses the selected entry."
  @spec toggle_selected(t()) :: t()
  def toggle_selected(%__MODULE__{selected: nil} = t), do: t

  def toggle_selected(t) do
    entry = Enum.at(t.entries, t.selected)
    entry = measure(%{entry | expanded?: not entry.expanded?}, t)
    scroll_into_view(%{t | entries: List.replace_at(t.entries, t.selected, entry)})
  end

  @doc """
  Moves the selection, skipping hidden entries. Moving up stops following the
  bottom; moving down past the last entry clears the selection and resumes
  following. `:top` and `:bottom` select the first and last shown entry.
  """
  @spec select(t(), :up | :down | :page_up | :page_down | :top | :bottom) :: t()
  def select(%__MODULE__{entries: []} = t, _direction), do: t

  def select(t, :top), do: move_to(t, 0, 1)
  def select(t, :bottom), do: move_to(t, length(t.entries) - 1, -1)

  def select(t, :up), do: move_to(t, (t.selected || length(t.entries)) - 1, -1)
  def select(%__MODULE__{selected: nil} = t, down) when down in [:down, :page_down], do: t
  def select(t, :down), do: move_to(t, t.selected + 1, 1)

  def select(t, :page_up) do
    from = t.selected || length(t.entries)
    move_to(t, from - page_steps(Enum.reverse(Enum.take(t.entries, from)), t.viewport), -1)
  end

  def select(t, :page_down),
    do: move_to(t, t.selected + page_steps(Enum.drop(t.entries, t.selected + 1), t.viewport), 1)

  @doc """
  The text of the selected entry: a message as written, a tool call's
  result, or `nil` when nothing is selected or the entry has no text.
  """
  @spec selected_text(t()) :: String.t() | nil
  def selected_text(%__MODULE__{selected: nil}), do: nil

  def selected_text(t) do
    case Enum.at(t.entries, t.selected) do
      %Entry{kind: :tool, result: result} when is_binary(result) and result != "" -> result
      %Entry{kind: kind, text: text} when kind != :tool and text != "" -> text
      _entry -> nil
    end
  end

  @doc """
  The viewport row where the selected entry starts, or `nil` when nothing is
  selected or its first row is scrolled out of view.
  """
  @spec selected_row(t()) :: non_neg_integer() | nil
  def selected_row(%__MODULE__{selected: nil}), do: nil

  def selected_row(t) do
    row = (t.entries |> Enum.take(t.selected) |> Enum.map(&span/1) |> Enum.sum()) - t.scroll
    if row in 0..(t.viewport - 1)//1, do: row
  end

  defp move_to(t, index, step) do
    cond do
      index >= length(t.entries) -> follow(%{t | selected: nil, follow?: true})
      index < 0 -> move_to(t, 0, 1)
      Enum.at(t.entries, index).height == 0 -> move_to(t, index + step, step)
      true -> scroll_into_view(%{t | selected: index, follow?: false})
    end
  end

  defp page_steps(entries, viewport) do
    entries
    |> Enum.scan(0, &(span(&1) + &2))
    |> Enum.take_while(&(&1 <= viewport))
    |> length()
    |> max(1)
  end

  defp scroll_into_view(%__MODULE__{selected: nil} = t), do: follow(t)

  defp scroll_into_view(t) do
    top = t.entries |> Enum.take(t.selected) |> Enum.map(&span/1) |> Enum.sum()
    bottom = top + Enum.at(t.entries, t.selected).height

    cond do
      top < t.scroll -> %{t | scroll: top}
      bottom > t.scroll + t.viewport -> %{t | scroll: min(top, bottom - t.viewport)}
      true -> t
    end
  end

  @doc """
  Scrolls to `offset` rows from the top, clamped to the content. Reaching the
  bottom resumes following new entries.
  """
  @spec scroll_to(t(), integer()) :: t()
  def scroll_to(t, offset) do
    bottom = max(total_height(t) - t.viewport, 0)
    scroll = offset |> max(0) |> min(bottom)
    %{t | scroll: scroll, follow?: scroll == bottom}
  end

  @doc "Scrolls by `delta` rows, clamped to the content."
  @spec scroll(t(), integer()) :: t()
  def scroll(t, delta), do: scroll_to(t, t.scroll + delta)

  @doc "Applies a new pane size, re-measuring every entry when the width changed."
  @spec resize(t(), non_neg_integer(), non_neg_integer()) :: t()
  def resize(t, width, viewport) do
    entries =
      if width == t.width,
        do: t.entries,
        else: Enum.map(t.entries, &measure(&1, %{t | width: width}))

    scroll_into_view(%{t | entries: entries, width: width, viewport: viewport})
  end

  @doc "Measures every entry again, after something that changes rendering."
  @spec remeasure(t()) :: t()
  def remeasure(t), do: scroll_into_view(%{t | entries: Enum.map(t.entries, &measure(&1, t))})

  @doc "Widgets with their heights, ready for a `WidgetList`; an entry's images follow its text."
  @spec items(t()) :: [{ExRatatui.widget(), non_neg_integer()}]
  def items(t), do: Enum.flat_map(t.entries, &entry_items(&1, t.width))

  defp entry_items(entry, width),
    do: Enum.zip(widgets_for(entry, width), entry.rows) ++ entry.images

  @doc """
  The transcript as a `WidgetList` scrolled to `scroll`, with a blank spacer
  item after each boxed entry and the selection mapped onto the spaced items.
  """
  @spec widget_list(t(), Style.t()) :: ExRatatui.Widgets.WidgetList.t()
  def widget_list(t, highlight_style) do
    groups =
      Enum.map(t.entries, fn entry ->
        items = entry_items(entry, t.width)

        if span(entry) > entry.height,
          do: items ++ [{%Paragraph{text: ""}, @gap}],
          else: items
      end)

    selected =
      t.selected && groups |> Enum.take(t.selected) |> Enum.map(&length/1) |> Enum.sum()

    %ExRatatui.Widgets.WidgetList{
      items: Enum.concat(groups),
      selected: selected,
      scroll_offset: t.scroll,
      highlight_style: highlight_style
    }
  end

  @doc "Persisted user and assistant messages as `{label, row_id}`, oldest first."
  @spec fork_candidates(t()) :: [{String.t(), String.t()}]
  def fork_candidates(t) do
    for %Entry{kind: kind, row_id: id, text: text} <- t.entries,
        kind in [:user, :assistant] and id != nil,
        do: {"#{kind}  #{text |> first_line() |> String.slice(0, 60)}", id}
  end

  defp update_tool(t, call_id, fun) do
    entries =
      Enum.map(t.entries, fn
        %Entry{kind: :tool, tool_call: %{id: ^call_id}} = e -> measure(fun.(e), t)
        e -> e
      end)

    follow(%{t | entries: entries})
  end

  defp replace_assistant(t, id, text) do
    case {List.last(t.entries), text} do
      {%Entry{kind: :assistant, row_id: nil}, ""} ->
        follow(%{t | entries: Enum.drop(t.entries, -1)})

      {%Entry{kind: :assistant, row_id: nil} = open, text} ->
        open = measure(%{open | text: text, row_id: id}, t)
        follow(%{t | entries: Enum.drop(t.entries, -1) ++ [open]})

      {_last, ""} ->
        t

      {_last, text} ->
        append(t, new(:assistant, text, row_id: id))
    end
  end

  defp user_entry(%{id: id, message: %{metadata: %{"job" => job}} = message})
       when is_map(job) do
    header =
      message.content |> first_line() |> String.trim_leading("[") |> String.trim_trailing("]")

    new(:notice, header, row_id: id)
  end

  defp user_entry(%{id: id, message: %{metadata: %{"budget" => true}} = message}),
    do: new(:notice, message.content, row_id: id)

  defp user_entry(%{id: id, message: %{metadata: %{"tool_images" => _}} = message}) do
    caption =
      message |> user_text() |> String.trim_leading("[") |> String.trim_trailing("]")

    {images, broken} = images(message.content, nil)
    new(:notice, Enum.join([caption | broken], "\n"), row_id: id, images: images)
  end

  defp user_entry(%{id: id, message: message} = row) do
    if Compaction.marker?(row) do
      %{"reason" => reason, "tokens_before" => tokens} = message.metadata["compaction"]
      token_label = if tokens == nil, do: "", else: ", ~#{round(tokens / 1000)}k tokens"
      label = "context compacted (#{reason}#{token_label})"
      new(:compaction, message.content, row_id: id, result: label)
    else
      {images, broken} = images(message.content, @user.bg)
      new(:user, Enum.join([user_text(message) | broken], "\n"), row_id: id, images: images)
    end
  end

  defp user_text(%{metadata: %{"skills" => [_ | _] = names, "prompt" => prompt}}),
    do: "[skill: #{Enum.join(names, ", ")}] #{prompt}"

  defp user_text(%{content: parts}) when is_list(parts), do: assistant_text(parts)
  defp user_text(message), do: message.content || ""

  # The image parts as decoded widgets (rows are set by measure) and a
  # placeholder line for each that fails to decode.
  defp images(parts, background) when is_list(parts) do
    decoded =
      for %Image{data: data, media_type: media} <- parts do
        with {:ok, bytes} <- Base.decode64(data || ""),
             {:ok, widget} <- ExRatatui.Image.new(bytes, background: background) do
          {widget, 0}
        else
          _ -> "[image #{media}, #{div(byte_size(data || "") * 3, 4 * 1024)} kB]"
        end
      end

    Enum.split_with(decoded, &is_tuple/1)
  end

  defp images(_text, _background), do: {[], []}

  defp assistant_text(nil), do: ""
  defp assistant_text(text) when is_binary(text), do: text

  defp assistant_text(parts) when is_list(parts) do
    Enum.map_join(parts, fn
      %Text{text: text} -> text
      _part -> ""
    end)
  end

  defp reasoning_text(parts) when is_list(parts) do
    for(
      %Thinking{} = part <- parts,
      text = part.text || part.summary,
      text not in [nil, ""],
      do: text
    )
    |> Enum.join("\n\n")
  end

  defp reasoning_text(_content), do: ""

  defp ensure_open(t, kind) do
    case List.last(t.entries) do
      %Entry{kind: ^kind, row_id: nil} ->
        t

      _ ->
        entry = new(kind, "", expanded?: kind == :reasoning)
        %{t | entries: t.entries ++ [measure(entry, t)]}
    end
  end

  defp append(t, entry), do: follow(%{t | entries: t.entries ++ [measure(entry, t)]})

  # The model's context meter; the footer already shows it to the user.
  defp history_entry(%{message: %{metadata: %{"meter" => true}}}, acc), do: acc

  defp history_entry(%{message: %{role: :user}} = row, acc),
    do: [user_entry(row) | acc]

  defp history_entry(%{id: id, message: %{role: :assistant} = message}, acc) do
    acc =
      Enum.reduce(
        [reasoning: reasoning_text(message.content), assistant: assistant_text(message.content)],
        acc,
        fn
          {_kind, ""}, acc -> acc
          {kind, text}, acc -> [new(kind, text, row_id: id) | acc]
        end
      )

    Enum.reduce(message.tool_calls || [], acc, &[tool_entry(&1) | &2])
  end

  defp history_entry(%{message: %{role: :tool_result} = message}, acc) do
    Enum.map(acc, fn
      %Entry{kind: :tool, tool_call: %{id: id}} = e when id == message.tool_call_id ->
        %{
          e
          | result: message.content,
            tail: tail(message.content),
            status: status(message.metadata["status"])
        }

      e ->
        e
    end)
  end

  defp history_entry(_row, acc), do: acc

  defp status("ok"), do: :ok
  defp status("error"), do: :error
  defp status(_), do: :interrupted

  defp new(kind, text, fields \\ []),
    do: struct!(Entry, [id: System.unique_integer([:positive]), kind: kind, text: text] ++ fields)

  defp tool_entry(call), do: new(:tool, "", id: call.id, tool_call: call, status: :pending)

  defp measure(%Entry{kind: :reasoning} = entry, %__MODULE__{reasoning?: false}),
    do: %{entry | height: 0, rows: [], dirty?: false}

  defp measure(entry, %__MODULE__{width: width}) when width > 0 do
    rows = entry |> widgets_for(width) |> Enum.map(&widget_height(&1, width))
    images = Enum.map(entry.images, fn {widget, _rows} -> {widget, image_rows(widget, width)} end)
    image_rows = images |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    %{entry | height: Enum.sum(rows) + image_rows, rows: rows, images: images, dirty?: false}
  end

  defp measure(entry, _t), do: %{entry | dirty?: false}

  # Measure trims trailing blank rows, so measure without the bottom padding and add it back.
  defp widget_height(%{block: %Block{padding: {l, r, t, b}} = block} = widget, width) when b > 0,
    do: Measure.height(%{widget | block: %{block | padding: {l, r, t, 0}}}, width) + b

  defp widget_height(widget, width), do: Measure.height(widget, width)

  # Rows a picture needs at the transcript width, with cells about twice as tall as wide.
  defp image_rows(widget, width) do
    {px_width, px_height} = ExRatatui.Image.dimensions(widget)
    rows = if px_width > 0, do: ceil(px_height * width / (2 * px_width)), else: 1
    rows |> max(1) |> min(@image_rows)
  end

  defp follow(%__MODULE__{follow?: false} = t), do: t

  defp follow(t), do: %{t | scroll: max(total_height(t) - t.viewport, 0)}

  @doc "Total rendered height of every entry and its gap, in rows."
  @spec total_height(t()) :: non_neg_integer()
  def total_height(t), do: t.entries |> Enum.map(&span/1) |> Enum.sum()

  defp span(%Entry{height: 0}), do: 0
  defp span(%Entry{kind: kind, height: height}) when kind in @boxed, do: height + @gap
  defp span(%Entry{height: height}), do: height

  defp widgets_for(%Entry{kind: :assistant, text: text}, _width),
    do: markdown_widgets(text, @assistant)

  defp widgets_for(%Entry{kind: :reasoning, expanded?: true, text: text}, _width),
    do: markdown_widgets("\u25be thinking\n\n" <> text, @reasoning)

  defp widgets_for(entry, width), do: [widget_for(entry, width)]

  defp markdown_widgets(text, style) do
    text
    |> Fences.split()
    |> Enum.map(fn
      {:prose, prose} ->
        %Markdown{content: prose, style: style, block: @padded}

      {:code, language, code} ->
        %CodeBlock{
          content: code,
          language: language,
          style: @code,
          block: code_block(language),
          wrap: true
        }
    end)
  end

  # The language label takes the top row; block titles ignore padding, so it is indented by hand.
  defp code_block(nil), do: %Block{padding: {2, 2, 1, 1}}

  defp code_block(language),
    do: %Block{title: "  " <> language, title_style: @code_label, padding: {2, 2, 0, 1}}

  defp widget_for(%Entry{kind: :user, text: text}, _width),
    do: %Paragraph{text: "> " <> text, style: @user, block: @turn_rule, wrap: true}

  defp widget_for(%Entry{kind: :reasoning, expanded?: false, text: text}, width),
    do: %Paragraph{
      text: truncate("▸ thinking: " <> last_line(text), width - 2),
      style: @reasoning,
      block: @padded
    }

  defp widget_for(%Entry{kind: :compaction, expanded?: false, result: label}, width),
    do: %Paragraph{text: truncate("▸ " <> label, width), style: @dim}

  defp widget_for(%Entry{kind: :compaction, text: text}, _width),
    do: %Paragraph{text: "▾ context compacted\n" <> text, style: @dim, wrap: true}

  defp widget_for(%Entry{kind: :tool, expanded?: false} = e, width) do
    %Paragraph{
      text: truncate("▸ " <> tool_header(e), width - 2) <> result_preview(e.tail, width),
      style: tool_style(e),
      block: @padded,
      wrap: true
    }
  end

  defp widget_for(%Entry{kind: :tool} = e, _width) do
    args = Enum.map(e.tool_call.arguments, fn {k, v} -> "#{k}: #{format_arg(v)}" end)
    body = Enum.join(["▾ " <> tool_header(e) | args] ++ result_lines(e.tail), "\n")
    %Paragraph{text: body, style: tool_style(e), block: @padded, wrap: true}
  end

  defp widget_for(%Entry{kind: :skill, text: name, result: source}, width) do
    by = if source == :user, do: "by you", else: "by model"

    %Paragraph{
      text: truncate("◆ skill loaded  #{name}  #{by}", width - 2),
      style: @skill,
      block: @padded
    }
  end

  defp widget_for(%Entry{kind: :notice, status: :error, text: text}, _width),
    do: %Paragraph{text: text, style: @error, block: @error_block, wrap: true}

  defp widget_for(%Entry{kind: :notice, text: text}, _width),
    do: %Paragraph{text: text, style: @dim, wrap: true}

  defp tool_header(%Entry{tool_call: %{name: "todo", arguments: arguments}} = e),
    do: "todo #{todo_summary(arguments)}  #{tool_status(e)}"

  defp tool_header(%Entry{tool_call: call} = e),
    do: "#{call.name} #{summary(call.arguments)}  #{tool_status(e)}"

  defp summary(%{"path" => path}) when is_binary(path), do: path
  defp summary(%{"command" => command}) when is_binary(command), do: first_line(command)
  defp summary(arguments), do: inspect(arguments)

  defp todo_summary(%{"action" => "create", "subject" => subject}) when is_binary(subject),
    do: "create: " <> first_line(subject)

  defp todo_summary(%{"action" => "update", "id" => id, "status" => status})
       when is_integer(id) and is_binary(status),
       do: "update ##{id} \u2192 #{status}"

  defp todo_summary(%{"action" => action, "id" => id})
       when action in ["update", "get", "delete"] and is_integer(id),
       do: "#{action} ##{id}"

  defp todo_summary(%{"action" => action}) when is_binary(action), do: action
  defp todo_summary(_arguments), do: ""

  defp tool_style(%Entry{status: :pending}), do: %Style{fg: :yellow, bg: @tool_bg}
  defp tool_style(%Entry{status: :error}), do: %Style{fg: :light_red, bg: @tool_bg}
  defp tool_style(%Entry{status: :interrupted}), do: %Style{bg: @tool_bg, modifiers: [:dim]}
  defp tool_style(_entry), do: %Style{bg: @tool_bg}

  defp tool_status(%Entry{status: :pending}), do: "running…"
  defp tool_status(%Entry{status: :interrupted}), do: "interrupted"
  defp tool_status(%Entry{status: :ok, duration_ms: ms}), do: "✓" <> duration(ms)
  defp tool_status(%Entry{status: :error, duration_ms: ms}), do: "✗" <> duration(ms)

  defp duration(nil), do: ""
  defp duration(ms), do: " #{ms}ms"

  defp format_arg(value) when is_binary(value), do: value
  defp format_arg(value), do: inspect(value)

  defp tail(result) when is_binary(result) do
    lines = result |> String.trim_trailing() |> String.split("\n")
    {length(lines), lines |> Enum.take(-@result_lines) |> Enum.reverse()}
  end

  defp tail(_result), do: nil

  defp result_preview({_count, [""]}, _width), do: ""

  defp result_preview({count, newest}, width) do
    collapsed = Yach.Settings.get("tui.collapsed_result_lines")
    kept = newest |> Enum.take(collapsed) |> Enum.reverse() |> Enum.map(&truncate(&1, width - 2))
    hidden = count - length(kept)
    hint = if hidden > 0, do: ["… #{hidden} earlier lines"], else: []
    "\n" <> Enum.join(hint ++ kept, "\n")
  end

  defp result_preview(nil, _width), do: ""

  defp result_lines(nil), do: []

  defp result_lines({count, newest}) do
    lines = Enum.reverse(newest)
    hidden = count - length(lines)
    if hidden > 0, do: ["… #{hidden} earlier lines" | lines], else: lines
  end

  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd()
  defp last_line(text), do: text |> String.trim_trailing() |> String.split("\n") |> List.last()

  defp truncate(text, width) do
    if String.length(text) > width,
      do: String.slice(text, 0, max(width - 1, 0)) <> "…",
      else: text
  end
end
