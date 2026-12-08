defmodule YachTui.Picker do
  @moduledoc """
  A filterable modal list of `{label, value}` items for terminal client commands.

  Shows sessions for `/resume` and, only
  those of the current project, `/sessions` (`project_sessions`), persisted
  messages for `/fork`, models for `/models`, skills for `/skill` (showing
  and toggling their enabled state), the session's tools for `/tools`, MCP
  server status for `/mcp` and, one level down, the tools of one server
  (`server`) with their enabled state, auth providers for `/login` and
  `/logout`, the team for `/agents`, background jobs for `/jobs` and, one
  level down, the output lines of one job (`job`), active panels and
  available structures for `/panels` and, one level down, the fields and actions of one
  panel (`panel`), plugins for `/plugins` and, one level down, what one plugin
  provides and its settings (`plugin`), and `Yach.Settings.list/0` for
  `/settings`.

  A label is a plain string or a styled `ExRatatui.Text`. Typing narrows
  `items` to labels whose text contains `query` (case-insensitive); `all`
  keeps the unfiltered list. The model list groups each provider's models
  under a coloured, non-selectable header row (`:header` value) that movement
  skips; providers are ordered by name, models by name within each provider.
  The settings list is split into tabs by key prefix (`tab`): with no query it
  shows the active tab, and a query searches every tab.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span

  @enforce_keys [:kind]
  defstruct [
    :kind,
    :server,
    :tab,
    :job,
    :panel,
    :plugin,
    panel_scopes: %{},
    items: [],
    all: [],
    query: "",
    selected: 0
  ]

  @type label :: String.t() | Text.t()
  @type item :: {label(), term()}
  @type t :: %__MODULE__{
          items: [item()],
          all: [item()],
          query: String.t(),
          selected: non_neg_integer(),
          server: String.t() | nil,
          tab: String.t() | nil,
          job: Yach.Session.Jobs.job() | nil,
          panel: Yach.Panel.t() | nil,
          plugin: Yach.Plugins.plugin() | nil,
          panel_scopes: %{optional(String.t()) => :global | :project},
          kind:
            :sessions
            | :project_sessions
            | :messages
            | :models
            | :skills
            | :tools
            | :mcp
            | :mcp_tools
            | :login
            | :logout
            | :agents
            | :jobs
            | :job_output
            | :panels
            | :panel
            | :plugins
            | :plugin
            | :settings
        }

  @dim %Style{modifiers: [:dim]}
  @bold %Style{modifiers: [:bold]}
  @status %{
    ready: {"●", %Style{fg: :green}},
    starting: {"◐", %Style{fg: :yellow}},
    stopped: {"○", @dim},
    failed: {"✖", %Style{fg: :red}},
    needs_auth: {"⚿", %Style{fg: :yellow}}
  }

  # Provider brand colours; providers not listed here cycle through @fallback_colors.
  @provider_colors %{
    "anthropic" => {:rgb, 215, 119, 87},
    "openai" => {:rgb, 116, 170, 156},
    "chatgpt" => {:rgb, 116, 170, 156},
    "claude" => {:rgb, 215, 119, 87},
    "google" => :light_blue,
    "xai" => :white,
    "mistral" => :light_red,
    "deepseek" => :light_blue,
    "meta" => :light_cyan
  }
  @fallback_colors [:cyan, :magenta, :light_green, :light_yellow, :light_blue, :light_red]
  @busy %Style{fg: :yellow}
  @agent_status %{
    generating: @busy,
    running_tools: @busy,
    compacting: @busy,
    waiting_slot: %Style{fg: :yellow, modifiers: [:dim]},
    asking: %Style{fg: :magenta, modifiers: [:bold]},
    idle: %Style{fg: :green},
    stopped: @dim
  }
  @prompt_preview 120

  @doc """
  Builds a session picker of `kind` from `Yach.Sessions.list/1`, keeping its
  order. Each row shows the short id, model and last update, then the first
  prompt on one line, cut to #{@prompt_preview} characters, so typing filters
  by it too.
  """
  @spec sessions([map()], :sessions | :project_sessions) :: t()
  def sessions(sessions, kind \\ :sessions) do
    items =
      for s <- sessions do
        updated = Calendar.strftime(s.updated_at, "%Y-%m-%d %H:%M")
        label = "#{String.slice(s.id, 0, 8)}  #{s.model}  #{updated}"
        {label <> prompt_preview(s[:first_prompt]), s.id}
      end

    %__MODULE__{items: items, all: items, kind: kind}
  end

  defp prompt_preview(nil), do: ""

  defp prompt_preview(prompt) do
    case prompt |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> ""
      line -> "  " <> String.slice(line, 0, @prompt_preview)
    end
  end

  @doc """
  Builds the team picker from `Yach.Team.roster/1`: a `"root"` row (value
  `:root`) first, then the members under an `active` header and an
  `idle / finished` header (idle or stopped), each section in spawn order and
  left out when empty. A member row reads
  `<handle> (<agent>) <status> $<cost>`, followed by `under <parent>` when
  its parent is not the root, with the handle in its agent's color and the
  status coloured by state; the value is the roster entry. Unpriced cost
  shows as `$-`, like the team widget.
  """
  @spec agents([map()]) :: t()
  def agents(roster) do
    items = agent_rows([:root | roster])
    %__MODULE__{items: items, all: items, kind: :agents}
  end

  defp agent_rows(values) do
    {root, members} = Enum.split_with(values, &(&1 == :root))
    {done, active} = Enum.split_with(members, &(&1.status in [:idle, :stopped]))
    root = for :root <- root, do: {Text.new([Line.new([Span.new("root", style: @bold)])]), :root}

    root ++
      agent_section("active", %Style{fg: :yellow, modifiers: [:bold]}, active) ++
      agent_section("idle / finished", %Style{modifiers: [:bold, :dim]}, done)
  end

  defp agent_section(_title, _style, []), do: []

  defp agent_section(title, style, members) do
    header = Text.new([Line.new([Span.new("#{title} (#{length(members)})", style: style)])])
    [{header, :header} | Enum.map(members, &{agent_label(&1), &1})]
  end

  defp agent_label(member) do
    under =
      if member.parent == :root,
        do: [],
        else: [Span.new("  under #{member.parent}", style: @dim)]

    Text.new([
      Line.new(
        [
          Span.new(member.handle, style: agent_color(member.color)),
          Span.new(" (#{member.agent}) ", style: @dim),
          Span.new(to_string(member.status),
            style: Map.get(@agent_status, member.status, %Style{})
          ),
          Span.new(" " <> money(member.usage.cost), style: @dim)
        ] ++ under
      )
    ])
  end

  defp agent_color(nil), do: @bold

  defp agent_color("#" <> hex) do
    {:ok, <<r, g, b>>} = Base.decode16(hex, case: :mixed)
    %Style{fg: {:rgb, r, g, b}, modifiers: [:bold]}
  end

  @doc """
  Builds the job list from `Yach.Session.Jobs.list/1`, newest first, each row
  showing the id, status with its age, kind and command summary; the value is
  the job.
  """
  @spec jobs([Yach.Session.Jobs.job()]) :: t()
  def jobs(jobs) do
    now = System.monotonic_time(:millisecond)
    items = for job <- Enum.reverse(jobs), do: {job_label(job, now), job}
    %__MODULE__{items: items, all: items, kind: :jobs}
  end

  defp job_label(job, now) do
    age = div(now - job.started_at, 1_000)

    {status, style} =
      case job.status do
        :running -> {"running #{age}s", %Style{fg: :yellow}}
        {:exit, 0} -> {"exit 0, #{age}s ago", %Style{fg: :green}}
        other -> {"#{Yach.Tools.Jobs.status_text(other)}, #{age}s ago", %Style{fg: :red}}
      end

    Text.new([
      Line.new([
        Span.new(job.id, style: @bold),
        Span.new("  " <> status, style: style),
        Span.new("  #{job.kind}  ", style: @dim),
        Span.new(job.summary)
      ])
    ])
  end

  @doc """
  Builds the output view of one job, a row per line with the last selected so
  the newest output shows. Values are line numbers.
  """
  @spec job_output(Yach.Session.Jobs.job()) :: t()
  def job_output(job) do
    lines = job.output |> String.trim_trailing("\n") |> String.split("\n")
    lines = if job.output == "", do: [], else: lines
    lines = if job.truncated?, do: ["[output truncated]" | lines], else: lines
    items = Enum.with_index(lines, 1)

    %__MODULE__{
      items: items,
      all: items,
      kind: :job_output,
      job: job,
      selected: max(length(items) - 1, 0)
    }
  end

  @doc """
  Builds the `/panels` list: the active panels first (value `{:active, panel}`),
  then a header and the available structures (value `{:structure, name}`),
  each tagged with its scope. `panel_scopes` tracks only deletable structures.
  With nothing to show, one non-selectable hint.
  """
  @spec panels([Yach.Panel.t()], [Yach.Panels.entry()]) :: t()
  def panels([], []) do
    items = [{"no panels; ask the model to define one", :header}]
    %__MODULE__{items: items, all: items, kind: :panels}
  end

  def panels(active, structures) do
    active_items =
      for %{"structure" => s} = panel <- active,
          do:
            {~s(#{s["title"]}  #{s["name"]}  updated by #{panel["updated_by"] || "-"}),
             {:active, panel}}

    structure_items =
      for %{structure: s, scope: scope} <- structures,
          do: {"#{s["title"]}  #{s["name"]}  #{scope}", {:structure, s["name"]}}

    header = if structure_items == [], do: [], else: [{"available structures", :header}]
    items = active_items ++ header ++ structure_items

    panel_scopes =
      for %{structure: s, scope: scope} <- structures, scope in [:global, :project], into: %{} do
        {s["name"], scope}
      end

    %__MODULE__{
      items: items,
      all: items,
      kind: :panels,
      panel_scopes: panel_scopes,
      selected: first_selectable(items)
    }
  end

  @doc """
  Builds the full view of one panel: a row per field as `label: value`; list
  items, bars and table rows (after the column headers) one per row indented,
  progress as its bar and numbers. Field rows use field names as values.
  Action rows follow the fields and use `{:action, name}`.
  """
  @spec panel(Yach.Panel.t()) :: t()
  def panel(%{"structure" => structure, "values" => values} = panel) do
    items =
      Enum.flat_map(structure["fields"], fn field ->
        name = field["name"]
        value = values[name]

        case {field["type"], value} do
          {"list", items} when is_list(items) and items != [] ->
            [{"#{field["label"]}:", name} | Enum.map(items, &{"  " <> &1, name})]

          {"bar_chart", bars} when is_list(bars) and bars != [] ->
            [
              {"#{field["label"]}:", name}
              | Enum.map(bars, &{"  #{&1["label"]} #{&1["value"]}", name})
            ]

          {"table", rows} when is_list(rows) ->
            [
              {"#{field["label"]}:", name}
              | Enum.map([field["columns"] | rows], &{"  " <> Enum.join(&1, " | "), name})
            ]

          _other ->
            [{"#{field["label"]}: #{panel_value(field, value)}", name}]
        end
      end)

    actions =
      for action <- Map.get(structure, "actions", []),
          do: {action["label"], {:action, action["name"]}}

    items = items ++ actions
    %__MODULE__{items: items, all: items, kind: :panel, panel: panel}
  end

  defp panel_value(_field, nil), do: "-"
  defp panel_value(%{"type" => "list"}, []), do: "(empty)"

  defp panel_value(%{"type" => "progress"}, %{"current" => current, "total" => total}),
    do: YachTui.PanelView.bar(current, total)

  defp panel_value(%{"type" => "number"} = field, n), do: "#{n}#{field["unit"]}"
  defp panel_value(%{"type" => "gauge"}, n), do: "#{n}%"
  defp panel_value(%{"type" => type}, []) when type in ~w(sparkline bar_chart), do: "(empty)"
  defp panel_value(%{"type" => "sparkline"}, points), do: Enum.join(points, " ")
  defp panel_value(_field, value), do: to_string(value)

  defp money(nil), do: "$-"
  defp money(cost) when cost < 1, do: "$" <> :erlang.float_to_binary(cost, decimals: 4)
  defp money(cost), do: "$" <> :erlang.float_to_binary(cost, decimals: 2)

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

  @doc """
  Builds a model picker from `Yach.Models.available/0`, which already drops
  providers without credentials: models are grouped under a coloured,
  non-selectable provider header, the providers ordered by name, and `current`
  is selected when listed.
  """
  @spec models([%{spec: String.t(), name: String.t()}], String.t() | nil) :: t()
  def models(models, current) do
    items = models |> Enum.map(&model_row/1) |> with_headers()
    selected = Enum.find_index(items, fn {_label, value} -> value == current end)

    %__MODULE__{
      items: items,
      all: items,
      selected: selected || first_selectable(items),
      kind: :models
    }
  end

  defp model_row(%{spec: spec, name: name}) do
    window = Yach.Models.context_window(spec)
    spans = [Span.new("  " <> name)] ++ window_span(window)
    {Text.new([Line.new(spans)]), spec}
  end

  defp window_span(nil), do: []
  defp window_span(tokens), do: [Span.new("  " <> human_tokens(tokens), style: @dim)]

  defp human_tokens(tokens) when tokens >= 1_000_000, do: "#{div(tokens, 1_000_000)}M"
  defp human_tokens(tokens), do: "#{div(tokens, 1_000)}k"

  defp with_headers(rows) do
    rows
    |> Enum.group_by(fn {_label, spec} -> provider_id(spec) end)
    |> Enum.sort_by(fn {id, _group} -> {provider_name(id), id} end)
    |> Enum.flat_map(fn {id, group} ->
      [header(id) | Enum.sort_by(group, fn {label, _spec} -> String.downcase(plain(label)) end)]
    end)
  end

  defp provider_id(spec), do: spec |> String.split(":", parts: 2) |> hd()

  defp header(id) do
    span = Span.new(provider_name(id), style: %Style{fg: provider_color(id), modifiers: [:bold]})
    {Text.new([Line.new([span])]), :header}
  end

  defp provider_name("chatgpt"), do: "ChatGPT"
  defp provider_name("claude"), do: "Claude"

  defp provider_name(id) do
    case Enum.find(LLMDB.providers(), &(Atom.to_string(&1.id) == id)) do
      %{name: name} when is_binary(name) -> name
      _ -> String.capitalize(id)
    end
  end

  defp provider_color(id) do
    Map.get_lazy(@provider_colors, id, fn ->
      Enum.at(@fallback_colors, :erlang.phash2(id, length(@fallback_colors)))
    end)
  end

  @doc """
  Builds a skill picker, most loaded first, then by name; each row shows its
  on/off state and its load counts from `Yach.Skills.load_stats/0`.
  """
  @spec skills([Yach.Skill.t()], %{String.t() => Yach.Store.skill_load_stats()}) :: t()
  def skills(skills, stats) do
    items =
      skills
      |> Enum.sort_by(&{-loads(stats[&1.name]), &1.name})
      |> Enum.map(&{skill_label(&1, stats[&1.name]), &1})

    %__MODULE__{items: items, all: items, kind: :skills}
  end

  # Stats come before the description, which the popup may clip at its width.
  defp skill_label(skill, stats) do
    {mark, name_style} =
      if skill.enabled,
        do: {Span.new("[x] ", style: %Style{fg: :green}), %Style{modifiers: [:bold]}},
        else: {Span.new("[ ] ", style: @dim), %Style{modifiers: [:dim, :crossed_out]}}

    Text.new([
      Line.new([
        mark,
        Span.new(skill.name, style: name_style),
        Span.new("  " <> load_text(stats), style: @dim),
        Span.new("  " <> one_line(skill.description), style: @dim)
      ])
    ])
  end

  defp loads(nil), do: 0
  defp loads(stats), do: stats.model + stats.user

  defp load_text(nil), do: "never"

  defp load_text(stats) do
    ago =
      case DateTime.diff(DateTime.utc_now(), stats.last_at, :day) do
        0 -> "today"
        days -> "#{days}d ago"
      end

    "#{stats.model} model · #{stats.user} user · last #{ago}"
  end

  # Frontmatter descriptions may wrap; a span cannot hold newlines.
  defp one_line(text), do: text |> String.split(~r/\s+/, trim: true) |> Enum.join(" ")

  @doc """
  Builds the read-only tool list from `Yach.Plugins.entries/1` tools, sorted
  by name, each row showing the name and the first line of its description;
  the value is the tool spec.
  """
  @spec tools([Yach.Tool.Entry.t()]) :: t()
  def tools(entries) do
    items =
      entries
      |> Enum.map(& &1.spec)
      |> Enum.sort_by(& &1.name)
      |> Enum.map(&{spec_label(&1), &1})

    %__MODULE__{items: items, all: items, kind: :tools}
  end

  defp spec_label(spec) do
    summary = spec.description |> String.split("\n", parts: 2) |> hd() |> String.trim()

    Text.new([
      Line.new([
        Span.new(spec.name, style: @bold),
        Span.new("  " <> summary, style: @dim)
      ])
    ])
  end

  @doc """
  Builds the settings list from `Yach.Settings.list/0` entries, in schema
  order, opened on `tab` (a key prefix such as `"tools"`) or the first one.
  Each row shows a yellow dot when changed, the key, its value coloured by
  type (with the default when changed) and what it does, in aligned columns.
  Each value is the entry.
  """
  @spec settings([Yach.Settings.entry()], String.t() | nil) :: t()
  def settings(entries, tab \\ nil) do
    all = for entry <- entries, do: {entry.key <> "  " <> entry.doc, entry}
    tabs = Enum.uniq(Enum.map(entries, &section/1))
    tab = if tab in tabs, do: tab, else: List.first(tabs)
    refilter(%__MODULE__{all: all, kind: :settings, tab: tab})
  end

  @doc "The settings tabs in schema order, each with its count of changed settings."
  @spec setting_tabs(t()) :: [{String.t(), non_neg_integer()}]
  def setting_tabs(%__MODULE__{kind: :settings, all: all}) do
    all
    |> Enum.map(&elem(&1, 1))
    |> Enum.chunk_by(&section/1)
    |> Enum.map(fn [entry | _] = group -> {section(entry), Enum.count(group, & &1.modified?)} end)
  end

  @doc "Moves a settings picker to the next (`:right`) or previous (`:left`) tab, clearing the query."
  @spec switch_tab(t(), :left | :right) :: t()
  def switch_tab(%__MODULE__{kind: :settings} = picker, direction) do
    tabs = Enum.map(setting_tabs(picker), &elem(&1, 0))
    index = Enum.find_index(tabs, &(&1 == picker.tab)) || 0
    delta = if direction == :right, do: 1, else: -1
    tab = Enum.at(tabs, rem(index + delta + length(tabs), length(tabs)))
    refilter(%{picker | tab: tab, query: ""})
  end

  defp section(%{key: key}), do: key |> String.split(".", parts: 2) |> hd()

  # Inside a tab the shared prefix is dropped; search results keep it, dimmed.
  # A plugin's own view drops `drop`, the whole `plugins.<id>.` prefix.
  defp setting_rows(entries, full?, drop \\ nil) do
    rows =
      for entry <- entries do
        [prefix, name] = String.split(entry.key, ".", parts: 2)
        name = if drop, do: String.replace_prefix(entry.key, drop, ""), else: name
        key = if full?, do: [{prefix <> ".", @dim}, {name, @bold}], else: [{name, @bold}]
        {key, value_cells(entry), entry}
      end

    key_width = rows |> Enum.map(&cells_width(elem(&1, 0))) |> Enum.max(fn -> 0 end)
    value_width = rows |> Enum.map(&cells_width(elem(&1, 1))) |> Enum.max(fn -> 0 end)

    for {key, value, entry} <- rows do
      marker =
        if entry.modified?, do: Span.new("● ", style: %Style{fg: :yellow}), else: Span.new("  ")

      spans =
        [marker] ++
          cells(key, key_width + 2) ++
          cells(value, value_width + 2) ++ [Span.new(entry.doc, style: @dim)]

      {Text.new([Line.new(spans)]), entry}
    end
  end

  defp value_cells(entry) do
    value = Yach.Settings.format(entry.type, entry.value)
    style = value_style(entry.type, entry.value)

    if entry.modified?,
      do: [
        {value, %{style | modifiers: [:bold | style.modifiers]}},
        {"  (default #{Yach.Settings.format(entry.type, entry.default)})", @dim}
      ],
      else: [{value, style}]
  end

  defp value_style(_type, nil), do: %Style{modifiers: [:dim, :italic]}
  defp value_style(:boolean, true), do: %Style{fg: :green}
  defp value_style(:boolean, false), do: %Style{fg: :red}
  defp value_style({:enum, _values}, _value), do: %Style{fg: :magenta}
  defp value_style(:model, _value), do: %Style{fg: :light_blue}
  defp value_style(:secret, _value), do: %Style{fg: :yellow}

  defp value_style(type, _value) when type in [:duration, :duration_or_zero],
    do: %Style{fg: :cyan}

  defp value_style(_number, _value), do: %Style{fg: :light_cyan}

  defp cells_width(cells), do: cells |> Enum.map(&String.length(elem(&1, 0))) |> Enum.sum()

  # Pads the last cell so the next column lines up.
  defp cells(cells, width) do
    {text, style} = List.last(cells)
    padded = String.pad_trailing(text, String.length(text) + width - cells_width(cells))
    Enum.map(List.replace_at(cells, -1, {padded, style}), fn {t, s} -> Span.new(t, style: s) end)
  end

  @doc """
  Builds the `/login` or `/logout` list from `Yach.Auth.ApiKey.providers/0`
  entries (plus the ChatGPT and Claude plans), keeping their order; each value is the entry.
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

  @doc """
  Builds the plugin list from `Yach.Plugins.list/1`: a status icon, the id,
  scope and status, then how many tools, commands, hooks and listeners the
  installed plugin declares, or why it is not running. Each value is the row.
  """
  @spec plugins([Yach.Plugins.plugin()]) :: t()
  def plugins(plugins) do
    items = for plugin <- plugins, do: {Text.new([Line.new(plugin_spans(plugin))]), plugin}
    %__MODULE__{items: items, all: items, kind: :plugins}
  end

  @doc "The status icon and style of a plugin."
  @spec plugin_status(atom()) :: {String.t(), Style.t()}
  def plugin_status(:ready), do: @status.ready
  def plugin_status(:failed), do: @status.failed
  def plugin_status(:stopped), do: {"\u2298", @dim}
  def plugin_status(_starting), do: @status.starting

  defp plugin_spans(plugin) do
    {icon, style} = plugin_status(plugin.status)
    counts = for kind <- ~w(tools commands hooks listeners), do: {kind, plugin.manifest[kind]}

    [
      Span.new(icon <> " ", style: style),
      Span.new(plugin.id, style: @bold),
      Span.new("  #{plugin.scope}", style: @dim),
      Span.new("  #{plugin.status}", style: style)
    ] ++
      for({kind, [_ | _] = entries} <- counts, do: Span.new("  #{kind}: #{length(entries)}")) ++
      if(plugin.reason, do: [Span.new("  #{plugin.reason}", style: %Style{fg: :red})], else: [])
  end

  @doc """
  Builds the view of one plugin from `Yach.Plugins.details/2`: its tools,
  commands, hooks (those turned off by `disable_hooks` marked `off`),
  listeners, skills, agents and settings, each under a header and left out
  when empty. A settings row is laid out as in `settings/2` and its value is
  the entry; every other row has the value `:info`.
  """
  @spec plugin(map()) :: t()
  def plugin(%{id: id} = plugin) do
    declared = &List.wrap(plugin.manifest[&1])
    hook = &info(&1["id"], &1["event"], if(&1["id"] in plugin.disable_hooks, do: "off"))

    items =
      section("tools", Enum.map(declared.("tools"), &info(&1["name"], &1["description"]))) ++
        section(
          "commands",
          Enum.map(declared.("commands"), &info("/" <> &1["name"], &1["description"]))
        ) ++
        section("hooks", Enum.map(declared.("hooks"), hook)) ++
        section("listeners", Enum.map(declared.("listeners"), &info(&1["id"], &1["event"]))) ++
        section("skills", Enum.map(plugin.skills, &info(&1.name, &1.description))) ++
        section("agents", Enum.map(plugin.agents, &info(&1.name, &1.description))) ++
        section("settings", setting_rows(plugin.settings, false, "plugins.#{id}."))

    %__MODULE__{
      items: items,
      all: items,
      kind: :plugin,
      plugin: plugin,
      selected: first_selectable(items)
    }
  end

  defp section(_title, []), do: []

  defp section(title, rows) do
    header = Text.new([Line.new([Span.new("#{title} (#{length(rows)})", style: @bold)])])
    [{header, :header} | rows]
  end

  defp info(name, detail, mark \\ nil) do
    spans =
      [Span.new("  " <> name), Span.new("  " <> one_line(detail || ""), style: @dim)] ++
        if(mark, do: [Span.new("  " <> mark, style: %Style{fg: :yellow})], else: [])

    {Text.new([Line.new(spans)]), :info}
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
        %{picker | items: replace_tool(picker.items, tool), all: replace_tool(picker.all, tool)}
    end
  end

  defp replace_tool(rows, tool) do
    for {label, v} <- rows,
        do: if(v.name == tool.name, do: {tool_label(tool), tool}, else: {label, v})
  end

  @doc "The searchable text of a label."
  @spec plain(label()) :: String.t()
  def plain(label) when is_binary(label), do: label

  def plain(%Text{lines: lines}),
    do: Enum.map_join(lines, "\n", fn line -> Enum.map_join(line.spans, & &1.content) end)

  @doc "Returns the picker with its selection moved up or down, skipping headers and stopping at the ends."
  @spec move(t(), :up | :down) :: t()
  def move(picker, :up), do: %{picker | selected: step(picker, -1) || picker.selected}
  def move(picker, :down), do: %{picker | selected: step(picker, 1) || picker.selected}

  # Skips non-selectable rows (provider headers), keeping the selection at the ends.
  defp step(picker, delta) do
    index = picker.selected + delta

    cond do
      index < 0 or index >= length(picker.items) -> nil
      selectable?(Enum.at(picker.items, index)) -> index
      true -> step(%{picker | selected: index}, delta)
    end
  end

  defp selectable?({_label, :header}), do: false
  defp selectable?(_item), do: true

  defp first_selectable(items), do: Enum.find_index(items, &selectable?/1) || 0

  @doc "Moves the cursor to the first selectable row."
  @spec first(t()) :: t()
  def first(picker), do: %{picker | selected: first_selectable(picker.items)}

  @doc "Appends `text` to the filter; `:backspace` drops the last character."
  @spec filter(t(), String.t() | :backspace) :: t()
  def filter(picker, :backspace),
    do: refilter(%{picker | query: String.slice(picker.query, 0..-2//1)})

  def filter(picker, text), do: refilter(%{picker | query: picker.query <> text})

  defp refilter(%__MODULE__{kind: :settings, query: ""} = picker) do
    entries = for {_label, entry} <- picker.all, section(entry) == picker.tab, do: entry
    %{picker | items: setting_rows(entries, false), selected: 0}
  end

  defp refilter(%__MODULE__{kind: :settings} = picker) do
    query = String.downcase(picker.query)
    entries = for {label, entry} <- picker.all, String.downcase(label) =~ query, do: entry
    %{picker | items: setting_rows(entries, true), selected: 0}
  end

  defp refilter(%__MODULE__{query: ""} = picker),
    do: %{picker | items: picker.all, selected: first_selectable(picker.all)}

  # Models also match on their spec, so a provider name still finds its models;
  # headers are rebuilt so a provider whose models all filtered out loses its own.
  defp refilter(%__MODULE__{kind: :models} = picker) do
    query = String.downcase(picker.query)

    items =
      picker.all
      |> Enum.filter(fn {label, spec} = item ->
        selectable?(item) and String.downcase(plain(label) <> spec) =~ query
      end)
      |> with_headers()

    %{picker | items: items, selected: first_selectable(items)}
  end

  # Agent sections are rebuilt so their headers and counts follow the matches.
  defp refilter(%__MODULE__{kind: :agents} = picker) do
    query = String.downcase(picker.query)

    values =
      for {label, value} = item <- picker.all,
          selectable?(item),
          String.downcase(plain(label)) =~ query,
          do: value

    items = agent_rows(values)
    %{picker | items: items, selected: first_selectable(items)}
  end

  defp refilter(picker) do
    query = String.downcase(picker.query)
    items = Enum.filter(picker.all, fn {label, _} -> String.downcase(plain(label)) =~ query end)
    %{picker | items: items, selected: 0}
  end

  @doc "Returns the value of the selected row, or `nil` when no row exists at the selection."
  @spec selected_value(t()) :: term() | nil
  def selected_value(picker) do
    case Enum.at(picker.items, picker.selected) do
      {_label, value} -> value
      nil -> nil
    end
  end
end
