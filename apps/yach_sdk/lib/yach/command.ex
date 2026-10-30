defmodule Yach.Command do
  @moduledoc """
  A slash command the user can run from any client.

  `name/0` is the word after the slash (`"tools"` for `/tools`). `call/2`
  receives the raw remainder of the typed line and a session context; it acts
  imperatively through `Yach.Session` and `Yach.UI` and returns only whether it
  succeeded. Commands run in their own supervised process under a timeout, so a
  crash or a hang never reaches the session.
  """

  @type context :: %{
          required(:session_id) => String.t(),
          required(:cwd) => Path.t(),
          required(:model) => String.t(),
          required(:server) => pid(),
          optional(:source) => String.t(),
          optional(atom()) => any()
        }

  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback call(args :: String.t(), context()) :: :ok | {:error, String.t() | Exception.t()}
end
