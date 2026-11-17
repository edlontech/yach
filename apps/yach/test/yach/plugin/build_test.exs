defmodule Yach.Plugin.BuildTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.Plugin.Build

  @manifest %{
    "tools" => [],
    "commands" => [],
    "hooks" => [],
    "listeners" => [],
    "skills" => ["priv/skills"],
    "agents" => [],
    "settings" => [],
    "panels" => []
  }

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    plugin = Path.join(tmp, "plugin")
    File.mkdir_p!(Path.join(plugin, "priv/skills/s"))

    File.write!(
      Path.join(plugin, "priv/skills/s/SKILL.md"),
      "---\nname: s\ndescription: d\n---\n"
    )

    File.write!(Path.join(plugin, "lib.ex"), "defmodule P do end\n")

    declaration = %{id: "p", dep: {:p, path: plugin}, disable_hooks: []}
    %{home: home, plugin: plugin, declaration: declaration}
  end

  defp scripted_mix(dir, ["deps.get"]) do
    File.write!(Path.join(dir, "mix.lock"), ~s|%{"p" => {:path, "x"}}\n|)
    {:ok, "deps ok"}
  end

  defp scripted_mix(_dir, ["deps.get", :no_lock]), do: {:ok, "deps ok"}

  defp scripted_mix(dir, ["compile"]) do
    File.mkdir_p!(Path.join(dir, "_build/prod/lib/p/ebin"))
    {:ok, "compiled"}
  end

  defp bootstrap(overrides \\ %{}) do
    Map.merge(
      %{
        "sdk_version" => "0.1.3",
        "wire_version" => 5,
        "manifest" => @manifest
      },
      overrides
    )
  end

  defp run(declaration, home, opts \\ []) do
    Build.run(
      declaration,
      Keyword.merge(
        [home: home, mix: &scripted_mix/2, boot: fn _ebins -> {:ok, bootstrap()} end],
        opts
      )
    )
  end

  test "builds an artifact with copied resources and the manifest as reported", ctx do
    assert {:ok, result} = run(ctx.declaration, ctx.home)
    assert result.digest =~ ~r/\A[0-9a-f]{64}\z/
    assert result.manifest == @manifest
    artifact_dir = Path.join(Build.artifacts_dir(ctx.home), result.digest)
    assert File.exists?(Path.join(artifact_dir, "resources/0/s/SKILL.md"))
    assert File.exists?(Path.join(artifact_dir, "_build/prod/lib/p/ebin"))
    assert Path.wildcard(Path.join(ctx.home, ".yach/plugins/work/*/*")) == []
  end

  test "refuses a panel the host's panel rules reject", ctx do
    panel = %{"name" => "board", "title" => "Board", "writers" => "plugin", "fields" => []}
    bad = bootstrap(%{"manifest" => %{@manifest | "panels" => [panel]}})

    assert {:error, {:validate, "panel board: " <> _}} =
             run(ctx.declaration, ctx.home, boot: fn _ -> {:ok, bad} end)
  end

  test "identical inputs reuse the artifact and changed sources change the digest", ctx do
    assert {:ok, first} = run(ctx.declaration, ctx.home)
    assert {:ok, second} = run(ctx.declaration, ctx.home)
    assert first.digest == second.digest

    File.write!(Path.join(ctx.plugin, "lib.ex"), "defmodule P do def x, do: 1 end\n")
    assert {:ok, third} = run(ctx.declaration, ctx.home)
    assert third.digest != first.digest
  end

  test "refuses incompatible SDK, wire and escaping skill paths, and reports Mix stages", ctx do
    assert {:error, {:validate, _}} =
             run(ctx.declaration, ctx.home,
               boot: fn _ -> {:ok, bootstrap(%{"sdk_version" => "0.2.0"})} end
             )

    assert {:error, {:validate, _}} =
             run(ctx.declaration, ctx.home,
               boot: fn _ -> {:ok, bootstrap(%{"wire_version" => 1})} end
             )

    escaping = bootstrap(%{"manifest" => %{@manifest | "skills" => ["../../etc"]}})

    assert {:error, {:validate, _}} =
             run(ctx.declaration, ctx.home, boot: fn _ -> {:ok, escaping} end)

    setting = %{"key" => "wait", "type" => "duration", "default" => "soon", "doc" => "d"}
    bad_default = bootstrap(%{"manifest" => %{@manifest | "settings" => [setting]}})

    assert {:error, {:validate, "setting wait: expected a duration" <> _}} =
             run(ctx.declaration, ctx.home, boot: fn _ -> {:ok, bad_default} end)

    assert {:error, {:bootstrap, _}} =
             run(ctx.declaration, ctx.home,
               boot: fn _ -> {:error, %{"code" => "unknown_app"}} end
             )

    failing = fn
      _dir, ["deps.get"] -> {:error, {1, "boom"}}
      dir, args -> scripted_mix(dir, args)
    end

    assert {:error, {:deps_get, "boom"}} = run(ctx.declaration, ctx.home, mix: failing)
    assert Path.wildcard(Path.join(ctx.home, ".yach/plugins/artifacts/*")) == []
  end

  test "a path-only tree without a mix.lock still builds, and symlinked skills are refused",
       ctx do
    no_lock = fn
      dir, ["deps.get"] -> scripted_mix(dir, ["deps.get", :no_lock])
      dir, args -> scripted_mix(dir, args)
    end

    assert {:ok, %{digest: without_lock}} = run(ctx.declaration, ctx.home, mix: no_lock)
    assert {:ok, %{digest: with_lock}} = run(ctx.declaration, ctx.home)
    assert without_lock != with_lock

    File.ln_s!(ctx.home, Path.join(ctx.plugin, "priv/skills/out"))

    assert {:error, {:validate, "skill path priv/skills contains a symlink"}} =
             run(ctx.declaration, ctx.home)
  end

  test "copies skills and agents to separate artifact directories", ctx do
    File.mkdir_p!(Path.join(ctx.plugin, "agents"))
    File.write!(Path.join(ctx.plugin, "agents/helper.md"), "agent prompt")
    manifest = Map.put(@manifest, "agents", ["agents"])

    assert {:ok, result} =
             run(ctx.declaration, ctx.home,
               boot: fn _ -> {:ok, bootstrap(%{"manifest" => manifest})} end
             )

    artifact = Path.join(Build.artifacts_dir(ctx.home), result.digest)
    assert result.manifest == manifest
    assert File.regular?(Path.join(artifact, "resources/0/s/SKILL.md"))
    assert File.read!(Path.join(artifact, "resources/agents/0/helper.md")) == "agent prompt"
  end

  test "refuses agent directories outside the source and symlinked agents", ctx do
    File.mkdir_p!(Path.join(ctx.plugin, "agents"))
    File.ln_s!(ctx.home, Path.join(ctx.plugin, "agents/out"))

    for {path, expected} <- [
          {"../outside", "agent path ../outside escapes the plugin source"},
          {"agents", "agent path agents contains a symlink"}
        ] do
      manifest = Map.put(@manifest, "agents", [path])

      assert {:error, {:validate, ^expected}} =
               run(ctx.declaration, ctx.home,
                 boot: fn _ -> {:ok, bootstrap(%{"manifest" => manifest})} end
               )
    end
  end

  test "prune removes an artifact a week after it was first seen unreferenced", ctx do
    artifacts = Build.artifacts_dir(ctx.home)
    for name <- ["kept", "replaced"], do: File.mkdir_p!(Path.join(artifacts, name))
    week = 7 * 24 * 3600

    assert :ok = Build.prune(ctx.home, ["kept"], 1_000)
    assert :ok = Build.prune(ctx.home, ["kept"], 1_000 + week - 1)
    assert File.ls!(artifacts) |> Enum.sort() == ["kept", "replaced"]

    # Referred to again in between: the week starts over.
    assert :ok = Build.prune(ctx.home, ["kept", "replaced"], 1_000 + week)
    assert :ok = Build.prune(ctx.home, ["kept"], 2_000 + week)
    assert :ok = Build.prune(ctx.home, ["kept"], 2_000 + 2 * week)
    assert File.ls!(artifacts) == ["kept"]
  end

  test "code of path dependencies is part of the digest, code of locked packages is not", ctx do
    beam = fn body ->
      {:module, mod, bin, _} =
        Module.create(Yach.Plugin.BuildTest.Dep, body, Macro.Env.location(__ENV__))

      :code.delete(mod)
      :code.purge(mod)
      bin
    end

    lock = ~s|%{\n  "hexpkg": {:hex, :hexpkg, "1.0.0"},\n}\n|

    mix = fn bin ->
      fn
        dir, ["deps.get"] ->
          File.write!(Path.join(dir, "mix.lock"), lock)
          {:ok, "deps ok"}

        dir, ["compile"] ->
          for app <- ["sdk", "hexpkg"] do
            File.mkdir_p!(Path.join(dir, "_build/prod/lib/#{app}/ebin"))
            File.write!(Path.join(dir, "_build/prod/lib/#{app}/ebin/dep.beam"), bin.(app))
          end

          {:ok, "compiled"}
      end
    end

    one = beam.(quote(do: def(x, do: 1)))
    two = beam.(quote(do: def(x, do: 2)))
    assert {:ok, first} = run(ctx.declaration, ctx.home, mix: mix.(fn _app -> one end))

    # The lock pins a locked package, so its code does not count.
    locked = fn app -> if app == "hexpkg", do: two, else: one end
    assert {:ok, same} = run(ctx.declaration, ctx.home, mix: mix.(locked))
    assert first.digest == same.digest

    path_dep = fn app -> if app == "sdk", do: two, else: one end
    assert {:ok, changed} = run(ctx.declaration, ctx.home, mix: mix.(path_dep))
    assert changed.digest != first.digest
  end

  test "git housekeeping and a deps ancestor do not disturb the fingerprint", ctx do
    assert {:ok, first} = run(ctx.declaration, ctx.home)
    File.mkdir_p!(Path.join(ctx.plugin, ".git"))
    File.write!(Path.join(ctx.plugin, ".git/index"), "noise")
    assert {:ok, second} = run(ctx.declaration, ctx.home)
    assert first.digest == second.digest

    nested = Path.join(ctx.tmp_dir, "deps/plugin")
    File.mkdir_p!(Path.dirname(nested))
    File.cp_r!(ctx.plugin, nested)
    declaration = %{ctx.declaration | dep: {:p, path: nested}}
    assert {:ok, a} = run(declaration, ctx.home)
    File.write!(Path.join(nested, "lib.ex"), "changed")
    assert {:ok, b} = run(declaration, ctx.home)
    assert a.digest != b.digest
  end
end
