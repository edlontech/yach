defmodule YachTui.Picker do
  @moduledoc """
  A modal list of `{label, value}` items: sessions for `/resume`, persisted
  messages for `/fork`, models for `/models`, skills for `/skills`, MCP
  server status for `/mcp` and, one level down, the tools of one server
  (`server`) with their enabled state, and auth providers for `/login` and
  `/logout`.

  A label is a plain string or a styled `ExRatatui.Text`. Typing narrows
  `items` to labels whose text contains `query` (case-insensitive); `all`
  keeps the unfiltered list.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span

  @enforce_keys [:kind]
  defstruct [:kind, :server, items: [], all: [], query: "", selected: 0]

  @type label :: String.t() | Text.t()
  @type item :: {label(), term()}
  @type t :: %__MODULE__{
          items: [item()],
          all: [item()],
          query: String.t(),
          selected: non_neg_integer(),
          server: String.t() | nil,
          kind: :sessions | :messages | :models | :skills | :mcp | :mcp_tools | :login | :logout
        }

  @dim %Style{modifiers: [:dim]}
  @status %{
    ready: {"●", %Style{fg: :green}},
    starting: {"◐", %Style{fg: :yellow}},
    stopped: {"○", @dim},
    failed: {"✖", %Style{fg: :red}}
  }

  @doc "Builds a session picker from `Yach.Sessions.list/0`, keeping its order."
  @spec sessions([map()]) :: t()
  def sessions(sessions) do
    items =
      for s <- sessions do
        updated = Calendar.strftime(s.updated_at, "%Y-%m-%d %H:%M")
        {"#{String.slice(s.id, 0, 8)}  #{s.model}  #{updated}", s.id}
      end

    %__MODULE__{items: items, all: items, kind: :sessions}
  end

  @doc "Builds a fork picker from `YachTui.Transcript.fork_candidates/1`, selecting the newest."
  @spec messages([item()]) :: t()
  def messages(candidates) do
    %__MODULE__{
      items: candidates,
      all: candidates,
      selected: max(length(candidates) - 1, 0),
      kind: :messages
    }
  end

  @doc "Builds a model picker from `Yach.Models.available/0`, selecting `current` when listed."
  @spec models([%{spec: String.t(), name: String.t()}], String.t() | nil) :: t()
  def models(models, current) do
    items = for m <- models, do: {"#{m.spec}  #{m.name}", m.spec}
    selected = Enum.find_index(items, fn {_label, spec} -> spec == current end) || 0

    %__MODULE__{items: items, all: items, selected: selected, kind: :models}
  end

  @doc "Builds a skill picker sorted by name."
  @spec skills([Yach.Skill.t()]) :: t()
  def skills(skills) do
    items =
      skills
      |> Enum.sort_by(& &1.name)
      |> Enum.map(&{"#{&1.name}: #{&1.description}", &1.name})

    %__MODULE__{items: items, all: items, kind: :skills}
  end

  @doc """
  Builds the `/login` or `/logout` list from `Yach.Auth.ApiKey.providers/0`
  entries (plus ChatGPT), keeping their order; each value is the entry.
  """
  @spec providers(:login | :logout, [map()]) :: t()
  def providers(kind, providers) do
    items =
      for p <- providers do
        status = p.source && "(#{p.source |> to_string() |> String.replace("_", " ")})"
        {[p.name, p.env, status] |> Enum.reject(&is_nil/1) |> Enum.join("  "), p}
      end

    %__MODULE__{items: items, all: items, kind: kind}
  end

  @doc "Builds an MCP server list with a status icon, tool counts and warnings; each value is the server row."
  @spec mcp([Yach.MCP.Catalog.server_row()]) :: t()
  def mcp(servers) do
    items = for server <- servers, do: {server_label(server), server}
    %__MODULE__{items: items, all: items, kind: :mcp}
  end

  defp server_label(server) do
    {icon, style, status} =
      if server.enabled do
        {icon, style} = Map.fetch!(@status, server.status)
        {icon, style, server.status}
      else
        {"\u2298", @dim, :disabled}
      end

    head =
      [
        Span.new(icon <> " ", style: style),
        Span.new(server.id,
          style: %Style{modifiers: if(server.enabled, do: [:bold], else: [:dim])}
        ),
        Span.new("  #{server.scope}", style: @dim),
        Span.new("  #{status}", style: style),
        Span.new("  #{server.tool_count} tools"),
        server.disabled_count > 0 && Span.new(" (#{server.disabled_count} off)", style: @dim),
        server.lifecycle == :keep_alive && Span.new("  keep-alive", style: @dim),
        server.reason && Span.new("  #{server.reason}", style: %Style{fg: :red})
      ]
      |> Enum.filter(& &1)

    warnings =
      for warning <- server.warnings,
          do: Line.new([Span.new("  ⚠ #{warning}", style: %Style{fg: :yellow})])

    Text.new([Line.new(head) | warnings])
  end

  @doc "Builds the tool list of one MCP server; each value is the tool row itself."
  @spec mcp_tools(String.t(), [Yach.MCP.Catalog.tool_row()]) :: t()
  def mcp_tools(server, tools) do
    items = for tool <- tools, do: {tool_label(tool), tool}
    %__MODULE__{items: items, all: items, kind: :mcp_tools, server: server}
  end

  defp tool_label(%{enabled: true} = tool) do
    Text.new([
      Line.new([
        Span.new("[x] ", style: %Style{fg: :green}),
        Span.new(tool.name, style: %Style{modifiers: [:bold]}),
        Span.new("  #{tool.description}", style: @dim)
      ])
    ])
  end

  defp tool_label(tool) do
    Text.new([
      Line.new([
        Span.new("[ ] ", style: @dim),
        Span.new(tool.name, style: %Style{modifiers: [:dim, :crossed_out]}),
        Span.new("  #{tool.description}", style: @dim)
      ])
    ])
  end

  @doc "Flips the enabled state of the selected tool in a `:mcp_tools` picker."
  @spec toggle_tool(t()) :: t()
  def toggle_tool(%__MODULE__{kind: :mcp_tools} = picker) do
    case selected_value(picker) do
      nil ->
        picker

      tool ->
        tool = %{tool | enabled: not tool.enabled}

        replace =
          &for {label, v} <- &1,
               do: if(v.name == tool.name, do: {tool_label(tool), tool}, else: {label, v})

        %{picker | items: replace.(picker.items), all: replace.(picker.all)}
    end
  end

  @doc "The searchable text of a label."
  @spec plain(label()) :: String.t()
  def plain(label) when is_binary(label), do: label

  def plain(%Text{lines: lines}),
    do: Enum.map_join(lines, "\n", fn line -> Enum.map_join(line.spans, & &1.content) end)

  @spec move(t(), :up | :down) :: t()
  def move(picker, :up), do: %{picker | selected: max(picker.selected - 1, 0)}

  def move(picker, :down),
    do: %{picker | selected: min(picker.selected + 1, max(length(picker.items) - 1, 0))}

  @doc "Appends `text` to the filter; `:backspace` drops the last character."
  @spec filter(t(), String.t() | :backspace) :: t()
  def filter(picker, :backspace),
    do: refilter(%{picker | query: String.slice(picker.query, 0..-2//1)})

  def filter(picker, text), do: refilter(%{picker | query: picker.query <> text})

  defp refilter(%__MODULE__{query: ""} = picker), do: %{picker | items: picker.all, selected: 0}

  defp refilter(picker) do
    query = String.downcase(picker.query)
    items = Enum.filter(picker.all, fn {label, _} -> String.downcase(plain(label)) =~ query end)
    %{picker | items: items, selected: 0}
  end

  @spec selected_value(t()) :: term() | nil
  def selected_value(picker) do
    case Enum.at(picker.items, picker.selected) do
      {_label, value} -> value
      nil -> nil
    end
  end
end
