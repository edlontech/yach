defmodule Yach.SDK.BootstrapTest do
  use ExUnit.Case, async: false

  alias Yach.SDK.Bootstrap
  alias Yach.SDK.Callback

  setup do
    Application.put_env(:yach_sdk, :yach_plugin, Yach.SDK.FixturePlugin)
    on_exit(fn -> Application.delete_env(:yach_sdk, :yach_plugin) end)
  end

  test "bootstraps the application named as a string and reports versions and manifest" do
    assert {:ok, result} = Bootstrap.run("yach_sdk")

    assert %{
             "sdk_version" => "0.1.0",
             "wire_version" => 1,
             "otp_release" => _,
             "elixir_version" => _,
             "manifest" => %{"hooks" => [%{"id" => "policy"}, _]}
           } = result
  end

  test "reports unknown applications and missing manifest modules" do
    assert {:error, %{"code" => "unknown_app"}} = Bootstrap.run("nope_app")

    Application.delete_env(:yach_sdk, :yach_plugin)
    assert {:error, %{"code" => "no_manifest_module"}} = Bootstrap.run("yach_sdk")
  end

  describe "Callback.run/3 after bootstrap" do
    setup do
      {:ok, _} = Bootstrap.run("yach_sdk")
      :ok
    end

    test "runs tools, commands and hooks by id and encodes the outcome" do
      assert Callback.run("tool:fixture_echo", %{"arguments" => %{"text" => "hi"}}, %{}) ==
               %{"ok" => "hi"}

      assert Callback.run("command:fixture_cmd", %{"args" => ""}, %{}) == %{"ok" => nil}

      payload = %{
        "event" => "before_tool_call",
        "payload" => %{"arguments" => %{"text" => "deny"}}
      }

      assert %{"deny" => _} = Callback.run("hook:policy", payload, %{})
    end

    test "turns raises and unknown ids into error data" do
      assert %{"error" => %{"code" => "exception", "message" => "fixture boom"}} =
               Callback.run("tool:fixture_echo", %{"arguments" => %{"text" => "raise"}}, %{})

      assert %{"error" => %{"code" => "unknown_callback"}} = Callback.run("tool:nope", %{}, %{})
    end
  end
end
