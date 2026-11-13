defmodule Yach.Auth.Callback do
  @moduledoc """
  Loopback HTTP listener for the first OAuth callback of a login.
  """

  @doc """
  Opens a loopback listener and returns its callback URI.

  Options: `:port` (1455, falling back to any free port when taken), `:path`
  (`"/auth/callback"`) and `:host`, the host named in the URI
  (`"127.0.0.1"`). The listener always binds 127.0.0.1.
  """
  @spec listen(keyword()) :: {:ok, :gen_tcp.socket(), String.t()} | {:error, term()}
  def listen(opts \\ []) do
    host = Keyword.get(opts, :host, "127.0.0.1")
    path = Keyword.get(opts, :path, "/auth/callback")

    with {:ok, socket} <- bind_available(Keyword.get(opts, :port, 1455)),
         {:ok, port} <- :inet.port(socket) do
      {:ok, socket, "http://#{host}:#{port}#{path}"}
    end
  end

  @doc """
  Starts a linked acceptor that sends the first query on `path` to the owner.

  Returns the acceptor pid and its monitor reference, which are created in the
  same step so the owner never misses the acceptor's exit. The owner closes the
  listening socket when login ends. Closing it stops the acceptor normally;
  idle connections are closed after five seconds.
  """
  @spec accept(:gen_tcp.socket(), pid(), String.t()) :: {pid(), reference()}
  def accept(socket, owner, path \\ "/auth/callback"),
    do: :erlang.spawn_opt(fn -> loop(socket, owner, path <> "?") end, [:link, :monitor])

  defp bind_available(port) do
    case bind(port) do
      {:error, :eaddrinuse} -> bind(0)
      result -> result
    end
  end

  defp bind(port) do
    :gen_tcp.listen(port, [
      :binary,
      ip: {127, 0, 0, 1},
      packet: :http_bin,
      active: false,
      reuseaddr: true
    ])
  end

  defp loop(socket, owner, prefix) do
    with {:ok, conn} <- :gen_tcp.accept(socket) do
      case :gen_tcp.recv(conn, 0, 5_000) do
        {:ok, {:http_request, :GET, {:abs_path, ^prefix <> query}, _version}} ->
          reply(conn, 200, "Sign-in received. You can close this tab and return to Yach.")
          send(owner, {:callback, URI.decode_query(query)})

        _other ->
          reply(conn, 404, "")
          loop(socket, owner, prefix)
      end
    end
  end

  defp reply(conn, status, body) do
    reason = if status == 200, do: "OK", else: "Not Found"

    :gen_tcp.send(conn, [
      "HTTP/1.1 #{status} #{reason}\r\n",
      "content-type: text/html\r\nconnection: close\r\n\r\n",
      body
    ])

    :gen_tcp.close(conn)
  end
end
