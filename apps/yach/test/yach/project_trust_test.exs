defmodule Yach.ProjectTrustTest do
  use Yach.DataCase

  @moduletag :tmp_dir

  alias Yach.ProjectTrust
  alias Yach.Store

  test "a directory is untrusted until granted and untrusted again after revoke", %{tmp_dir: tmp} do
    refute ProjectTrust.trusted?(tmp)
    assert :ok = ProjectTrust.grant(tmp)
    assert :ok = ProjectTrust.grant(tmp)
    assert ProjectTrust.trusted?(tmp)
    assert :ok = ProjectTrust.revoke(tmp)
    refute ProjectTrust.trusted?(tmp)
  end

  test "trust and scope keys follow the canonical root through a symlink", %{tmp_dir: tmp} do
    link = Path.join(tmp, "link")
    File.ln_s!(tmp, link)
    assert :ok = ProjectTrust.grant(link)
    assert ProjectTrust.trusted?(tmp)
    assert ProjectTrust.scope_key(link) == ProjectTrust.scope_key(tmp)
    assert ProjectTrust.scope_key(tmp) == "project:" <> Path.expand(tmp)
  end

  test "scope keys are global, plus the project once it is trusted", %{tmp_dir: tmp} do
    assert ProjectTrust.scope_keys(tmp) == ["global"]
    :ok = ProjectTrust.grant(tmp)
    assert ProjectTrust.scope_keys(tmp) == ["global", ProjectTrust.scope_key(tmp)]
  end

  test "an untrusted project asks for trust when any trust-gated path exists", %{tmp_dir: tmp} do
    refute ProjectTrust.needs_prompt?(tmp)

    for path <- [
          ".yach/plugins.exs",
          ".yach/mcp.exs",
          ".mcp.json",
          ".yach/permissions.cedar",
          "AGENTS.md",
          ".yach/skills",
          ".agents/skills",
          ".yach/agents",
          ".agents/agents"
        ] do
      dir = Path.join(tmp, String.replace(path, "/", "_"))
      target = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, "")
      assert ProjectTrust.needs_prompt?(dir), path
      :ok = ProjectTrust.grant(dir)
      refute ProjectTrust.needs_prompt?(dir), path
    end
  end

  test "a file is not a project root", %{tmp_dir: tmp} do
    file = Path.join(tmp, "f")
    File.write!(file, "")
    assert ProjectTrust.canonical_root(file) == {:error, :not_a_directory}
    assert {:error, :not_a_directory} = ProjectTrust.grant(file)
    refute ProjectTrust.trusted?(file)
  end

  test "plugin installs upsert on scope and id and list by scope" do
    attrs = %{
      scope_key: "global",
      plugin_id: "p",
      source: %{"dep" => "{:p, \"~> 1.0\"}"},
      artifact_digest: "a",
      manifest: %{"tools" => []},
      yach_version: "0.1.0"
    }

    assert {:ok, _} = Store.upsert_plugin_install(attrs)
    assert {:ok, _} = Store.upsert_plugin_install(%{attrs | artifact_digest: "b"})
    assert {:ok, _} = Store.upsert_plugin_install(%{attrs | scope_key: "project:/x"})

    assert [%{artifact_digest: "b", manifest: %{"tools" => []}}] =
             Store.list_plugin_installs(["global"])

    assert [_, _] = Store.list_plugin_installs(["global", "project:/x"])
    assert Enum.sort(Store.plugin_artifact_digests()) == ["a", "b"]
  end
end
