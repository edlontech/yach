defmodule YachTui.Application do
  @moduledoc """
  Runs the terminal client when the Burrito binary boots the release.

  The Burrito launcher boots the release and then hands the command line to
  Elixir's own CLI, which would read `yach plugins list` as a script to run.
  So the client runs here, while the release boots, and halts the VM when
  done. The launcher marks the VM with `__BURRITO`; it is removed so that
  commands Yach spawns do not inherit it.

  Everywhere else (`mix yach`, tests) the application starts an empty
  supervisor and `YachTui.CLI.main/1` drives the client.
  """
  use Application

  @impl true
  def start(_type, _args) do
    if System.get_env("__BURRITO") do
      System.delete_env("__BURRITO")
      System.delete_env("__BURRITO_BIN_PATH")
      run(Enum.map(:init.get_plain_arguments(), &List.to_string/1))
    else
      Supervisor.start_link([], strategy: :one_for_one, name: YachTui.Supervisor)
    end
  end

  # An error raised while booting would crash the VM with a dump in the
  # user's directory, so it is printed and the VM halts like a script would.
  @spec run([String.t()]) :: no_return()
  defp run(argv) do
    YachTui.CLI.run(argv)
  catch
    :exit, {:shutdown, status} when is_integer(status) ->
      System.halt(status)

    kind, reason ->
      IO.puts(:stderr, Exception.format(kind, reason, __STACKTRACE__))
      System.halt(1)
  end
end
