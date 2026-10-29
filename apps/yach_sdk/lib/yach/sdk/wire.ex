defmodule Yach.SDK.Wire do
  @moduledoc """
  The plain data that crosses the node boundary.

  Manifests, callback results and errors are string-keyed maps holding only
  binaries, integers, booleans, lists and maps. Nothing here turns input into
  atoms or modules; the host validates every incoming shape before use.
  """

  @default_hook_timeout 5_000
  @default_listener_timeout 5_000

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
             [:tools, :commands, :hooks, :listeners, :skills, :agents],
             "manifest"
           ),
         {:ok, tools} <- export_tools(Map.get(manifest, :tools, [])),
         {:ok, commands} <- export_commands(Map.get(manifest, :commands, [])),
         {:ok, hooks} <- export_hooks(Map.get(manifest, :hooks, [])),
         {:ok, listeners} <- export_listeners(Map.get(manifest, :listeners, [])),
         {:ok, skills} <- export_paths(Map.get(manifest, :skills, []), "skills"),
         {:ok, agents} <- export_paths(Map.get(manifest, :agents, []), "agents") do
      wire = %{
        "tools" => Enum.map(tools, &elem(&1, 0)),
        "commands" => Enum.map(commands, &elem(&1, 0)),
        "hooks" => Enum.map(hooks, &elem(&1, 0)),
        "listeners" => Enum.map(listeners, &elem(&1, 0)),
        "skills" => skills
      }

      wire = if Map.has_key?(manifest, :agents), do: Map.put(wire, "agents", agents), else: wire

      callbacks =
        Map.new(tools ++ commands ++ hooks ++ listeners, fn {_entry, key, mod} -> {key, mod} end)

      {:ok, wire, callbacks}
    else
      {:error, errors} -> {:error, List.wrap(errors)}
    end
  end

  @doc """
  Host-side check of a decoded manifest: the exact exported shape with every
  required key present and optional agent directories, holding only binaries,
  integers, booleans, lists and maps.
  """
  @spec validate_manifest(term()) :: {:ok, map()} | {:error, [String.t()]}
  def validate_manifest(%{} = manifest) do
    with :ok <-
           known_keys(
             manifest,
             ["tools", "commands", "hooks", "listeners", "skills", "agents"],
             "manifest"
           ),
         :ok <-
           each(
             manifest,
             "tools",
             &validate_shape(&1, %{
               "name" => :binary,
               "description" => :binary,
               "parameters" => :map,
               "strict" => :boolean
             })
           ),
         :ok <-
           each(
             manifest,
             "commands",
             &validate_shape(&1, %{"name" => :binary, "description" => :binary})
           ),
         :ok <-
           each(
             manifest,
             "hooks",
             &validate_shape(&1, %{"id" => :binary, "event" => :binary, "timeout" => :integer})
           ),
         :ok <-
           each(
             manifest,
             "listeners",
             &validate_shape(&1, %{"id" => :binary, "event" => :binary, "timeout" => :integer})
           ),
         :ok <-
           each(
             manifest,
             "skills",
             &if(is_binary(&1), do: :ok, else: {:error, "skill path must be a string"})
           ),
         :ok <-
           each(
             Map.put_new(manifest, "agents", []),
             "agents",
             &if(is_binary(&1), do: :ok, else: {:error, "agent path must be a string"})
           ),
         true <-
           Enum.all?(manifest["hooks"], &(&1["event"] in Yach.Hook.events())) ||
             {:error, "unknown hook event"},
         true <-
           Enum.all?(manifest["listeners"], &(&1["event"] in Yach.Listener.events())) ||
             {:error, "unknown listener event"} do
      {:ok, manifest}
    else
      {:error, errors} -> {:error, List.wrap(errors)}
    end
  end

  def validate_manifest(_), do: {:error, ["manifest must be a map"]}

  @doc "Encodes a callback return value for the wire."
  @spec encode_result(term()) :: map()
  def encode_result(:ok), do: %{"ok" => nil}
  def encode_result({:ok, value}) when is_binary(value), do: %{"ok" => value}
  def encode_result({:continue, %{} = payload}), do: %{"continue" => payload}
  def encode_result({:deny, reason}) when is_binary(reason), do: %{"deny" => reason}
  def encode_result({:error, error}), do: %{"error" => encode_error(error)}

  def encode_result(other),
    do: %{"error" => %{"code" => "bad_return", "message" => inspect(other)}}

  @doc "Decodes a wire result back into the callback return shape."
  @spec decode_result(term()) ::
          :ok
          | {:ok, String.t()}
          | {:continue, map()}
          | {:deny, String.t()}
          | {:error, %{code: String.t(), message: String.t()}}
  def decode_result(%{"ok" => nil}), do: :ok
  def decode_result(%{"ok" => value}) when is_binary(value), do: {:ok, value}
  def decode_result(%{"continue" => %{} = payload}), do: {:continue, payload}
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

  defp each(manifest, key, fun) do
    case Map.fetch(manifest, key) do
      {:ok, list} when is_list(list) -> first_error(list, fun)
      {:ok, _} -> {:error, "manifest #{key} must be a list"}
      :error -> {:error, "manifest #{key} is missing"}
    end
  end

  defp first_error(items, fun) do
    Enum.find_value(items, :ok, fn item ->
      case fun.(item) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp validate_shape(%{} = map, fields) do
    with :ok <- known_keys(map, Map.keys(fields), "entry") do
      first_error(fields, fn {key, type} -> validate_field(map, key, type) end)
    end
  end

  defp validate_shape(_, _), do: {:error, "entry must be a map"}

  defp validate_field(map, key, type) do
    if typed?(Map.get(map, key), type), do: :ok, else: {:error, "entry #{key} must be #{type}"}
  end

  defp typed?(value, :binary), do: is_binary(value)
  defp typed?(value, :boolean), do: is_boolean(value)
  defp typed?(value, :integer), do: is_integer(value) and value > 0
  defp typed?(value, :map), do: is_map(value) and plain?(value)

  defp plain?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: true

  defp plain?(list) when is_list(list), do: Enum.all?(list, &plain?/1)

  defp plain?(%{__struct__: _}), do: false

  defp plain?(map) when is_map(map),
    do: Enum.all?(map, fn {k, v} -> is_binary(k) and plain?(v) end)

  defp plain?(_), do: false

  defp export_tools(tools) when is_list(tools) do
    collect(tools, fn mod ->
      with :ok <- module?(mod, :spec, 0, "tool"),
           :ok <- module?(mod, :call, 2, "tool"),
           {:ok, spec} <- Yach.Tool.normalize_spec(mod.spec()) do
        {:ok, {tool_spec(spec), "tool:" <> spec.name, mod}}
      end
    end)
  end

  defp export_tools(_), do: {:error, "manifest tools must be a list"}

  defp export_commands(commands) when is_list(commands) do
    collect(commands, fn mod ->
      with :ok <- module?(mod, :name, 0, "command"),
           :ok <- module?(mod, :description, 0, "command"),
           :ok <- module?(mod, :call, 2, "command"),
           name = mod.name(),
           description = mod.description(),
           true <-
             (is_binary(name) and is_binary(description)) ||
               {:error, "command #{inspect(mod)} name and description must be strings"} do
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

  defp export_hooks(hooks) when is_list(hooks) do
    with {:ok, exported} <- collect(hooks, &export_hook/1),
         ids = Enum.map(exported, fn {entry, _, _} -> entry["id"] end),
         true <- ids == Enum.uniq(ids) || {:error, "duplicate hook id"} do
      {:ok, exported}
    end
  end

  defp export_hooks(_), do: {:error, "manifest hooks must be a list"}

  defp export_hook(%{id: id, event: event, module: mod} = hook)
       when is_binary(id) and id != "" do
    timeout = Map.get(hook, :timeout, @default_hook_timeout)

    with :ok <- known_keys(hook, [:id, :event, :module, :timeout], "hook #{id}"),
         :ok <- module?(mod, :call, 3, "hook #{id}"),
         true <-
           event in Yach.Hook.events() ||
             {:error, "hook #{id} has unknown event #{inspect(event)}"},
         true <-
           (is_integer(timeout) and timeout > 0) ||
             {:error, "hook #{id} timeout must be a positive integer"} do
      {:ok, {%{"id" => id, "event" => event, "timeout" => timeout}, "hook:" <> id, mod}}
    end
  end

  defp export_hook(hook), do: {:error, "invalid hook #{inspect(hook)}"}

  defp export_listeners(listeners) when is_list(listeners) do
    with {:ok, exported} <- collect(listeners, &export_listener/1),
         ids = Enum.map(exported, fn {entry, _, _} -> entry["id"] end),
         true <- ids == Enum.uniq(ids) || {:error, "duplicate listener id"} do
      {:ok, exported}
    end
  end

  defp export_listeners(_), do: {:error, "manifest listeners must be a list"}

  defp export_listener(%{id: id, event: event, module: mod} = listener)
       when is_binary(id) and id != "" do
    timeout = Map.get(listener, :timeout, @default_listener_timeout)

    with :ok <- known_keys(listener, [:id, :event, :module, :timeout], "listener #{id}"),
         :ok <- module?(mod, :call, 3, "listener #{id}"),
         true <-
           event in Yach.Listener.events() ||
             {:error, "listener #{id} has unknown event #{inspect(event)}"},
         true <-
           (is_integer(timeout) and timeout > 0) ||
             {:error, "listener #{id} timeout must be a positive integer"} do
      {:ok, {%{"id" => id, "event" => event, "timeout" => timeout}, "listener:" <> id, mod}}
    end
  end

  defp export_listener(listener), do: {:error, "invalid listener #{inspect(listener)}"}

  defp export_paths(paths, kind) when is_list(paths) do
    if Enum.all?(paths, &is_binary/1),
      do: {:ok, paths},
      else: {:error, "manifest #{kind} must be strings"}
  end

  defp export_paths(_, kind), do: {:error, "manifest #{kind} must be a list"}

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
