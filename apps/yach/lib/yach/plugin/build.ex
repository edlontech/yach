defmodule Yach.Plugin.Build do
  @moduledoc """
  Turns one plugin declaration into an immutable artifact.

  A private synthetic Mix project depends on exactly the declared plugin; Mix
  resolves the whole tree in child VMs, including the plugin's own SDK
  requirement. The compiled result is booted once as a peer so
  `Yach.SDK.Bootstrap` can report its manifest and versions, then published
  under `~/.yach/plugins/artifacts/<digest>/`. The digest covers the inputs
  (Yach, toolchain, platform, lock and source fingerprint), so a matching
  artifact built by another run is reused as is. The manifest is kept exactly
  as reported; skill and agent directories at index `i` are copied to
  `resource_path(i)` and `agent_resource_path(i)` inside the artifact.
  `prune/2` deletes artifacts no installation refers to any more.

  Options for `run/2`: `home:` (required), `into:` (streams Mix output), and
  the test seams `mix:` and `boot:`.
  """

  alias Yach.Distribution
  alias Yach.Plugin.Settings
  alias Yach.Toolchain

  @sdk_requirement "~> 0.1.0"
  @bootstrap_timeout 30_000
  @prune_after_s 7 * 24 * 3600

  @type result :: %{digest: String.t(), manifest: map()}

  @doc "Returns the plugin artifact directory under `home` without creating it."
  @spec artifacts_dir(Path.t()) :: Path.t()
  def artifacts_dir(home), do: Path.join([home, ".yach", "plugins", "artifacts"])

  @doc "Builds `declaration` into an artifact; errors name the failing stage."
  @spec run(Yach.Plugin.Config.declaration(), keyword()) ::
          {:ok, result()} | {:error, {atom(), String.t()}}
  def run(declaration, opts) do
    home = Keyword.fetch!(opts, :home)
    job = System.unique_integer([:positive])
    workspace = Path.join([home, ".yach", "plugins", "work", "#{System.pid()}", "#{job}"])
    mix = Keyword.get(opts, :mix, &Toolchain.mix(&1, &2, home: home, into: opts[:into]))
    boot = Keyword.get(opts, :boot, &boot(&1, declaration.id, job, home))
    metadata = %{event: :build, plugin_id: declaration.id}

    :telemetry.span([:yach, :plugin], metadata, fn ->
      result =
        with :ok <- workspace(workspace, declaration),
             :ok <- mix_stage(:deps_get, mix.(workspace, ["deps.get"])),
             :ok <- mix_stage(:compile, mix.(workspace, ["compile"])),
             lock = read_lock(workspace),
             {:ok, bootstrap} <- boot_stage(boot.(ebins(workspace))),
             :ok <- validate(bootstrap, declaration, workspace),
             :ok <- resources(bootstrap["manifest"], declaration, workspace),
             digest = digest(declaration, lock, workspace),
             :ok <- publish(workspace, Path.join(artifacts_dir(home), digest)) do
          {:ok, %{digest: digest, manifest: bootstrap["manifest"]}}
        end

      if match?({:error, _}, result), do: File.rm_rf(workspace)
      {result, Map.put(metadata, :ok, match?({:ok, _}, result))}
    end)
  end

  defp workspace(dir, declaration) do
    mix_exs = """
    defmodule Yach.PluginBuild.MixProject do
      use Mix.Project

      def project do
        [app: :yach_plugin_build, version: "0.0.0", elixir: "~> 1.20", deps: [#{inspect(declaration.dep)}]]
      end
    end
    """

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(Path.join(dir, "mix.exs"), mix_exs) do
      :ok
    else
      {:error, reason} -> {:error, {:workspace, inspect(reason)}}
    end
  end

  # NOTE: Mix writes no lock for a tree made only of path deps.
  defp read_lock(workspace) do
    case File.read(Path.join(workspace, "mix.lock")) do
      {:ok, lock} -> lock
      {:error, _} -> ""
    end
  end

  defp mix_stage(_name, {:ok, _output}), do: :ok
  defp mix_stage(name, {:error, {_status, output}}), do: {:error, {name, output}}

  defp boot_stage({:ok, %{} = bootstrap}), do: {:ok, bootstrap}
  defp boot_stage({:error, message}) when is_binary(message), do: {:error, {:bootstrap, message}}
  defp boot_stage({:error, other}), do: {:error, {:bootstrap, inspect(other)}}

  @doc "The ebin directories of the build tree under `dir` (a workspace or an artifact)."
  @spec ebins(Path.t()) :: [Path.t()]
  def ebins(dir), do: Path.wildcard(Path.join(dir, "_build/prod/lib/*/ebin"))

  @doc "Runs `Yach.SDK.Bootstrap.run/1` for `plugin_id` on `node`; errors are messages."
  @spec bootstrap(node(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def bootstrap(node, plugin_id) do
    case :erpc.call(node, Yach.SDK.Bootstrap, :run, [plugin_id], @bootstrap_timeout) do
      {:ok, result} -> {:ok, result}
      {:error, %{"message" => message}} -> {:error, message}
    end
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  defp boot(ebins, app, job, home) do
    with :ok <- Distribution.ensure_started(),
         {:ok, peer, node} <-
           Distribution.start_peer(Distribution.build_node_name(job), ebins, home: home) do
      try do
        bootstrap(node, app)
      after
        Distribution.stop_peer(peer)
      end
    end
  end

  defp validate(bootstrap, declaration, workspace) do
    source = source_dir(declaration, workspace)

    with :ok <- sdk_version(bootstrap["sdk_version"]),
         :ok <- wire_version(bootstrap["wire_version"]),
         manifest = bootstrap["manifest"],
         :ok <- paths_inside(manifest["skills"], source, "skill"),
         :ok <- paths_inside(manifest["agents"], source, "agent"),
         {:ok, _schema} <- Settings.schema(declaration.id, manifest),
         {:ok, _panels} <- Yach.Panels.plugin_structures(declaration.id, manifest) do
      :ok
    else
      {:error, message} -> {:error, {:validate, message}}
    end
  end

  defp sdk_version(sdk) when is_binary(sdk) do
    with {:ok, version} <- Version.parse(sdk),
         true <- Version.match?(version, @sdk_requirement) do
      :ok
    else
      _ -> {:error, "SDK #{inspect(sdk)} is outside the supported range #{@sdk_requirement}"}
    end
  end

  defp sdk_version(sdk), do: {:error, "SDK version #{inspect(sdk)} is not a string"}

  defp wire_version(wire) do
    if wire == Yach.SDK.wire_version(),
      do: :ok,
      else: {:error, "wire version #{inspect(wire)} is not supported"}
  end

  defp paths_inside(paths, source, kind) do
    Enum.find_value(paths, :ok, fn path ->
      dir = Path.expand(path, source)

      cond do
        not Yach.Path.within?(dir, source) ->
          {:error, "#{kind} path #{path} escapes the plugin source"}

        symlink_inside?(dir) ->
          {:error, "#{kind} path #{path} contains a symlink"}

        true ->
          nil
      end
    end)
  end

  defp symlink_inside?(dir) do
    [dir | Path.wildcard(Path.join(dir, "**"), match_dot: true)]
    |> Enum.any?(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))
  end

  defp path_source(%{dep: dep}) do
    opts = elem(dep, tuple_size(dep) - 1)
    if is_list(opts), do: opts[:path]
  end

  defp source_dir(declaration, workspace),
    do: path_source(declaration) || Path.join([workspace, "deps", declaration.id])

  defp resources(manifest, declaration, workspace) do
    source = source_dir(declaration, workspace)
    File.mkdir_p!(Path.join(workspace, "resources"))

    skills =
      for {path, index} <- Enum.with_index(manifest["skills"]),
          do: {path, resource_path(index)}

    agents =
      for {path, index} <- Enum.with_index(manifest["agents"]),
          do: {path, agent_resource_path(index)}

    Enum.find_value(skills ++ agents, :ok, fn {path, destination} ->
      destination = Path.join(workspace, destination)

      with :ok <- File.mkdir_p(Path.dirname(destination)),
           {:ok, _} <- File.cp_r(Path.join(source, path), destination) do
        nil
      else
        {:error, reason} -> {:error, {:resources, "#{reason}: #{destination}"}}
        {:error, reason, file} -> {:error, {:resources, "#{reason}: #{file}"}}
      end
    end)
  end

  @doc "Where the skill directory at `index` of the manifest lives inside an artifact."
  @spec resource_path(non_neg_integer()) :: Path.t()
  def resource_path(index), do: Path.join("resources", Integer.to_string(index))

  @doc "Where the agent directory at `index` of the manifest lives inside an artifact."
  @spec agent_resource_path(non_neg_integer()) :: Path.t()
  def agent_resource_path(index), do: Path.join(["resources", "agents", Integer.to_string(index)])

  defp digest(declaration, lock, workspace) do
    inputs = %{
      yach: :yach |> Application.spec(:vsn) |> to_string(),
      otp: System.otp_release(),
      elixir: System.version(),
      arch: to_string(:erlang.system_info(:system_architecture)),
      lock: lock,
      source: fingerprint(declaration),
      code: code(workspace, lock)
    }

    Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(inputs)), case: :lower)
  end

  # The lock and the source fingerprint say nothing about path dependencies of
  # the plugin (a local `yach_sdk`, say), so their compiled code is hashed.
  # Locked packages are left out: the lock pins them, and their code can embed
  # the workspace path, which differs on every build.
  defp code(workspace, lock) do
    locked = List.flatten(Regex.scan(~r/^\s*"([^"]+)": \{/m, lock, capture: :all_but_first))

    for ebin <- ebins(workspace),
        Path.basename(Path.dirname(ebin)) not in locked,
        beam <- Path.wildcard(Path.join(ebin, "*.beam")),
        {:ok, module_md5} <- [:beam_lib.md5(String.to_charlist(beam))],
        do: module_md5
  end

  # NOTE: hex and git identities are already pinned by mix.lock; only path
  # sources need their contents hashed.
  defp fingerprint(declaration) do
    case path_source(declaration) do
      nil ->
        declaration.id

      source ->
        source
        |> Path.join("**")
        |> Path.wildcard(match_dot: true)
        |> Enum.map(&{Path.relative_to(&1, source), &1})
        |> Enum.reject(fn {rel, _} -> hd(Path.split(rel)) in ["_build", "deps", ".git"] end)
        |> Enum.filter(fn {_, file} -> File.regular?(file) end)
        |> Enum.sort()
        |> Enum.reduce(:crypto.hash_init(:sha256), fn {rel, file}, hash ->
          hash |> :crypto.hash_update(rel) |> :crypto.hash_update(File.read!(file))
        end)
        |> :crypto.hash_final()
    end
  end

  @doc """
  Deletes the artifacts under `home` that no installation has referred to for
  a week. `keep` holds the digests still referred to. The first call that
  finds an artifact unreferenced marks it; a call a week later removes it.
  """
  # NOTE: a node in another running Yach may still load code from an artifact
  # its installation no longer names, hence the week of grace. Track live
  # users instead if a week of replaced builds takes too much disk.
  @spec prune(Path.t(), [String.t()], integer()) :: :ok
  def prune(home, keep, now \\ System.os_time(:second)) do
    for dir <- Path.wildcard(Path.join(artifacts_dir(home), "*")) do
      marker = Path.join(dir, ".replaced")

      cond do
        Path.basename(dir) in keep -> File.rm(marker)
        not File.exists?(marker) -> File.touch(marker, now)
        now - File.stat!(marker, time: :posix).mtime >= @prune_after_s -> File.rm_rf(dir)
        true -> :ok
      end
    end

    :ok
  end

  defp publish(workspace, artifact_dir) do
    if File.dir?(artifact_dir) do
      File.rm_rf(workspace)
      :ok
    else
      with :ok <- File.mkdir_p(Path.dirname(artifact_dir)),
           :ok <- File.rename(workspace, artifact_dir) do
        :ok
      else
        # NOTE: another run published the same digest between the check and
        # the rename; take theirs.
        {:error, race} when race in [:eexist, :enotempty] -> publish(workspace, artifact_dir)
        {:error, reason} -> {:error, {:publish, inspect(reason)}}
      end
    end
  end
end
