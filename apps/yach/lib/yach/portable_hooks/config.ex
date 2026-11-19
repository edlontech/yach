defmodule Yach.PortableHooks.Config do
  @moduledoc false

  require Logger

  @events ~w(SessionStart UserPromptSubmit PreToolUse PostToolUse PostToolUseFailure PostToolBatch Stop
             StopFailure PreCompact PostCompact PostModelSwitch PermissionRequest PermissionDenied
             SubagentStart SubagentStop)
  @tool_events ~w(PreToolUse PostToolUse PostToolUseFailure PermissionRequest PermissionDenied)
  @common ~w(type timeout if statusMessage onFailure)
  @fields %{
    "command" => ~w(command args shell async),
    "http" => ~w(url headers allowedEnvVars),
    "mcp_tool" => ~w(server tool input),
    "prompt" => ~w(prompt model continueOnBlock),
    "agent" => ~w(prompt model)
  }
  @defaults %{"command" => 600, "http" => 30, "mcp_tool" => 60, "prompt" => 30, "agent" => 60}
  @max_file 262_144

  def load(root, scope) do
    path = Path.join([root, ".yach", "hooks.json"])

    with {:ok, %{type: :regular, size: size}} when size <= @max_file <- File.stat(path),
         {:ok, text} when byte_size(text) <= @max_file <- File.read(path),
         {:ok, %{"hooks" => hooks} = config} when is_map(hooks) <- JSON.decode(text) do
      entries = if config["disableAllHooks"] == true, do: [], else: parse(hooks, path, scope)
      {entries, config["disableAllHooks"] == true}
    else
      {:error, :enoent} ->
        {[], false}

      _ ->
        Logger.warning(
          "#{path}: expected a regular JSON file containing a hooks object (max #{@max_file} bytes)"
        )

        {[], false}
    end
  end

  def matches?(:all, _), do: true
  def matches?(_, nil), do: false
  def matches?({:exact, names}, value), do: value in names
  def matches?({:regex, regex}, value), do: Regex.match?(regex, value)

  def condition?(nil, _), do: true

  def condition?({names, pattern}, fields) do
    name = fields["tool_name"]
    input = fields["tool_input"] || %{}
    value = input["command"] || input["file_path"]

    matches?(names, name) and
      (is_nil(pattern) or (is_binary(value) and Regex.match?(pattern, value)))
  end

  defp parse(hooks, path, scope) do
    Enum.flat_map(hooks, fn
      {event, groups} when event in @events and is_list(groups) ->
        groups
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {group, index} ->
          group(event, group, "#{path}:#{event}[#{index}]", scope)
        end)

      {event, _} ->
        warn(
          "#{path}:#{event}",
          if(event in @events, do: "expected matcher groups", else: "unsupported event")
        )
    end)
  end

  defp group(event, %{"hooks" => hooks} = group, label, scope) when is_list(hooks) do
    case matcher(group["matcher"]) do
      {:ok, matcher} ->
        hooks
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {handler, index} ->
          handler(event, handler, matcher, "#{label}.hooks[#{index}]", scope)
        end)

      :error ->
        warn(label, "invalid matcher")
    end
  end

  defp group(_event, _group, label, _scope), do: warn(label, "expected a hooks array")

  defp handler(event, %{"type" => type} = handler, matcher, label, scope)
       when is_map_key(@fields, type) do
    with [] <- Map.keys(handler) -- (@common ++ @fields[type]),
         {:ok, condition} <- condition(event, handler["if"]),
         timeout when is_integer(timeout) and timeout > 0 and timeout <= 3600 <-
           handler["timeout"] || @defaults[type],
         true <- handler["onFailure"] in [nil, "continue", "block"] and valid?(type, handler) do
      [
        %{
          event: event,
          handler: handler,
          matcher: matcher,
          condition: condition,
          label: label,
          scope: scope,
          timeout: timeout * 1000
        }
      ]
    else
      [_ | _] = keys -> warn(label, "unsupported fields: #{Enum.join(keys, ", ")}")
      _ -> warn(label, "invalid #{type} hook fields")
    end
  end

  defp handler(_event, _handler, _matcher, label, _scope),
    do: warn(label, "unknown or missing hook type")

  defp matcher(value) when value in [nil, "", "*"], do: {:ok, :all}

  defp matcher(value) when is_binary(value) and byte_size(value) <= 1024 do
    if Regex.match?(~r/\A[A-Za-z0-9_ ,|-]+\z/, value) do
      {:ok, {:exact, value |> String.split(["|", ","], trim: true) |> Enum.map(&String.trim/1)}}
    else
      case Regex.compile(value, "u") do
        {:ok, regex} -> {:ok, {:regex, regex}}
        _ -> :error
      end
    end
  end

  defp matcher(_), do: :error

  defp condition(_event, nil), do: {:ok, nil}

  defp condition(event, value) when event in @tool_events and is_binary(value) do
    case Regex.run(~r/\A([A-Za-z0-9_-]+)(?:\(([^\n]+)\))?\z/, value) do
      [_, tool] ->
        {:ok, {{:exact, [tool]}, nil}}

      [_, tool, glob] ->
        pattern = glob |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
        {:ok, {{:exact, [tool]}, Regex.compile!("\\A#{pattern}\\z", "u")}}

      _ ->
        :error
    end
  end

  defp condition(_, _), do: :error

  defp valid?("command", hook) do
    nonempty?(hook["command"]) and string_list?(hook["args"]) and
      hook["shell"] in [nil, "bash"] and hook["async"] in [nil, true, false]
  end

  defp valid?("http", hook) do
    nonempty?(hook["url"]) and string_list?(hook["allowedEnvVars"]) and
      (is_nil(hook["headers"]) or
         (is_map(hook["headers"]) and Enum.all?(hook["headers"], fn {_, v} -> is_binary(v) end)))
  end

  defp valid?("mcp_tool", hook) do
    nonempty?(hook["server"]) and nonempty?(hook["tool"]) and
      (is_nil(hook["input"]) or is_map(hook["input"]))
  end

  defp valid?(_, hook) do
    nonempty?(hook["prompt"]) and (is_nil(hook["model"]) or nonempty?(hook["model"])) and
      hook["continueOnBlock"] in [nil, true, false]
  end

  defp nonempty?(value), do: is_binary(value) and value != ""

  defp string_list?(value),
    do: is_nil(value) or (is_list(value) and Enum.all?(value, &is_binary/1))

  defp warn(label, reason) do
    Logger.warning("#{label}: #{reason}")
    []
  end
end
