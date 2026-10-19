defmodule Yach.Toolchain do
  @moduledoc """
  Runs Mix in child VMs with the toolchain bundled in the running VM.

  Child VMs run the same ERTS with `ERL_ROOTDIR` pointing at a toolchain root:
  a directory shaped like a minimal Elixir install whose `lib/` links only the
  OTP, Elixir and Mix applications. The code server adds every
  `ROOTDIR/lib/*/ebin` to the child's path, so using the host's own root would
  expose Yach's applications and dependencies to plugin builds.

  The root lives in writable storage under the user's home because installed
  releases may be read-only and Burrito drops symlinks. Development runs use
  the local toolchain through the same mechanism.
  """

  @apps ~w(kernel stdlib elixir logger compiler mix eex crypto ssl public_key asn1 inets syntax_tools parsetools tools)a

  @doc "The toolchain root for this Yach version under `home`."
  @spec root(Path.t()) :: Path.t()
  def root(home),
    do: Path.join([home, ".yach", "toolchain", :yach |> Application.spec(:vsn) |> to_string()])

  @doc "Creates the toolchain root if missing; a link pointing elsewhere is replaced."
  @spec ensure_root(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def ensure_root(home) do
    root = root(home)
    erts = Path.dirname(erts_bin())

    links =
      [
        {Path.join(release_root(), "bin"), Path.join(root, "bin")},
        {erts, Path.join(root, Path.basename(erts))}
      ] ++
        for app <- @apps, dir = app_dir(app) do
          {dir, Path.join([root, "lib", Path.basename(dir)])}
        end

    with :ok <- File.mkdir_p(Path.join(root, "lib")),
         :ok <- Enum.reduce_while(links, :ok, fn {target, link}, :ok -> link(target, link) end) do
      {:ok, root}
    end
  end

  defp link(target, link) do
    case File.ln_s(target, link) do
      :ok -> {:cont, :ok}
      {:error, :eexist} -> relink(target, link)
      {:error, reason} -> {:halt, {:error, {reason, link}}}
    end
  end

  defp relink(target, link) do
    if File.read_link(link) == {:ok, target} do
      {:cont, :ok}
    else
      with :ok <- File.rm(link), :ok <- File.ln_s(target, link) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {reason, link}}}
      end
    end
  end

  defp app_dir(app) do
    case :code.lib_dir(app) do
      {:error, :bad_name} ->
        [to_string(:code.root_dir()), "lib", "#{app}-*"]
        |> Path.join()
        |> Path.wildcard()
        |> List.last()

      dir ->
        dir |> to_string() |> Path.expand()
    end
  end

  defp release_root, do: System.get_env("RELEASE_ROOT") || to_string(:code.root_dir())

  @doc "The `erts-VSN/bin` directory of the running VM."
  @spec erts_bin() :: Path.t()
  def erts_bin do
    Path.join([to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}", "bin"])
  end

  @doc "The `erl` launcher of the running VM."
  @spec erl() :: Path.t()
  def erl, do: Path.join(erts_bin(), "erl")

  @doc "Boot arguments for a child VM."
  @spec boot_args() :: [String.t()]
  def boot_args, do: ["-boot", "start_clean"]

  @doc """
  Environment for child VMs: bundled ERTS first on `PATH` (rebar3 is an
  escript with an `env escript` shebang), private Mix and Hex homes, and every
  variable that would leak a locally installed toolchain cleared.
  """
  @spec env(Path.t()) :: [{String.t(), String.t() | nil}]
  def env(home) do
    [
      {"PATH", erts_bin() <> ":/usr/bin:/bin"},
      {"HOME", home},
      {"ERL_ROOTDIR", root(home)},
      {"MIX_HOME", Path.join(home, ".yach/mix")},
      {"HEX_HOME", Path.join(home, ".yach/hex")},
      {"MIX_ENV", "prod"},
      {"ERL_LIBS", nil},
      {"ERL_FLAGS", nil},
      {"ERL_AFLAGS", nil},
      {"ERL_ZFLAGS", nil},
      {"ELIXIR_ERL_OPTIONS", nil},
      {"MIX_REBAR3", nil},
      {"MIX_ARCHIVES", nil},
      {"MIX_PATH", nil},
      {"MIX_EXS", nil},
      {"MIX_BUILD_PATH", nil},
      {"MIX_DEPS_PATH", nil}
    ]
  end

  @doc """
  Runs `mix args` in `dir` inside a child VM. Output is collected, or streamed
  to `opts[:into]` when given (then the returned output is empty).

  The child VM reads `/dev/null` on standard input, so a task that waits for
  input (`mix deps.get` asking for Hex or Git credentials) fails instead of
  blocking the build.
  """
  @spec mix(Path.t(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, {non_neg_integer(), String.t()}}
  def mix(dir, args, opts) do
    home = Keyword.fetch!(opts, :home)

    argv =
      boot_args() ++
        ["-noshell", "-s", "elixir", "start_cli", "-extra", "-e", "Mix.CLI.main()", "--"] ++ args

    cmd_opts = [cd: dir, env: env(home), stderr_to_stdout: true]
    cmd_opts = if opts[:into], do: [{:into, opts[:into]} | cmd_opts], else: cmd_opts

    case ensure_root(home) do
      {:ok, _root} ->
        {output, status} = spawn_erl(argv, cmd_opts)
        output = if is_binary(output), do: output, else: ""
        if status == 0, do: {:ok, output}, else: {:error, {status, output}}

      {:error, reason} ->
        {:error, {1, "cannot create toolchain root: #{inspect(reason)}"}}
    end
  end

  # Erlang cannot close a port's standard input, so the child runs under a
  # shell that replaces itself with it and redirects stdin from /dev/null. The
  # argv travels as positional parameters, so the shell never re-parses it.
  defp spawn_erl(argv, cmd_opts),
    do: System.cmd("sh", ["-c", ~s{exec "$0" "$@" </dev/null}, erl() | argv], cmd_opts)
end
