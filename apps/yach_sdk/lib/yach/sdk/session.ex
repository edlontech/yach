defmodule Yach.SDK.Session do
  @moduledoc """
  Session operations available to plugin callbacks through their context.

  Only `info/1` exists so far; further operations are added when a plugin
  needs them.
  """

  @doc "Plain data about the session: id, root session id, model and cwd."
  @spec info(map()) :: {:ok, map()} | {:error, :no_session}
  def info(%{server: server}) when is_pid(server) do
    {:ok, GenServer.call(server, :info)}
  catch
    :exit, _ -> {:error, :no_session}
  end

  def info(_context), do: {:error, :no_session}
end
