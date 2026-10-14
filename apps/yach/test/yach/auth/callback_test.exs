defmodule Yach.Auth.CallbackTest do
  use ExUnit.Case, async: true

  alias Yach.Auth.Callback

  test "ignores favicon requests and delivers the callback once" do
    assert {:ok, socket, uri} = Callback.listen(port: 0)
    on_exit(fn -> :gen_tcp.close(socket) end)
    assert {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(socket)
    assert uri == "http://127.0.0.1:#{port}/auth/callback"
    acceptor = Callback.accept(socket, self())
    monitor = Process.monitor(acceptor)
    assert acceptor in elem(Process.info(self(), :links), 1)

    assert request(port, "/favicon.ico") =~ "HTTP/1.1 404 Not Found"
    refute_received {:callback, _}
    response = request(port, "/auth/callback?code=c&state=s")
    assert response =~ "HTTP/1.1 200 OK"
    assert response =~ "content-type: text/html\r\n"
    assert response =~ "connection: close\r\n"
    assert response =~ "Sign-in received. You can close this tab and return to Yach."
    assert_receive {:callback, %{"code" => "c", "state" => "s"}}
    assert_receive {:DOWN, ^monitor, :process, ^acceptor, :normal}
    refute_received {:callback, _}
  end

  test "falls back to a free port when the requested port is occupied" do
    {:ok, occupied} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    on_exit(fn -> :gen_tcp.close(occupied) end)
    {:ok, port} = :inet.port(occupied)

    assert {:ok, socket, uri} = Callback.listen(port: port)
    on_exit(fn -> :gen_tcp.close(socket) end)
    assert {:ok, bound_port} = :inet.port(socket)
    assert bound_port != port
    assert uri == "http://127.0.0.1:#{bound_port}/auth/callback"
  end

  test "closing the listener stops its acceptor normally" do
    {:ok, socket, _uri} = Callback.listen(port: 0)
    acceptor = Callback.accept(socket, self())
    monitor = Process.monitor(acceptor)

    assert :gen_tcp.close(socket) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^acceptor, :normal}
    refute_received {:callback, _}
  end

  test "a speculative idle connection does not stop the callback loop" do
    {:ok, socket, _uri} = Callback.listen(port: 0)
    on_exit(fn -> :gen_tcp.close(socket) end)
    {:ok, port} = :inet.port(socket)
    acceptor = Callback.accept(socket, self())
    monitor = Process.monitor(acceptor)
    {:ok, idle} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(idle) end)

    assert {:ok, response} = :gen_tcp.recv(idle, 0, 6_000)
    assert response =~ "HTTP/1.1 404 Not Found"
    assert {:error, :closed} = :gen_tcp.recv(idle, 0, 1_000)
    assert request(port, "/auth/callback?code=c&state=s") =~ "HTTP/1.1 200 OK"
    assert_receive {:callback, %{"code" => "c", "state" => "s"}}
    assert_receive {:DOWN, ^monitor, :process, ^acceptor, :normal}
  end

  defp request(port, path) do
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(client, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    response = receive_response(client, "")
    :gen_tcp.close(client)
    response
  end

  defp receive_response(client, response) do
    case :gen_tcp.recv(client, 0, 1_000) do
      {:ok, data} -> receive_response(client, response <> data)
      {:error, :closed} -> response
    end
  end
end
