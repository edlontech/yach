defmodule Yach.SDK.Wire do
  @moduledoc """
  The plain data that crosses the node boundary.

  Manifests, callback results and errors are string-keyed maps holding only
  binaries, numbers, booleans, lists and maps, so they survive JSON storage
  and a host built against another SDK release. `export_manifest/1` is the
  one place a manifest is checked: the host trusts a manifest from a plugin
  whose `Yach.SDK.wire_version/0` it speaks.
  """

  @default_timeout 5_000
  @setting_types ~w(boolean pos_integer non_neg_integer fraction duration duration_or_zero model string secret)a

  @doc """
  Reads `module.manifest/0` on the plugin node and returns the wire manifest
  plus the callback table (`"tool:<name>"`, `"command:<name>"`, `"hook:<id>"`,
  `"listener:<id>"` to the module whose `call` runs it) that stays on this node.
  """
  @spec export_manifest(module()) ::
          {:ok, map(), %{String.t() => module()}} | {:error, [String.t()]}
  def export_manifest(module) do
    manifest = module.manifest()

    with :ok <-
           known_keys(
             manifest,
             [:tools, :commands, :hooks, :listeners, :skills, :agents, :settings, :panels],
             "manifest"
           ),
         {:ok, tools} <- export_tools(Map.get(manifest, :tools, [])),
         {:ok, commands} <- export_commands(Map.get(manifest, :commands, [])),
         {:ok, hooks} <-
           export_callbacks(Map.get(manifest, :hooks, []), "hook", Yach.Hook.events()),
         {:ok, listeners} <-
           export_callbacks(Map.get(manifest, :listeners, []), "listener", Yach.Listener.events()),
         {:ok, skills} <- export_paths(Map.get(manifest, :skills, []), "skills"),
         {:ok, agents} <- export_paths(Map.get(manifest, :agents, []), "agents"),
         {:ok, settings} <- export_settings(Map.get(manifest, :settings, [])),
         {:ok, panels} <- export_panels(Map.get(manifest, :panels, [])) do
      wire = %{
        "tools" => Enum.map(tools, &elem(&1, 0)),
        "commands" => Enum.map(commands, &elem(&1, 0)),
        "hooks" => Enum.map(hooks, &elem(&1, 0)),
        "listeners" => Enum.map(listeners, &elem(&1, 0)),
        "skills" => skills,
        "agents" => agents,
        "settings" => settings,
        "panels" => panels
      }

      callbacks =
        Map.new(tools ++ commands ++ hooks ++ listeners, fn {_entry, key, mod} -> {key, mod} end)

      {:ok, wire, callbacks}
    else
      {:error, errors} -> {:error, List.wrap(errors)}
    end
  end

  @doc "Encodes a callback return value for the wire."
  @spec encode_result(term()) :: map()
  def encode_result(:ok), do: %{"ok" => nil}
  def encode_result({:ok, value}) when is_binary(value), do: %{"ok" => value}

  def encode_result({:ok, text, images} = result) when is_binary(text) and is_list(images) do
    encoded =
      for %{media_type: type, data: data} when is_binary(type) and is_binary(data) <- images,
          do: %{"media_type" => type, "data" => data}

    if length(encoded) == length(images),
      do: %{"ok" => text, "images" => encoded},
      else: %{"error" => %{"code" => "bad_return", "message" => inspect(result)}}
  end

  def encode_result({:continue, %{} = changes}), do: %{"continue" => changes}
  def encode_result({:deny, reason}) when is_binary(reason), do: %{"deny" => reason}
  def encode_result({:error, error}), do: %{"error" => encode_error(error)}

  def encode_result(other),
    do: %{"error" => %{"code" => "bad_return", "message" => inspect(other)}}

  @doc "Decodes a wire result back into the callback return shape."
  @spec decode_result(term()) ::
          :ok
          | {:ok, String.t()}
          | {:ok, String.t(), [Yach.Tool.image()]}
          | {:continue, map()}
          | {:deny, String.t()}
          | {:error, %{code: String.t(), message: String.t()}}
  def decode_result(%{"ok" => nil}), do: :ok

  def decode_result(%{"ok" => text, "images" => images} = wire)
      when is_binary(text) and is_list(images) do
    decoded =
      for %{"media_type" => type, "data" => data} when is_binary(type) and is_binary(data) <-
            images,
          do: %{media_type: type, data: data}

    if length(decoded) == length(images),
      do: {:ok, text, decoded},
      else: {:error, %{code: "invalid_result", message: inspect(wire)}}
  end

  def decode_result(%{"ok" => value}) when is_binary(value), do: {:ok, value}
  def decode_result(%{"continue" => %{} = changes}), do: {:continue, changes}
  def decode_result(%{"deny" => reason}) when is_binary(reason), do: {:deny, reason}

  def decode_result(%{"error" => %{"code" => code, "message" => message}})
      when is_binary(code) and is_binary(message),
      do: {:error, %{code: code, message: message}}

  def decode_result(other),
    do: {:error, %{code: "invalid_result", message: inspect(other)}}

  @doc "Normalizes any error term to code and message data."
  @spec encode_error(term()) :: %{String.t() => String.t()}
  def encode_error(%{__exception__: true, class: class} = error) when is_atom(class),
    do: %{"code" => Atom.to_string(class), "message" => Exception.message(error)}

  def encode_error(%{__exception__: true} = error),
    do: %{"code" => "exception", "message" => Exception.message(error)}

  def encode_error(other), do: %{"code" => "error", "message" => inspect(other)}

  defp export_tools(tools) when is_list(tools) do
    collect(tools, fn mod ->
      with :ok <- module?(mod, :spec, 0, "tool"),
           :ok <- module?(mod, :call, 2, "tool"),
           {:ok, spec} <- Yach.Tool.normalize_spec(mod.spec()),
           true <-
             json?(spec.parameters) ||
               {:error, "tool #{spec.name} parameters must be JSON data with string keys"} do
        {:ok, {tool_spec(spec), "tool:" <> spec.name, mod}}
      end
    end)
  end

  defp export_tools(_), do: {:error, "manifest tools must be a list"}

  # The host stores the manifest as JSON and compares it with the one the
  # plugin reports at boot, so parameters must survive that round trip.
  defp json?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: true

  defp json?(list) when is_list(list), do: Enum.all?(list, &json?/1)
  defp json?(%{__struct__: _}), do: false

  defp json?(map) when is_map(map),
    do: Enum.all?(map, fn {key, value} -> is_binary(key) and json?(value) end)

  defp json?(_), do: false

  defp export_commands(commands) when is_list(commands) do
    collect(commands, fn mod ->
      with :ok <- module?(mod, :name, 0, "command"),
           :ok <- module?(mod, :description, 0, "command"),
           :ok <- module?(mod, :call, 2, "command"),
           name = mod.name(),
           description = mod.description(),
           true <-
             (is_binary(name) and is_binary(description)) ||
               {:error, "command #{inspect(mod)} name and description must be strings"},
           true <-
             name =~ ~r/\A[^\/\s]+\z/u ||
               {:error, "command name #{inspect(name)} must be one word without slashes"} do
        {:ok, {%{"name" => name, "description" => description}, "command:" <> name, mod}}
      end
    end)
  end

  defp export_commands(_), do: {:error, "manifest commands must be a list"}

  defp module?(mod, fun, arity, what) do
    if is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
         function_exported?(mod, fun, arity),
       do: :ok,
       else: {:error, "#{what} #{inspect(mod)} is not a module exporting #{fun}/#{arity}"}
  end

  # Hooks and listeners share one shape; `kind` is `"hook"` or `"listener"`.
  defp export_callbacks(items, kind, events) when is_list(items) do
    with {:ok, exported} <- collect(items, &export_callback(&1, kind, events)),
         ids = Enum.map(exported, fn {entry, _, _} -> entry["id"] end),
         true <- ids == Enum.uniq(ids) || {:error, "duplicate #{kind} id"} do
      {:ok, exported}
    end
  end

  defp export_callbacks(_, kind, _events), do: {:error, "manifest #{kind}s must be a list"}

  defp export_callback(%{id: id, event: event, module: mod} = item, kind, events)
       when is_binary(id) and id != "" do
    timeout = Map.get(item, :timeout, @default_timeout)
    what = "#{kind} #{id}"

    with :ok <- known_keys(item, [:id, :event, :module, :timeout], what),
         :ok <- module?(mod, :call, 3, what),
         true <- event in events || {:error, "#{what} has unknown event #{inspect(event)}"},
         true <-
           (is_integer(timeout) and timeout > 0) ||
             {:error, "#{what} timeout must be a positive integer"} do
      {:ok, {%{"id" => id, "event" => event, "timeout" => timeout}, "#{kind}:#{id}", mod}}
    end
  end

  defp export_callback(item, kind, _events), do: {:error, "invalid #{kind} #{inspect(item)}"}

  defp export_paths(paths, kind) when is_list(paths) do
    if Enum.all?(paths, &is_binary/1),
      do: {:ok, paths},
      else: {:error, "manifest #{kind} must be strings"}
  end

  defp export_paths(_, kind), do: {:error, "manifest #{kind} must be a list"}

  defp export_settings(settings) when is_list(settings) do
    with {:ok, exported} <- collect(settings, &export_setting/1),
         keys = Enum.map(exported, & &1["key"]),
         true <- keys == Enum.uniq(keys) || {:error, "duplicate setting key"} do
      {:ok, exported}
    end
  end

  defp export_settings(_), do: {:error, "manifest settings must be a list"}

  # The host checks that the default is a value of the type when it installs
  # the plugin; this node does not know how the host parses values.
  defp export_setting(%{key: key, type: type, doc: doc} = setting)
       when is_binary(key) and is_binary(doc) do
    default = Map.get(setting, :default)
    what = "setting #{key}"

    with :ok <- known_keys(setting, [:key, :type, :default, :doc], what),
         true <-
           key =~ ~r/\A[a-z][a-z0-9_]*\z/ ||
             {:error, "#{what} key must be lowercase letters, digits and underscores"},
         {:ok, type} <- setting_type(type, what),
         true <-
           (is_nil(default) or is_binary(default) or is_number(default) or is_boolean(default)) ||
             {:error, "#{what} default must be a string, number, boolean or nil"},
         true <-
           (type != "secret" or is_nil(default)) ||
             {:error, "#{what} is a secret and cannot have a default"} do
      {:ok, %{"key" => key, "type" => type, "default" => default, "doc" => doc}}
    end
  end

  defp export_setting(item), do: {:error, "invalid setting #{inspect(item)}"}

  defp setting_type(type, _what) when type in @setting_types, do: {:ok, Atom.to_string(type)}

  defp setting_type({:enum, [_ | _] = values} = type, what) do
    if Enum.all?(values, &is_binary/1),
      do: {:ok, %{"enum" => values}},
      else: {:error, "#{what} has unknown type #{inspect(type)}"}
  end

  defp setting_type(type, what), do: {:error, "#{what} has unknown type #{inspect(type)}"}

  defp export_panels(panels) when is_list(panels) do
    with {:ok, exported} <- collect(panels, &export_panel/1),
         names = Enum.map(exported, & &1["name"]),
         true <- names == Enum.uniq(names) || {:error, "duplicate panel name"} do
      {:ok, exported}
    end
  end

  defp export_panels(_), do: {:error, "manifest panels must be a list"}

  # The host checks names, titles and fields with its panel rules when it
  # installs the plugin; this node only reshapes the entry into wire data.
  defp export_panel(%{name: name, fields: fields} = panel)
       when is_binary(name) and is_list(fields) do
    what = "panel #{name}"
    writers = Map.get(panel, :writers, :plugin)

    with :ok <- known_keys(panel, [:name, :title, :instruction, :fields, :writers], what),
         true <-
           writers in [:plugin, :model, :both] ||
             {:error, "#{what} writers must be :plugin, :model or :both"},
         {:ok, fields} <- collect(fields, &export_panel_field(&1, what)) do
      {:ok,
       %{
         "name" => name,
         "title" => Map.get(panel, :title),
         "instruction" => Map.get(panel, :instruction, ""),
         "writers" => Atom.to_string(writers),
         "fields" => fields
       }}
    end
  end

  defp export_panel(item), do: {:error, "invalid panel #{inspect(item)}"}

  defp export_panel_field(field, what) do
    with :ok <- known_keys(field, [:name, :label, :type, :unit, :columns], what <> " field") do
      {:ok,
       Map.new(field, fn
         {:type, type} when is_atom(type) -> {"type", Atom.to_string(type)}
         {key, value} -> {Atom.to_string(key), value}
       end)}
    end
  end

  @doc "A tool spec as plain wire data, `strict` defaulting to false."
  @spec tool_spec(Yach.Tool.specification()) :: map()
  def tool_spec(spec) do
    %{
      "name" => spec.name,
      "description" => spec.description,
      "parameters" => spec.parameters,
      "strict" => Map.get(spec, :strict, false)
    }
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp known_keys(map, allowed, what) when is_map(map) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> {:error, "#{what} has unknown keys #{inspect(extra)}"}
    end
  end

  defp known_keys(_, _, what), do: {:error, "#{what} must be a map"}
end
