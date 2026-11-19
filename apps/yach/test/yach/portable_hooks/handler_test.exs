defmodule Yach.PortableHooks.HandlerTest do
  use ExUnit.Case, async: true

  alias Yach.PortableHooks.Handler

  @moduletag :tmp_dir

  defp context(dir), do: %{cwd: dir, session_id: "s1", model: "fake:m"}

  defp scratch_dirs, do: Path.wildcard(Path.join(System.tmp_dir!(), "yach-hook-*"))

  defp assert_dead(pid) do
    eventually(fn ->
      elem(System.cmd("kill", ["-0", String.trim(pid)], stderr_to_stdout: true), 1) != 0
    end)
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(50) && eventually(check, tries - 1)
    end
  end

  describe "command" do
    test "sends the payload on stdin and parses a JSON object from stdout", %{tmp_dir: dir} do
      handler = %{
        "type" => "command",
        "command" => ~s|cat >"$CLAUDE_PROJECT_DIR/in.json"; printf '{"cwd":"%s"}' "$PWD"|
      }

      assert {:ok, %{"cwd" => cwd}} = Handler.run(handler, %{"tool_name" => "Bash"}, context(dir))
      assert Path.expand(cwd) == Path.expand(dir)
      assert JSON.decode!(File.read!(Path.join(dir, "in.json"))) == %{"tool_name" => "Bash"}
    end

    test "exit 2 returns stderr alone; other failures keep a JSON object", %{tmp_dir: dir} do
      block = %{"type" => "command", "command" => "echo noise; echo blocked >&2; exit 2"}
      assert {:exit_two, "blocked\n"} = Handler.run(block, %{}, context(dir))

      fail = %{"type" => "command", "command" => "echo oops >&2; exit 1"}
      assert {:error, {:exit_status, 1, "oops\n"}} = Handler.run(fail, %{}, context(dir))

      json = %{"type" => "command", "command" => ~s|echo '{"decision":"block"}'; exit 3|}
      assert {:ok, %{"decision" => "block"}} = Handler.run(json, %{}, context(dir))
    end

    test "exec form passes args literally with the project dir substituted", %{tmp_dir: dir} do
      handler = %{
        "type" => "command",
        "command" => "printf",
        "args" => ["%s|%s", "${CLAUDE_PROJECT_DIR}", "$HOME; echo x"]
      }

      assert {:text, text} = Handler.run(handler, %{}, context(dir))
      assert text == dir <> "|$HOME; echo x"
    end

    test "plain text and broken JSON on stdout", %{tmp_dir: dir} do
      text = %{"type" => "command", "command" => "echo hello"}
      assert {:text, "hello\n"} = Handler.run(text, %{}, context(dir))

      broken = %{"type" => "command", "command" => "echo '{nope}'"}
      assert {:error, {:invalid_json, _}} = Handler.run(broken, %{}, context(dir))
    end

    test "a timeout kills the command's process tree", %{tmp_dir: dir} do
      handler = %{
        "type" => "command",
        "command" => "sleep 30 & echo $! > child; wait",
        "timeout" => 0.5
      }

      assert {:error, {:timeout, 500}} = Handler.run(handler, %{}, context(dir))
      assert_dead(File.read!(Path.join(dir, "child")))
    end

    test "killing the owner kills the command and removes its scratch files", %{tmp_dir: dir} do
      before = scratch_dirs()
      handler = %{"type" => "command", "command" => "sleep 30 & echo $! > child; wait"}
      owner = spawn(fn -> Handler.run(handler, %{}, context(dir)) end)
      child = Path.join(dir, "child")
      eventually(fn -> File.exists?(child) and File.read!(child) != "" end)

      Process.exit(owner, :kill)

      assert_dead(File.read!(child))
      eventually(fn -> scratch_dirs() -- before == [] end)
    end

    test "stdout beyond the cap fails the hook", %{tmp_dir: dir} do
      handler = %{"type" => "command", "command" => "head -c 2000000 /dev/zero"}
      assert {:error, {:stdout_too_large, _}} = Handler.run(handler, %{}, context(dir))
    end
  end
end
