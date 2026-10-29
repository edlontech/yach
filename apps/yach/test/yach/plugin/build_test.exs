defmodule Yach.Plugin.BuildTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.Plugin.Build

  @manifest %{
    "tools" => [],
    "commands" => [],
    "hooks" => [],
    "listeners" => [],
    "skills" => ["priv/skills"]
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
        "wire_version" => 2,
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
