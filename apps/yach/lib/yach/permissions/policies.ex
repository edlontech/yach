defmodule Yach.Permissions.Policies do
  @moduledoc "Caches validated Cedar policy sets. Explicit forbids win across files; broken files require approval."
  use GenServer

  alias ExCedar.Authorizer
  alias ExCedar.Entities
  alias ExCedar.PolicySet
  alias ExCedar.Schema
  alias ExCedar.Validator

  @doc "Starts the policy cache with an optional registered name and user home."
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Evaluates immutable policy handles in the caller, returning allow, deny or ask."
  @spec evaluate(GenServer.server(), Path.t(), ExCedar.Request.t()) ::
          {:allow | :deny | :ask, [String.t()], [String.t()]}
  def evaluate(server \\ __MODULE__, cwd, request) do
    {sets, broken, schema, entities} = GenServer.call(server, {:sets, cwd})

    results =
      for {name, set} <- sets,
          {:ok, decision} <- [Authorizer.authorize(set, entities, request, schema: schema)],
          do: {name, decision}

    forbids =
      for {name, %{decision: :deny, determining_policies: [_ | _] = ids}} <- results,
          id <- ids,
          do: "#{name}##{id}"

    permits =
      for {name, %{decision: :allow, determining_policies: ids, errors: []}} <- results,
          id <- ids,
          do: "#{name}##{id}"

    cond do
      forbids != [] -> {:deny, forbids, broken}
      permits != [] and broken == [] -> {:allow, permits, broken}
      true -> {:ask, permits, broken}
    end
  catch
    :exit, _ -> {:ask, [], ["permission policies unavailable"]}
  end

  @doc "Compiles and strictly validates policy text against the shipped schema."
  @spec validate(GenServer.server(), String.t()) :: :ok | {:error, [String.t()]}
  def validate(server \\ __MODULE__, text) do
    GenServer.call(server, {:validate, text})
  catch
    :exit, _ -> {:error, ["permission policies unavailable"]}
  end

  @impl true
  def init(opts) do
    dir = Application.app_dir(:yach, "priv/permissions")

    with {:ok, text} <- File.read(Path.join(dir, "schema.cedarschema")),
         {:ok, schema} <- Schema.compile(text),
         {:ok, baseline_text} <- File.read(Path.join(dir, "baseline.cedar")),
         {:ok, baseline} <- compile(baseline_text, schema),
         {:ok, entities} <- Entities.from_list([]) do
      home =
        Keyword.get(opts, :home, Application.get_env(:yach, :plugins_home) || System.user_home!())

      {:ok, %{home: home, schema: schema, baseline: baseline, entities: entities, cache: %{}}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:validate, text}, _from, state) do
    reply =
      case compile(text, state.schema) do
        {:ok, _} -> :ok
        {:error, errors} -> {:error, errors}
      end

    {:reply, reply, state}
  end

  def handle_call({:sets, cwd}, _from, state) do
    global = Path.join([state.home, ".yach", "permissions.cedar"])
    project = Path.join([cwd, ".yach", "permissions.cedar"])
    paths = [{"global", global}]

    paths =
      if File.exists?(project) and Yach.ProjectTrust.trusted?(cwd),
        do: paths ++ [{"project", project}],
        else: paths

    {sets, broken, cache} =
      Enum.reduce(paths, {[{"baseline", state.baseline}], [], state.cache}, fn {name, path},
                                                                               {sets, broken,
                                                                                cache} ->
        {result, cache} = load(path, state.schema, cache)

        case result do
          :missing -> {sets, broken, cache}
          {:ok, set} -> {sets ++ [{name, set}], broken, cache}
          {:error, error} -> {sets, broken ++ ["#{path}: #{error}"], cache}
        end
      end)

    {:reply, {sets, broken, state.schema, state.entities}, %{state | cache: cache}}
  end

  defp load(path, schema, cache) do
    case File.stat(path) do
      {:ok, stat} ->
        stamp = {stat.mtime, stat.size}

        case Map.get(cache, path) do
          %{stamp: ^stamp, result: result} ->
            {result, cache}

          _ ->
            result = compile_file(path, schema)
            {result, Map.put(cache, path, %{stamp: stamp, result: result})}
        end

      {:error, :enoent} ->
        {:missing, Map.delete(cache, path)}

      {:error, reason} ->
        {{:error, inspect(reason)}, Map.delete(cache, path)}
    end
  end

  defp compile_file(path, schema) do
    path
    |> File.read()
    |> case do
      {:ok, text} -> compile(text, schema)
      error -> error
    end
    |> normalize_compile()
  end

  defp normalize_compile({:ok, set}), do: {:ok, set}
  defp normalize_compile({:error, [first | _]}), do: {:error, first}
  defp normalize_compile({:error, reason}), do: {:error, inspect(reason)}

  defp compile(text, schema) do
    with {:ok, set} <- PolicySet.compile(text),
         {:ok, validation} <- Validator.validate(set, schema) do
      if validation.validated?,
        do: {:ok, set},
        else: {:error, Enum.map(validation.errors, & &1.message)}
    else
      {:error, error} -> {:error, [Exception.message(error)]}
    end
  end
end
