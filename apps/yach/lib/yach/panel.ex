defmodule Yach.Panel do
  @moduledoc """
  Pure rules behind the `panel` tool. No IO.

  A **structure** is the reusable shape of a panel: `"name"`, `"title"`,
  `"instruction"` and typed `"fields"`. A **panel** is a structure activated
  in a session: it keeps a snapshot of the structure, the current `"values"`
  by field name and who wrote them last. Both are JSON-shaped maps with string
  keys, so they are stored exactly as they are kept in memory.

  Field types: `text` (string up to 200 chars), `number` (integer or float,
  with an optional `unit`), `status` (`ok`, `warn`, `fail` or `pending`),
  `progress` (`%{"current" => n, "total" => m}` with `0 <= n <= m`), `list`
  (up to 20 strings of up to 200 chars), `gauge` (a percentage from 0 to
  100), `sparkline` (up to 60 non-negative integers, oldest first),
  `bar_chart` (up to 10 `%{"label" => s, "value" => n}` bars with a
  non-negative integer value) and `table` (up to 10 rows of strings, one per
  column; a table field declares 1 to 6 `columns`).
  """

  @type field :: %{String.t() => term()}
  @type structure :: %{String.t() => term()}
  @type t :: %{String.t() => term()}

  @typedoc ~S|A tool call: `%{"tool" => String.t(), "arguments" => map()}`.|
  @type call :: %{String.t() => String.t() | map()}

  @typedoc ~S|A source: `%{"tool" => String.t(), "arguments" => map(), "interval" => pos_integer()}`.|
  @type source :: %{String.t() => String.t() | map() | pos_integer()}

  @typedoc ~S|An action: `%{"name" => String.t(), "label" => String.t(), "tool" => String.t(), "arguments" => map()}`.|
  @type action :: %{String.t() => String.t() | map()}

  @name ~r/^[a-z][a-z0-9_-]{0,31}\z/
  @max_actions 6
  @max_action_label 40
  @types ~w(text number status progress list gauge sparkline bar_chart table)
  @statuses ~w(ok warn fail pending)
  @max_fields 12
  @max_text 200
  @max_items 20
  @max_points 60
  @max_rows 10
  @max_columns 6
  @max_label 20
  @max_cell 60

  @doc """
  Validates a `define` request and returns the structure to store, with every
  field carrying `"label"` (defaulting to its name) and `"unit"` (`nil` unless
  given on a `number`), and table fields their `"columns"`. An optional
  `"source"` defaults to empty arguments and a 30-second interval. Optional
  `"actions"` default each call's arguments to an empty object. Errors name
  the offending part.
  """
  @spec structure(map()) :: {:ok, structure()} | {:error, String.t()}
  def structure(args) when is_map(args) do
    with {:ok, name} <- name(args["name"], "name"),
         {:ok, title} <- bounded(args["title"], "title", 60, required: true),
         {:ok, instruction} <- bounded(args["instruction"] || "", "instruction", 500),
         {:ok, fields} <- fields(args["fields"]),
         {:ok, actions} <- actions(Map.get(args, "actions", [])) do
      structure = %{
        "name" => name,
        "title" => title,
        "instruction" => instruction,
        "fields" => fields
      }

      structure =
        if Map.has_key?(args, "actions"),
          do: Map.put(structure, "actions", actions),
          else: structure

      source(structure, Map.fetch(args, "source"))
    end
  end

  def structure(_args), do: {:error, "definition must be an object"}

  defp source(structure, :error), do: {:ok, structure}

  defp source(structure, {:ok, source}) when is_non_struct_map(source) do
    interval = Map.get(source, "interval", 30)

    with {:ok, call} <- tool_call(source, "source") do
      if is_integer(interval) and interval in 5..3600,
        do: {:ok, Map.put(structure, "source", Map.put(call, "interval", interval))},
        else: {:error, "source interval: must be an integer from 5 to 3600 seconds"}
    end
  end

  defp source(_structure, {:ok, _source}), do: {:error, "source: must be an object"}

  defp actions(actions) when is_list(actions) and length(actions) <= @max_actions do
    Enum.reduce_while(actions, {:ok, []}, fn action, {:ok, acc} ->
      case add_action(acc, action) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp actions(_actions), do: {:error, "actions must be a list of up to #{@max_actions} actions"}

  defp add_action(acc, action) do
    with {:ok, %{"name" => name} = action} <- action(action) do
      if Enum.any?(acc, &(&1["name"] == name)),
        do: {:error, ~s(duplicate action "#{name}")},
        else: {:ok, acc ++ [action]}
    end
  end

  defp action(action) when is_non_struct_map(action) do
    with {:ok, name} <- name(action["name"], "action name"),
         {:ok, label} <-
           bounded(action["label"], "action label", @max_action_label, required: true),
         {:ok, call} <- tool_call(action, "action") do
      {:ok, Map.merge(call, %{"name" => name, "label" => label})}
    end
  end

  defp action(_action), do: {:error, "action must be an object"}

  defp tool_call(call, what) do
    arguments = Map.get(call, "arguments", %{})

    with {:ok, tool} <- bounded(call["tool"], "#{what} tool:", :infinity, required: true) do
      cond do
        tool in ~w(codemode agents panel ask_user_question todo compact) ->
          {:error, "#{what} tool: #{tool} is not allowed"}

        not is_non_struct_map(arguments) ->
          {:error, "#{what} arguments: must be an object"}

        true ->
          {:ok, %{"tool" => tool, "arguments" => arguments}}
      end
    end
  end

  @doc "The source's tool and arguments without its interval, or `nil` if there is no source."
  @spec source_call(structure()) :: call() | nil
  def source_call(structure) do
    case structure["source"] do
      nil -> nil
      source -> Map.take(source, ["tool", "arguments"])
    end
  end

  @doc """
  The grant keys a structure keeps: its source's under `"source"`, if present,
  then each action's under `"action"`, in definition order.
  """
  @spec grant_keys(structure()) :: [String.t()]
  def grant_keys(structure) do
    source = for call <- List.wrap(source_call(structure)), do: grant_key("source", call)
    source ++ for action <- Map.get(structure, "actions", []), do: grant_key("action", action)
  end

  @doc "The lowercase SHA-256 digest of the tool and arguments as JSON with sorted keys."
  @spec digest(call()) :: String.t()
  def digest(%{"tool" => tool, "arguments" => arguments}), do: hash([tool, arguments])

  @doc """
  The key a grant for `call` run as `kind` is stored under: the digest of
  `[kind, tool, arguments]`, so approving an action never approves a source.
  """
  @spec grant_key(String.t(), call()) :: String.t()
  def grant_key(kind, %{"tool" => tool, "arguments" => arguments})
      when kind in ["source", "action"],
      do: hash([kind, tool, arguments])

  defp hash(value) do
    json = JSON.encode!(value, &encode_sorted/2)
    :sha256 |> :crypto.hash(json) |> Base.encode16(case: :lower)
  end

  defp encode_sorted(value, encoder) when is_non_struct_map(value),
    do: value |> Enum.sort() |> :json.encode_key_value_list(encoder)

  defp encode_sorted(value, encoder), do: JSON.protocol_encode(value, encoder)

  @doc "A panel for `structure` with no values set."
  @spec activate(structure()) :: t()
  def activate(structure),
    do: %{
      "name" => structure["name"],
      "structure" => structure,
      "values" => %{},
      "updated_by" => nil
    }

  @doc "A panel from its stored `session_panels` row."
  @spec from_row(%{structure: map(), values: map(), updated_by: String.t() | nil}) :: t()
  def from_row(row),
    do: %{
      "name" => row.structure["name"],
      "structure" => row.structure,
      "values" => row.values,
      "updated_by" => row.updated_by
    }

  @doc """
  Applies a partial update by `by`: named fields are replaced, `nil` clears a
  field, the rest are kept. One bad key fails the whole call and leaves the
  panel unchanged.
  """
  @spec set(t(), map(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def set(%{"structure" => structure, "values" => values} = panel, changes, by)
      when is_map(changes) do
    changes
    |> Enum.reduce_while({:ok, values}, fn {name, value}, {:ok, acc} ->
      case put_value(structure, acc, name, value) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, %{panel | "values" => values, "updated_by" => by}}
      {:error, _reason} = error -> error
    end
  end

  def set(_panel, _changes, _by), do: {:error, "values must be an object"}

  @doc "Applies a source's JSON object as a field update from `source`."
  @spec apply_output(t(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def apply_output(panel, output) do
    case JSON.decode(output) do
      {:ok, values} when is_map(values) -> set(panel, values, "source")
      _ -> {:error, "source output is not a JSON object"}
    end
  end

  defp put_value(structure, values, name, value) do
    case Enum.find(structure["fields"], &(&1["name"] == name)) do
      nil ->
        names = Enum.map_join(structure["fields"], ", ", & &1["name"])
        {:error, ~s(no field "#{name}" in #{structure["name"]}; fields: #{names})}

      _field when is_nil(value) ->
        {:ok, Map.delete(values, name)}

      field ->
        case cast(field, value) do
          {:ok, value} -> {:ok, Map.put(values, name, value)}
          :error -> {:error, ~s(field "#{name}" expects #{expects(field)}, got #{inspect(value)})}
        end
    end
  end

  @doc """
  What a client draws for the panel: the title, every field in structure
  order with its label, type, value (`nil` when unset), the unit for numbers
  and the columns for tables, plus action names and labels, the last writer
  and source status.
  """
  @spec widget_line(t()) :: %{
          title: String.t(),
          fields: [%{label: String.t(), type: String.t(), value: term()}],
          actions: [%{name: String.t(), label: String.t()}],
          updated_by: String.t() | nil,
          source_status: String.t() | nil
        }
  def widget_line(%{"structure" => structure, "values" => values} = panel) do
    fields =
      for field <- structure["fields"] do
        entry = %{label: field["label"], type: field["type"], value: values[field["name"]]}

        case field["type"] do
          "number" -> Map.put(entry, :unit, field["unit"])
          "table" -> Map.put(entry, :columns, field["columns"])
          _type -> entry
        end
      end

    actions =
      for action <- Map.get(structure, "actions", []) do
        %{name: action["name"], label: action["label"]}
      end

    %{
      title: structure["title"],
      fields: fields,
      actions: actions,
      updated_by: panel["updated_by"],
      source_status: panel["source_status"]
    }
  end

  @doc """
  The `# Panels` system prompt section for the active `panels`: their titles,
  instructions, fields and action labels. Field values and action arguments
  are omitted so the prompt stays cacheable across updates. Panels only their
  plugin writes are left out, since the model cannot keep them current.
  `""` when none remain.
  """
  @spec prompt([t()]) :: String.t()
  def prompt(panels) do
    case Enum.reject(panels, &(&1["structure"]["writers"] == "plugin")) do
      [] -> ""
      panels -> prompt_section(panels)
    end
  end

  defp prompt_section(panels) do
    entries =
      Enum.map_join(panels, "\n", fn %{"structure" => s} ->
        fields =
          Enum.map_join(
            s["fields"],
            ", ",
            &"#{&1["name"]} (#{&1["type"]}#{unit(&1)}#{columns(&1)})"
          )

        ~s(- #{s["name"]} "#{escape(s["title"])}": #{escape(s["instruction"])}\n  fields: #{fields}) <>
          source_prompt(s["source"]) <> actions_prompt(s["actions"])
      end)

    """
    # Panels

    Panels are status boards the user watches above the input, shared by the whole \
    team. Keep active panels without a source current with the `panel` tool (`set`) as you work. \
    Values are not listed here: read them with `panel list` after a resume or before \
    relying on a board a teammate maintains. Define or activate a new panel only when \
    the user asks for one.

    <active_panels>
    #{entries}
    </active_panels>
    """
  end

  defp source_prompt(%{"tool" => tool, "interval" => interval}),
    do: "\n  refreshed by `#{escape(tool)}` every #{interval}s; do not set these fields"

  defp source_prompt(nil), do: ""

  defp actions_prompt([_ | _] = actions),
    do: "\n  actions: " <> Enum.map_join(actions, ", ", &escape(&1["label"]))

  defp actions_prompt(_actions), do: ""

  @doc ~S|Reports `name "Title": field=value, ...` with `-` for unset fields and any source status at the end.|
  @spec describe(t()) :: String.t()
  def describe(%{"structure" => structure, "values" => values} = panel) do
    fields =
      Enum.map_join(structure["fields"], ", ", fn field ->
        "#{field["name"]}=#{format(field, values[field["name"]])}"
      end)

    line = ~s(#{structure["name"]} "#{structure["title"]}": #{fields})
    if status = panel["source_status"], do: line <> " (#{status})", else: line
  end

  defp format(_field, nil), do: "-"
  defp format(%{"type" => "list"}, []), do: "(empty)"
  defp format(%{"type" => "list"}, items), do: "(#{length(items)} items)"
  defp format(%{"type" => "progress"}, %{"current" => c, "total" => t}), do: "#{c}/#{t}"
  defp format(%{"type" => "gauge"}, n), do: "#{n}%"
  defp format(%{"type" => "sparkline"}, []), do: "(empty)"

  defp format(%{"type" => "sparkline"}, points),
    do: "(#{length(points)} points, last #{List.last(points)})"

  defp format(%{"type" => "bar_chart"}, bars), do: "(#{length(bars)} bars)"
  defp format(%{"type" => "table"}, rows), do: "(#{length(rows)} rows)"
  defp format(%{"type" => "number"} = field, n), do: "#{n}#{field["unit"]}"
  defp format(_field, value), do: to_string(value)

  # Agent-written text must not close the `<active_panels>` block or add lines.
  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace(~r/\s*\n\s*/, " ")
  end

  defp unit(%{"unit" => unit}) when is_binary(unit), do: ", " <> escape(unit)
  defp unit(_field), do: ""

  defp columns(%{"columns" => columns}) when is_list(columns),
    do: ": " <> Enum.map_join(columns, " | ", &escape/1)

  defp columns(_field), do: ""

  defp cast(%{"type" => "text"}, value) when is_binary(value), do: short(value, @max_text)
  defp cast(%{"type" => "number"}, value) when is_number(value), do: {:ok, value}
  defp cast(%{"type" => "status"}, value) when value in @statuses, do: {:ok, value}

  defp cast(%{"type" => "progress"}, %{"current" => current, "total" => total})
       when is_integer(current) and is_integer(total) and current >= 0 and current <= total,
       do: {:ok, %{"current" => current, "total" => total}}

  defp cast(%{"type" => "list"}, items) when is_list(items) and length(items) <= @max_items,
    do: all(items, &short(&1, @max_text))

  defp cast(%{"type" => "gauge"}, value) when is_number(value) and value >= 0 and value <= 100,
    do: {:ok, value}

  defp cast(%{"type" => "sparkline"}, points)
       when is_list(points) and length(points) <= @max_points,
       do: all(points, &if(is_integer(&1) and &1 >= 0, do: {:ok, &1}, else: :error))

  defp cast(%{"type" => "bar_chart"}, bars) when is_list(bars) and length(bars) <= @max_rows,
    do: all(bars, &bar/1)

  defp cast(%{"type" => "table", "columns" => columns}, rows)
       when is_list(rows) and length(rows) <= @max_rows,
       do: all(rows, &row(&1, length(columns)))

  defp cast(_field, _value), do: :error

  defp bar(%{"label" => label, "value" => value}) when is_integer(value) and value >= 0 do
    with {:ok, label} <- cell(label, @max_label),
         do: {:ok, %{"label" => label, "value" => value}}
  end

  defp bar(_bar), do: :error

  defp row(cells, count) when is_list(cells) and length(cells) == count,
    do: all(cells, &cell(&1, @max_cell))

  defp row(_cells, _count), do: :error

  defp short(value, max) when is_binary(value) do
    if String.length(value) <= max, do: {:ok, value}, else: :error
  end

  defp short(_value, _max), do: :error

  # Table cells and labels are drawn on one line.
  defp cell(value, max) do
    if is_binary(value) and String.contains?(value, "\n"), do: :error, else: short(value, max)
  end

  # Casts every item with `fun`, failing as a whole on the first bad one.
  defp all(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp expects(%{"type" => "text"}), do: "a string of up to #{@max_text} characters"
  defp expects(%{"type" => "number"}), do: "a number"
  defp expects(%{"type" => "status"}), do: "one of #{Enum.join(@statuses, ", ")}"

  defp expects(%{"type" => "progress"}),
    do: ~s(an object {"current": n, "total": m} with 0 <= n <= m)

  defp expects(%{"type" => "list"}),
    do: "a list of up to #{@max_items} strings of up to #{@max_text} characters"

  defp expects(%{"type" => "gauge"}), do: "a number from 0 to 100"

  defp expects(%{"type" => "sparkline"}),
    do: "a list of up to #{@max_points} non-negative integers, oldest first"

  defp expects(%{"type" => "bar_chart"}),
    do:
      ~s(a list of up to #{@max_rows} {"label": s, "value": n} with labels of up to #{@max_label} characters and non-negative integer values)

  defp expects(%{"type" => "table", "columns" => columns}),
    do:
      "a list of up to #{@max_rows} rows, each a list of #{length(columns)} single-line strings " <>
        "(#{Enum.join(columns, ", ")}) of up to #{@max_cell} characters"

  defp name(value, what) when is_binary(value) do
    if Regex.match?(@name, value),
      do: {:ok, value},
      else: {:error, "#{what} must match #{inspect(@name.source)}, got #{inspect(value)}"}
  end

  defp name(value, what), do: {:error, "#{what} must be a string, got #{inspect(value)}"}

  defp bounded(value, what, max, opts \\ [])

  defp bounded(value, what, max, opts) when is_binary(value) do
    cond do
      opts[:required] && value == "" ->
        {:error, "#{what} must not be empty"}

      max != :infinity and String.length(value) > max ->
        {:error, "#{what} must be at most #{max} characters"}

      true ->
        {:ok, value}
    end
  end

  defp bounded(nil, what, _max, _opts), do: {:error, "#{what} is required"}
  defp bounded(_value, what, _max, _opts), do: {:error, "#{what} must be a string"}

  defp fields(fields) when is_list(fields) and fields != [] and length(fields) <= @max_fields do
    Enum.reduce_while(fields, {:ok, []}, fn field, {:ok, acc} ->
      case add_field(acc, field) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp fields(_fields), do: {:error, "fields must be a list of 1 to #{@max_fields} fields"}

  defp add_field(acc, field) do
    with {:ok, %{"name" => name} = field} <- field(field) do
      if Enum.any?(acc, &(&1["name"] == name)),
        do: {:error, ~s(duplicate field "#{name}")},
        else: {:ok, acc ++ [field]}
    end
  end

  defp field(%{"type" => type} = field) when type in @types do
    with {:ok, name} <- name(field["name"], "field name"),
         {:ok, label} <-
           bounded(field["label"] || name, ~s(label of "#{name}"), 30, required: true),
         {:ok, unit} <- unit(field["unit"], type, name),
         {:ok, columns} <- columns(field["columns"], type, name) do
      field = %{"name" => name, "label" => label, "type" => type, "unit" => unit}
      {:ok, if(columns, do: Map.put(field, "columns", columns), else: field)}
    end
  end

  defp field(%{"type" => type} = field) do
    {:error,
     "type of field #{inspect(field["name"])} must be one of #{Enum.join(@types, ", ")}, got #{inspect(type)}"}
  end

  defp field(_field), do: {:error, "every field needs a name and a type"}

  defp unit(nil, _type, _name), do: {:ok, nil}
  defp unit(unit, "number", name), do: bounded(unit, ~s(unit of "#{name}"), 8)
  defp unit(_unit, _type, name), do: {:error, ~s(field "#{name}" has a unit but is not a number)}

  defp columns(columns, "table", name)
       when is_list(columns) and columns != [] and length(columns) <= @max_columns do
    case all(columns, &if(&1 != "", do: cell(&1, @max_label), else: :error)) do
      {:ok, columns} ->
        {:ok, columns}

      :error ->
        {:error,
         ~s(columns of "#{name}" must be non-empty strings of up to #{@max_label} characters)}
    end
  end

  defp columns(_columns, "table", name),
    do: {:error, ~s(table field "#{name}" needs 1 to #{@max_columns} columns)}

  defp columns(nil, _type, _name), do: {:ok, nil}

  defp columns(_columns, _type, name),
    do: {:error, ~s(field "#{name}" has columns but is not a table)}
end
