defmodule Yach.SettingsTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Yach.Settings

  setup do
    path = Settings.path()
    previous = File.read(path)
    File.rm(path)
    Settings.load()

    on_exit(fn ->
      case previous do
        {:ok, text} -> File.write!(path, text)
        {:error, _} -> File.rm(path)
      end

      Settings.load()
    end)

    %{path: path}
  end

  test "unset settings return their defaults" do
    assert Settings.get("tools.timeout") == 300_000
    assert Settings.get("defaults.model") == nil
    refute Enum.any?(Settings.list(), & &1.modified?)
  end

  test "set writes only overrides as a nested keyword list and get reads them back", %{path: path} do
    assert :ok = Settings.set("tools.timeout", "4m30s")
    assert :ok = Settings.set("prompt_cache.retention.anthropic", "1h")
    assert :ok = Settings.set("tui.show_thinking", "off")

    assert Settings.get("tools.timeout") == 270_000
    assert Settings.get("tui.show_thinking") == false

    assert {[prompt_cache: [retention: [anthropic: "1h"]], tools: [timeout: "4m30s"], tui: _], _} =
             Code.eval_file(path)

    assert :ok = Settings.reset("tools.timeout")
    assert Settings.get("tools.timeout") == 300_000
    refute File.read!(path) =~ "timeout"
  end

  test "invalid input is rejected with the expected form" do
    assert {:error, "expected a duration" <> _} = Settings.set("jobs.timeout", "soon")

    assert {:error, "expected a number between 0 and 1" <> _} =
             Settings.set("compaction.threshold", "1.5")

    assert {:error, "expected ask, auto, yolo"} = Settings.set("defaults.mode", "never")
    assert {:error, "unknown setting nope"} = Settings.set("nope", "1")
  end

  test "hand edits load, bad entries are reported and kept on rewrite", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "[team: [depth: 2, live: -1], typo: [key: 1]]")

    assert {:ok, ["team.live: expected a positive integer", "typo.key: unknown setting typo.key"]} =
             Settings.load()

    assert Settings.get("team.depth") == 2
    assert Settings.get("team.live") == 8

    assert :ok = Settings.set("team.generating", "2")
    assert File.read!(path) =~ "typo: [key: 1]"
  end

  test "a file with code is never evaluated or overwritten", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s|[tools: [timeout: System.halt()]]|)

    assert {:error, "only literal values are allowed"} = Settings.load()
    assert Settings.get("tools.timeout") == 300_000
    assert {:error, _} = Settings.set("tools.timeout", "1m")
    assert File.read!(path) =~ "System.halt()"
  end

  test "cycle toggles booleans and passes enums with no default through unset" do
    assert :ok = Settings.cycle("tools.codemode")
    assert Settings.get("tools.codemode") == true

    assert :ok = Settings.cycle("defaults.mode")
    assert Settings.get("defaults.mode") == "ask"
    Settings.set("defaults.mode", "yolo")
    assert :ok = Settings.cycle("defaults.mode")
    assert Settings.get("defaults.mode") == nil

    assert {:error, _} = Settings.cycle("tools.timeout")
  end

  describe "plugin settings" do
    setup do
      Settings.put_plugin_schema([
        {"plugins.demo.greeting", :string, "hello", "what to say"},
        {"plugins.demo.token", :secret, nil, "API token"}
      ])

      on_exit(fn -> Settings.put_plugin_schema([]) end)
    end

    test "are set and read like built-in ones, and stay in the file while their plugin is gone",
         %{path: path} do
      stub(HushOsKeychain, :fetch, fn _service -> {:error, :not_found} end)

      assert Settings.get("plugins.demo.greeting") == "hello"
      assert :ok = Settings.set("plugins.demo.greeting", "hi there")
      assert Settings.under("plugins.demo.") == %{"greeting" => "hi there", "token" => nil}
      assert %{modified?: true} = Enum.find(Settings.list(), &(&1.key == "plugins.demo.greeting"))

      Settings.put_plugin_schema([])
      assert {:ok, []} = Settings.load()
      assert Settings.under("plugins.demo.") == %{}
      assert :ok = Settings.set("tui.vim_mode", "on")
      assert File.read!(path) =~ "hi there"
    end

    test "secrets are kept in the keychain and never written to the file", %{path: path} do
      stub(HushOsKeychain, :fetch, fn "yach.setting.plugins.demo.token" ->
        {:error, :not_found}
      end)

      expect(HushOsKeychain, :put, fn "yach.setting.plugins.demo.token", "s3cret" -> :ok end)
      expect(HushOsKeychain, :delete, fn "yach.setting.plugins.demo.token" -> :ok end)

      assert {:error, _} = Settings.set("plugins.demo.token", "s3cret")
      assert {:error, _} = Settings.put_secret("plugins.demo.greeting", "s3cret")
      assert :ok = Settings.put_secret("plugins.demo.token", "s3cret")
      assert Settings.get("plugins.demo.token") == "s3cret"

      assert %{value: :set, modified?: true} =
               Enum.find(Settings.list(), &(&1.key == "plugins.demo.token"))

      refute File.exists?(path)

      assert :ok = Settings.reset("plugins.demo.token")
      assert Settings.get("plugins.demo.token") == nil
    end
  end
end
