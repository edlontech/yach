defmodule Yach.Plugin.Build do
  @moduledoc """
  Turns one plugin declaration into an immutable artifact.

  A private synthetic Mix project depends on exactly the declared plugin; Mix
  resolves the whole tree in child VMs, including the plugin's own SDK
  requirement. The compiled result is booted once as a peer so
  `Yach.SDK.Bootstrap` can report its manifest and versions, then published
  under `~/.yach/plugins/artifacts/<digest>/`. The digest covers the inputs
  (Yach, toolchain, platform, lock and source fingerprint), so a matching
  artifact built by another run is reused as is.

  Options for `run/2`: `home:` (required), `into:` (streams Mix output),
  `update:` (re-resolve instead of reusing `lock:`), `lock:` (a recorded
  `mix.lock`), `job:`, and the test seams `mix:` and `boot:`.
  """

  alias Yach.Distribution
  alias Yach.SDK.Wire
  alias Yach.Toolchain

  @sdk_requirement "~> 0.1.0"
  @bootstrap_timeout 30_000

  @type result :: %{
          digest: String.t(),
          artifact_dir: Path.t(),
          manifest: map(),
          sdk_version: String.t(),
          wire_version: integer(),
          lock: String.t()
        }

  @spec artifacts_dir(Path.t()) :: Path.t()
  def artifacts_dir(home), do: Path.join([home, ".yach", "plugins", "artifacts"])

  @doc "Builds `declaration` into an artifact; errors name the failing stage."
  @spec run(Yach.Plugin.Config.declaration(), keyword()) ::
          {:ok, result()} | {:error, {atom(), String.t()}}
  def run(declaration, opts) do
    home = Keyword.fetch!(opts, :home)
    job = Keyword.get(opts, :job, System.unique_integer([:positive]))
    workspace = Path.join([home, ".yach", "plugins", "work", "#{System.pid()}", "#{job}"])
    mix = Keyword.get(opts, :mix, &Toolchain.mix(&1, &2, home: home, into: opts[:into]))
    boot = Keyword.get(opts, :boot, &boot(&1, declaration.id, job, home))
    metadata = %{event: :build, plugin_id: declaration.id}

    :telemetry.span([:yach, :plugin], metadata, fn ->
      result =
        with :ok <- workspace(workspace, declaration, opts),
             :ok <- mix_stage(:deps_get, mix.(workspace, ["deps.get"])),
             :ok <- mix_stage(:compile, mix.(workspace, ["compile"])),
             lock = read_lock(workspace),
             {:ok, bootstrap} <- boot_stage(boot.(ebins(workspace))),
             :ok <- validate(bootstrap, declaration, workspace),
             {:ok, manifest} <- resources(bootstrap["manifest"], declaration, workspace),
             digest = digest(declaration, workspace, lock),
             {:ok, artifact_dir} <- publish(workspace, Path.join(artifacts_dir(home), digest)) do
          {:ok,
           %{
             digest: digest,
             artifact_dir: artifact_dir,
             manifest: manifest,
             sdk_version: bootstrap["sdk_version"],
             wire_version: bootstrap["wire_version"],
             lock: lock
           }}
        end

      if match?({:error, _}, result), do: File.rm_rf(workspace)
      {result, Map.put(metadata, :ok, match?({:ok, _}, result))}
    end)
  end

  defp workspace(dir, declaration, opts) do
    mix_exs = """
    defmodule Yach.PluginBuild.MixProject do
      use Mix.Project

      def project do
        [app: :yach_plugin_build, version: "0.0.0", elixir: "~> 1.20", deps: [#{inspect(declaration.dep)}]]
      end
    end
    """

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(Path.join(dir, "mix.exs"), mix_exs),
         :ok <- write_lock(dir, opts) do
      :ok
    else
      {:error, reason} -> {:error, {:workspace, inspect(reason)}}
    end
  end

  defp write_lock(dir, opts) do
    if is_binary(opts[:lock]) and !opts[:update],
      do: File.write(Path.join(dir, "mix.lock"), opts[:lock]),
      else: :ok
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
  defp boot_stage({:error, %{"message" => message}}), do: {:error, {:bootstrap, message}}
  defp boot_stage({:error, other}), do: {:error, {:bootstrap, inspect(other)}}

  defp ebins(workspace), do: Path.wildcard(Path.join(workspace, "_build/prod/lib/*/ebin"))

  defp boot(ebins, app, job, home) do
    with :ok <- Distribution.ensure_started(),
         {:ok, peer, node} <-
           Distribution.start_peer(Distribution.build_node_name(job), ebins, home: home) do
      try do
        :erpc.call(node, Yach.SDK.Bootstrap, :run, [app], @bootstrap_timeout)
      catch
        kind, reason -> {:error, %{"message" => Exception.format_banner(kind, reason)}}
      after
        Distribution.stop_peer(peer)
      end
    end
  end

  defp validate(bootstrap, declaration, workspace) do
    source = source_dir(declaration, workspace)

    with {:ok, _} <- sdk_version(bootstrap["sdk_version"]),
         :ok <- wire_version(bootstrap["wire_version"]),
         {:ok, manifest} <- manifest(bootstrap["manifest"]),
         :ok <- skills_inside(Map.get(manifest, "skills", []), source) do
      :ok
    else
      {:error, message} -> {:error, {:validate, message}}
    end
  end

  defp sdk_version(sdk) when is_binary(sdk) do
    with {:ok, version} <- Version.parse(sdk),
         true <- Version.match?(version, @sdk_requirement) do
      {:ok, version}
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

  defp manifest(manifest) do
    case Wire.validate_manifest(manifest) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, errors} -> {:error, Enum.join(errors, "; ")}
    end
  end

  defp skills_inside(skills, source) do
    Enum.find_value(skills, :ok, fn skill ->
      dir = Path.expand(skill, source)

      cond do
        not Yach.Path.within?(dir, source) ->
          {:error, "skill path #{skill} escapes the plugin source"}

        symlink_inside?(dir) ->
          {:error, "skill path #{skill} contains a symlink"}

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
    indexed = Enum.with_index(Map.get(manifest, "skills", []))

    indexed
    |> Enum.find_value(:ok, fn {skill, index} ->
      case File.cp_r(Path.join(source, skill), Path.join(workspace, resource_path(index))) do
        {:ok, _} -> nil
        {:error, reason, file} -> {:error, {:resources, "#{reason}: #{file}"}}
      end
    end)
    |> case do
      :ok -> {:ok, Map.put(manifest, "skills", Enum.map(indexed, &resource_path(elem(&1, 1))))}
      error -> error
    end
  end

  defp resource_path(index), do: Path.join("resources", Integer.to_string(index))

  defp digest(declaration, workspace, lock) do
    inputs = %{
      yach: :yach |> Application.spec(:vsn) |> to_string(),
      otp: System.otp_release(),
      elixir: System.version(),
      arch: to_string(:erlang.system_info(:system_architecture)),
      lock: lock,
      source: fingerprint(declaration, workspace)
    }

    Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(inputs)), case: :lower)
  end

  # NOTE: hex and git identities are already pinned by mix.lock; only path
  # sources need their contents hashed.
  defp fingerprint(declaration, _workspace) do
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

  defp publish(workspace, artifact_dir) do
    if File.dir?(artifact_dir) do
      File.rm_rf(workspace)
      {:ok, artifact_dir}
    else
      with :ok <- File.mkdir_p(Path.dirname(artifact_dir)),
           :ok <- File.rename(workspace, artifact_dir) do
        {:ok, artifact_dir}
      else
        # NOTE: another run published the same digest between the check and
        # the rename; take theirs.
        {:error, race} when race in [:eexist, :enotempty] -> publish(workspace, artifact_dir)
        {:error, reason} -> {:error, {:publish, inspect(reason)}}
      end
    end
  end
end
