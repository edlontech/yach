defmodule Yach.UI do
  @moduledoc """
  User interface calls available to tools, commands and hooks, on the host or
  on a plugin node.

  Every call is a synchronous `GenServer.call` to the session server named by
  `context.server`; the server publishes the matching event to attached
  clients before replying, so what a callback shows and its own completion
  arrive in order without any further protocol. The session server is a
  `gen_statem`, which accepts these calls as `{:call, from}` events.

  `confirm/3` waits for the oldest attached client to answer. A declined
  prompt is `{:ok, false}`; cancellation, timeout, no client and client loss
  are errors, never approval.
  """

  @default_confirm_timeout 120_000

  @type context :: %{
          optional(:server) => pid(),
          optional(:source) => String.t(),
          optional(any()) => any()
        }

  @doc "Asks the user a yes/no question. Options: `timeout:` in ms (default 120 000)."
  @spec confirm(context(), String.t(), keyword()) ::
          {:ok, boolean()}
          | {:error, :timeout | :no_client | :client_lost | :cancelled | :no_session}
  def confirm(%{server: server} = context, prompt, opts)
      when is_pid(server) and is_binary(prompt) do
    timeout = Keyword.get(opts, :timeout, @default_confirm_timeout)

    if is_integer(timeout) and timeout >= 0 do
      GenServer.call(server, {:ui, :confirm, source(context), prompt, timeout}, timeout + 1_000)
    else
      raise ArgumentError, "confirm timeout must be a non-negative integer"
    end
  catch
    :exit, _ -> {:error, :timeout}
  end

  def confirm(_context, _prompt, _opts), do: {:error, :no_session}

  @doc "Shows `text` to the user as a transient notice in the transcript."
  @spec notify(context(), String.t()) :: :ok
  def notify(context, text), do: call(context, {:ui, :notify, text})

  @doc "Sets the client's status line to `text`, or clears it with `nil`."
  @spec status(context(), String.t() | nil) :: :ok
  def status(context, text), do: call(context, {:ui, :status, text})

  @doc "Shows `lines` under `key` above the status line, or removes it with `nil`."
  @spec widget(context(), String.t(), [String.t()] | nil) :: :ok
  def widget(context, key, lines), do: call(context, {:ui, :widget, source(context), key, lines})

  defp call(%{server: server}, message) when is_pid(server) do
    GenServer.call(server, message)
  catch
    :exit, _ -> :ok
  end

  defp call(_context, _message), do: :ok

  defp source(context), do: Map.get(context, :source, "core")
end
