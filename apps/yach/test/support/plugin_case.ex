defmodule Yach.PluginCase do
  @moduledoc """
  Boots `Yach.SDK.FixturePlugin` as a real plugin peer without Mix or network.

  The fixture is already compiled into the umbrella's test build of
  `yach_sdk`. `artifact!/0` lays out a fake artifact under the test
  `plugins_home`: `_build/prod/lib/` holds symlinks to the test ebins of
  `yach_sdk`, `splode` and `telemetry`, plus a hand-written `yach_fixture.app`
  whose env names the fixture manifest module. `Yach.SDK.Bootstrap.run/1`
  then finds the application `yach_fixture` on the peer exactly as it would
  find a real plugin.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      import Yach.PluginCase
    end
  end

  alias Yach.Distribution
  alias Yach.Plugin.Build
  alias Yach.SDK.Wire

  @digest "fixture"
  @deps ~w(yach_sdk splode telemetry)

  @doc "The test plugins home from config."
  def home, do: Application.fetch_env!(:yach, :plugins_home)

  @doc "Creates (once) and returns the fixture artifact dir."
  def artifact! do
    dir = Path.join(Build.artifacts_dir(home()), @digest)
    lib = Path.join(dir, "_build/prod/lib")
    build = Path.expand("../../../../_build/test/lib", __DIR__)

    unless File.dir?(lib) do
      File.mkdir_p!(Path.join(lib, "yach_fixture/ebin"))
      for dep <- @deps, do: File.ln_s!(Path.join(build, dep), Path.join(lib, dep))

      File.write!(Path.join(lib, "yach_fixture/ebin/yach_fixture.app"), """
      {application, yach_fixture,
       [{description, "fixture"}, {vsn, "0.0.0"}, {modules, []}, {registered, []},
        {applications, [kernel, stdlib, yach_sdk]},
        {env, [{yach_plugin, 'Elixir.Yach.SDK.FixturePlugin'}]}]}.
      """)
    end

    dir
  end

  @doc "The fixture's wire manifest, as the host persists it."
  def manifest! do
    {:ok, wire, _callbacks} = Wire.export_manifest(Yach.SDK.FixturePlugin)
    wire
  end

  @doc "The ebin dirs of the fixture artifact."
  def ebins!, do: Path.wildcard(Path.join(artifact!(), "_build/prod/lib/*/ebin"))

  @doc "Starts a bootstrapped fixture peer, stopped on exit. Returns the node."
  def start_fixture_peer! do
    :ok = Distribution.ensure_started()
    number = System.unique_integer([:positive])

    {:ok, peer, node} =
      Distribution.start_peer(Distribution.build_node_name(number), ebins!(), home: home())

    ExUnit.Callbacks.on_exit(fn -> Distribution.stop_peer(peer) end)
    {:ok, _} = :erpc.call(node, Yach.SDK.Bootstrap, :run, ["yach_fixture"], 30_000)
    node
  end

  @doc "Polls `fun` until it returns `expected` or the attempts run out."
  def await(fun, expected, tries \\ 200) do
    case fun.() do
      ^expected -> expected
      _ when tries > 0 -> Process.sleep(10) && await(fun, expected, tries - 1)
      other -> other
    end
  end
end
