defmodule Yach.MCP.StdioTest do
  use ExUnit.Case, async: true

  alias Yach.MCP.Stdio

  @moduletag :tmp_dir

  test "stderr is appended to a log without changing stdout, arguments, env or cwd", %{
    tmp_dir: tmp
  } do
    command = Path.join(tmp, "server '$HOME'")
    log = Path.join([tmp, "logs", "mcp '$HOME'.log"])
    argument = ~s|literal "$HOME"; $(printf injected)|

    File.write!(command, """
    #!/bin/sh
    printf '%s\\n' "$1"
    printf '%s\\n' "$MCP_TEST_VALUE"
    pwd
    printf '%s\\n' 'ConnectionClosed("initialized request")' >&2
    """)

    File.chmod!(command, 0o700)
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "previous diagnostic\n")

    assert {:ok, opts} =
             Stdio.redirect_stderr(
               [
                 command: command,
                 args: [argument],
                 env: %{"MCP_TEST_VALUE" => "value"},
                 cwd: tmp
               ],
               log
             )

    assert {output, 0} =
             System.cmd(opts[:command], opts[:args],
               cd: opts[:cwd],
               env: Map.to_list(opts[:env]),
               stderr_to_stdout: true
             )

    assert output == "#{argument}\nvalue\n#{tmp}\n"

    assert File.read!(log) ==
             "previous diagnostic\nConnectionClosed(\"initialized request\")\n"
  end

  test "a relative command resolves against the server's cwd", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, "bin"))
    command = Path.join(tmp, "bin/srv")
    File.write!(command, "#!/bin/sh\npwd\n")
    File.chmod!(command, 0o700)

    assert {:ok, opts} =
             Stdio.redirect_stderr(
               [command: "./bin/srv", args: [], cwd: tmp],
               Path.join(tmp, "l")
             )

    assert System.cmd(opts[:command], opts[:args], cd: opts[:cwd]) == {"#{tmp}\n", 0}
  end

  test "a missing executable returns an error before starting a shell", %{tmp_dir: tmp} do
    assert {:error, reason} =
             Stdio.redirect_stderr(
               [command: Path.join(tmp, "missing"), args: []],
               Path.join(tmp, "mcp.log")
             )

    assert reason =~ "Command not found"
  end

  test "an unusable log path returns a readable error", %{tmp_dir: tmp} do
    blocked = Path.join(tmp, "not-a-directory")
    File.write!(blocked, "blocked")

    assert {:error, reason} =
             Stdio.redirect_stderr([command: "sh", args: []], Path.join(blocked, "mcp.log"))

    assert reason =~ "MCP stderr log"
  end
end
