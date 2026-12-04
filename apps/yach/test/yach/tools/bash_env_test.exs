defmodule Yach.Tools.BashEnvTest do
  use ExUnit.Case, async: false

  import Yach.SettingsHelper

  alias Yach.Tools.Bash

  @command "echo ${YACH_TEST_API_KEY:-gone} ${YACH_TEST_PLAIN:-gone}"

  setup do
    System.put_env(%{"YACH_TEST_API_KEY" => "secret", "YACH_TEST_PLAIN" => "plain"})
    on_exit(fn -> Enum.each(~w(YACH_TEST_API_KEY YACH_TEST_PLAIN), &System.delete_env/1) end)
  end

  @tag :tmp_dir
  test "commands inherit secrets unless tools.hide_secret_env is on", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    assert {:ok, "secret plain\n"} = Bash.call(%{"command" => @command}, ctx)

    put_settings([{"tools.hide_secret_env", "on"}])
    assert {:ok, "gone plain\n"} = Bash.call(%{"command" => @command}, ctx)
  end
end
